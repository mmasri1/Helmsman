#!/usr/bin/env python3
"""A syslog server for tests: fake-syslog.py PORT FILE. Over TCP, a message per line, each read
strictly as RFC 5424; FILE gets "TIME HOST APP SEVERITY TEXT", or "BAD ..." for what is not."""
import re
import socketserver
import sys

MSG = re.compile(r"<(\d{1,3})>1 (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|[+-]\d\d:\d\d)) "
                 r"([!-~]{1,255}) ([!-~]{1,48}) ([!-~]{1,128}) ([!-~]{1,32}) -(?: (.*))?", re.S)
out = open(sys.argv[2], "a", buffering=1, encoding="utf-8")


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        for raw in self.rfile:
            line = raw.decode("utf-8", "replace").rstrip("\n")
            m = MSG.fullmatch(line)
            if m and raw.endswith(b"\n") and int(m[1]) < 192:
                out.write(f"{m[2]} {m[3]} {m[4]} {int(m[1]) % 8} {m[7] or ''}\n")
            else:
                out.write(f"BAD {line}\n")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = daemon_threads = True


Server(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
