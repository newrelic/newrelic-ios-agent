"""Stub New Relic collector for the overhead benchmark.

Answers /connect with a fixed config and every other POST with 200 {}, so agent arms
run the same code path on every launch without depending on a real collector or the
network. Session replay is enabled only for the APP-TOKEN-BENCH-SR token, which is the
only difference between the `agent` and `agent_sr` arms.

Every request is recorded so the runner can prove each agent launch actually connected.
"""

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SR_TOKEN = "APP-TOKEN-BENCH-SR"


def connect_config(session_replay):
    # Mirrors NRTestApp's ConnectConfig.default, with logs off so both agent arms do the same work.
    return {
        "server_timestamp": int(time.time()),
        "data_report_period": 60,
        "report_max_transaction_count": 1000,
        "report_max_transaction_age": 600,
        "collect_network_errors": True,
        "error_limit": 50,
        "response_body_limit": 2048,
        "stack_trace_limit": 100,
        "data_token": [111111111, 222222222],
        "cross_process_id": "AAAAAAAAAAAAAAAAAAAAAA==",
        "encoding_key": "0000000000000000000000000000000000000000",
        "account_id": "1",
        "application_id": "1",
        "entity_guid": "AAAAAAAAAAAAAAAAAAAAAA==",
        "configuration": {
            "session_replay": {
                "enabled": session_replay,
                "sampling_rate": 100.0,
                "error_sampling_rate": 100.0,
                "mode": "default",
                "mask_application_text": True,
                "mask_user_input_text": True,
                "mask_all_images": True,
                "mask_all_user_touches": True,
                "custom_masking_rules": [],
            },
            "logs": {"enabled": False, "level": "NONE", "sampling_rate": 0.0},
        },
    }


class BenchCollector:
    def __init__(self, port):
        self.requests = []
        self._lock = threading.Lock()
        collector = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                if length:
                    self.rfile.read(length)
                token = self.headers.get("X-App-License-Key", "")
                with collector._lock:
                    collector.requests.append({"t": time.time(), "path": self.path, "token": token})
                body = connect_config(token == SR_TOKEN) if self.path.endswith("/connect") else {}
                data = json.dumps(body).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_PUT = do_POST

            def log_message(self, *args):
                pass

        self._server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    def start(self):
        self._thread.start()

    def stop(self):
        self._server.shutdown()
        self._server.server_close()

    def requests_since(self, since):
        with self._lock:
            return [r for r in self.requests if r["t"] >= since]
