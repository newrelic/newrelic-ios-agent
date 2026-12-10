#!/usr/bin/env python3
"""Fake collector on localhost:8080 for mobileview_background_crash_experiment.sh (NR-638111).

Writes /data analytics events to <out>/events.json and /mobile_crash uploads to <out>/crash-<n>.json.

usage: mobileview_background_crash_collector.py <out-dir>
"""
import gzip, json, os, socket, sys, threading, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mobileview_capture_collector import CONNECT_RESPONSE  # noqa: E402

OUT = sys.argv[1]
os.makedirs(OUT, exist_ok=True)
lock = threading.Lock()
events, crashes = [], [0]


def decode(body, enc):
    for f in ([gzip.decompress] if enc == "gzip" else []) + [zlib.decompress, lambda b: b]:
        try:
            return f(body)
        except Exception:
            pass
    return body


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        print(f"GET {self.path}", flush=True)
        # The app's background probe. 500 so it is recorded as a MobileRequestError: NRTestApp's
        # configuration records no event for a successful request.
        self.send_response(500)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    def do_POST(self):
        body = decode(self.rfile.read(int(self.headers.get("Content-Length", 0))),
                      self.headers.get("Content-Encoding"))
        resp = {}
        if self.path.endswith("/connect"):
            resp = CONNECT_RESPONSE
            print("connect", flush=True)
        elif "mobile_crash" in self.path:
            with lock:
                crashes[0] += 1
                p = os.path.join(OUT, f"crash-{crashes[0]}.json")
                open(p, "wb").write(body)
            print(f"crash report -> {p}", flush=True)
        elif "/data" in self.path:
            try:
                root = json.loads(body)
                got = root[9] if isinstance(root, list) and len(root) > 9 else []
            except ValueError:
                got = []
            with lock:
                events.extend(got)
                json.dump(events, open(os.path.join(OUT, "events.json"), "w"), indent=1)
            print(f"harvest {len(got)} events (total {len(events)})", flush=True)
        data = json.dumps(resp).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *a):
        pass


class V6(ThreadingHTTPServer):
    address_family = socket.AF_INET6


threading.Thread(target=V6(("::1", 8080), H).serve_forever, daemon=True).start()
print("listening on 8080", flush=True)
ThreadingHTTPServer(("127.0.0.1", 8080), H).serve_forever()
