#!/usr/bin/env bash
# A real, throwaway Kubernetes control plane for tests: etcd, kube-apiserver,
# kube-controller-manager and kube-scheduler on the build host's loopback.
#
#   scripts/test-control-plane.sh start DIR [PORT]    # DIR/admin.conf, DIR/ca-hash, DIR/kubectl when ready
#   scripts/test-control-plane.sh node-cert DIR NAME  # DIR/NAME.pem: a kubelet client certificate and key
#   scripts/test-control-plane.sh stop DIR
#
# It is set up like a kubeadm cluster where a node is concerned: the Node authorizer and the
# NodeRestriction admission plugin, kube-public/cluster-info, the bootstrap token
# abcdef.0123456789abcdef, and automatic approval of node client certificates. QEMU guests
# reach it at https://10.0.2.2:PORT. The binaries (the kubelet's version, checksums verified)
# are downloaded once into build/k8s-bin.
set -euo pipefail
cd "$(dirname "$0")/.."
K8S_VERSION=${K8S_VERSION:-v1.37.2}
ETCD_VERSION=${ETCD_VERSION:-v3.7.0}
BIN=$PWD/build/k8s-bin/$K8S_VERSION

usage() { sed -n '5,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
die() { echo "test-control-plane: $*" >&2; exit 1; }

fetch() {
  mkdir -p "$BIN"
  local b sum tgz=etcd-$ETCD_VERSION-linux-amd64.tar.gz
  for b in kube-apiserver kube-controller-manager kube-scheduler kubectl; do
    [ -x "$BIN/$b" ] && continue
    echo "downloading $b $K8S_VERSION"
    sum=$(curl -fsSL "https://dl.k8s.io/release/$K8S_VERSION/bin/linux/amd64/$b.sha256")
    curl -fsSL -o "$BIN/$b.part" "https://dl.k8s.io/release/$K8S_VERSION/bin/linux/amd64/$b"
    echo "$sum  $BIN/$b.part" | sha256sum -c --quiet || die "bad checksum for $b"
    chmod +x "$BIN/$b.part"; mv "$BIN/$b.part" "$BIN/$b"
  done
  if [ ! -x "$BIN/etcd" ]; then
    echo "downloading etcd $ETCD_VERSION"
    local url=https://github.com/etcd-io/etcd/releases/download/$ETCD_VERSION
    curl -fsSL -o "$BIN/$tgz" "$url/$tgz"
    sum=$(curl -fsSL "$url/SHA256SUMS" | awk -v f="$tgz" '$2 == f { print $1 }')
    echo "$sum  $BIN/$tgz" | sha256sum -c --quiet || die "bad checksum for etcd"
    tar -xzf "$BIN/$tgz" -C "$BIN" --strip-components=1 --no-same-owner "etcd-$ETCD_VERSION-linux-amd64/etcd"
    rm -f "$BIN/$tgz"
  fi
}

sign() { # DIR NAME SUBJECT EXTENSIONS: NAME.key and NAME.crt, signed by the CA
  openssl ecparam -name prime256v1 -genkey -noout -out "$1/$2.key"
  openssl req -new -key "$1/$2.key" -subj "$3" 2>/dev/null \
    | openssl x509 -req -CA "$1/ca.crt" -CAkey "$1/ca.key" -days 2 -out "$1/$2.crt" -extfile <(echo "$4") 2>/dev/null
}

start() {
  [ $# -ge 1 ] || usage
  local port=${2:-6443}
  mkdir -p "$1"; local d; d=$(cd "$1" && pwd)
  [ ! -e "$d/pids" ] || die "$d is in use (stop it first)"
  fetch
  ln -sf "$BIN/kubectl" "$d/kubectl"
  openssl ecparam -name prime256v1 -genkey -noout -out "$d/ca.key"
  openssl req -x509 -new -key "$d/ca.key" -subj /CN=helmsman-test-ca -days 2 -out "$d/ca.crt" \
    -addext 'keyUsage=critical,keyCertSign,cRLSign' 2>/dev/null
  sign "$d" server /CN=kube-apiserver $'subjectAltName=DNS:localhost,DNS:kubernetes,IP:127.0.0.1,IP:10.0.2.2,IP:10.96.0.1\nextendedKeyUsage=serverAuth'
  sign "$d" admin /O=system:masters/CN=test-admin extendedKeyUsage=clientAuth
  openssl genrsa -out "$d/sa.key" 2048 2>/dev/null
  local url=https://127.0.0.1:$port etcd=$((port + 1))
  local k=("$d/kubectl" --kubeconfig "$d/admin.conf")
  "${k[@]}" config set-cluster test --server="$url" --certificate-authority="$d/ca.crt" --embed-certs >/dev/null
  "${k[@]}" config set-credentials admin --client-certificate="$d/admin.crt" --client-key="$d/admin.key" --embed-certs >/dev/null
  "${k[@]}" config set-context test --cluster=test --user=admin >/dev/null
  "${k[@]}" config use-context test >/dev/null

  run() { local n=$1; shift; "$@" >"$d/$n.log" 2>&1 & echo $! >> "$d/pids"; }
  run etcd "$BIN/etcd" --data-dir "$d/etcd" --unsafe-no-fsync --listen-client-urls "http://127.0.0.1:$etcd" \
    --advertise-client-urls "http://127.0.0.1:$etcd" --listen-peer-urls http://127.0.0.1:0
  run apiserver "$BIN/kube-apiserver" --etcd-servers "http://127.0.0.1:$etcd" --bind-address 127.0.0.1 --secure-port "$port" \
    --tls-cert-file "$d/server.crt" --tls-private-key-file "$d/server.key" --client-ca-file "$d/ca.crt" \
    --service-account-issuer https://kubernetes.default.svc --service-account-key-file "$d/sa.key" \
    --service-account-signing-key-file "$d/sa.key" --service-cluster-ip-range 10.96.0.0/16 \
    --authorization-mode Node,RBAC --enable-admission-plugins NodeRestriction \
    --enable-bootstrap-token-auth --endpoint-reconciler-type none
  for _ in $(seq 120); do "${k[@]}" get --raw /readyz >/dev/null 2>&1 && break; sleep 1; done
  "${k[@]}" get --raw /readyz >/dev/null 2>&1 || { tail -n 5 "$d/etcd.log" "$d/apiserver.log" >&2; stop "$d"; die "kube-apiserver did not become ready"; }
  # Nodes in tests may have no kubelet to renew their lease, so do not give up on them soon.
  run controller-manager "$BIN/kube-controller-manager" --kubeconfig "$d/admin.conf" --leader-elect=false \
    --cluster-signing-cert-file "$d/ca.crt" --cluster-signing-key-file "$d/ca.key" --root-ca-file "$d/ca.crt" \
    --service-account-private-key-file "$d/sa.key" --node-monitor-grace-period "${NODE_GRACE:-1h}" --secure-port 0
  run scheduler "$BIN/kube-scheduler" --kubeconfig "$d/admin.conf" --leader-elect=false --secure-port 0

  # What kubeadm sets up for nodes to join.
  # The kubeconfig in cluster-info is YAML, as kubeadm writes it.
  { echo "apiVersion: v1"; echo "clusters:"; echo "- cluster:"
    echo "    certificate-authority-data: $(base64 -w0 "$d/ca.crt")"
    echo "    server: https://10.0.2.2:$port"; echo '  name: ""'; echo "kind: Config"; } > "$d/kubeconfig"
  "${k[@]}" -n kube-public create configmap cluster-info --from-file=kubeconfig="$d/kubeconfig" >/dev/null
  "${k[@]}" apply -f - >/dev/null <<'Y'
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: cluster-info, namespace: kube-public}
rules:
- {apiGroups: [""], resources: [configmaps], resourceNames: [cluster-info], verbs: [get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: cluster-info, namespace: kube-public}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: cluster-info}
subjects:
- {apiGroup: rbac.authorization.k8s.io, kind: User, name: "system:anonymous"}
---
apiVersion: v1
kind: Secret
metadata: {name: bootstrap-token-abcdef, namespace: kube-system}
type: bootstrap.kubernetes.io/token
stringData:
  token-id: abcdef
  token-secret: 0123456789abcdef
  usage-bootstrap-authentication: "true"
  auth-extra-groups: system:bootstrappers:test
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: test-bootstrap}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: "system:node-bootstrapper"}
subjects:
- {apiGroup: rbac.authorization.k8s.io, kind: Group, name: "system:bootstrappers:test"}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: test-autoapprove}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: "system:certificates.k8s.io:certificatesigningrequests:nodeclient"}
subjects:
- {apiGroup: rbac.authorization.k8s.io, kind: Group, name: "system:bootstrappers:test"}
Y
  for _ in $(seq 60); do "${k[@]}" -n default get serviceaccount default >/dev/null 2>&1 && break; sleep 1; done
  "${k[@]}" -n default get serviceaccount default >/dev/null 2>&1 \
    || { tail -n 5 "$d/controller-manager.log" >&2; stop "$d"; die "kube-controller-manager does not work"; }
  echo "sha256:$(openssl pkey -pubin -outform der -in <(openssl x509 -noout -pubkey -in "$d/ca.crt") | sha256sum | cut -d' ' -f1)" > "$d/ca-hash"
  echo "control plane $K8S_VERSION ready at $url"
}

node_cert() {
  [ $# -eq 2 ] || usage
  sign "$1" "$2" "/O=system:nodes/CN=system:node:$2" extendedKeyUsage=clientAuth
  cat "$1/$2.crt" "$1/$2.key" > "$1/$2.pem"
}

stop() {
  [ $# -ge 1 ] || usage
  [ -f "$1/pids" ] || return 0
  # Only the processes started here: a pid may have been reused since.
  local p
  for p in $(tac "$1/pids"); do
    case $(readlink "/proc/$p/exe" 2>/dev/null) in "$BIN"/*) kill "$p" 2>/dev/null || true ;; esac
  done
  for p in $(cat "$1/pids"); do for _ in $(seq 50); do [ -e "/proc/$p" ] || break; sleep 0.1; done; done
  rm -f "$1/pids"
}

cmd=${1-}; [ $# -eq 0 ] || shift
case $cmd in
  start) start "$@" ;;
  node-cert) node_cert "$@" ;;
  stop) stop "$@" ;;
  *) usage ;;
esac
