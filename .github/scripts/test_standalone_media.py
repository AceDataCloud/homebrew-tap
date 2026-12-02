"""Check the independently installed media binaries against a loopback service."""

import json
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


CASES = (("happyhorse", "happyhorse-1.1-t2v"), ("wan", "wan2.6-t2v"))
TASK_ID = "00000000-0000-4000-8000-000000000073"


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        service, model = self.server.case
        if self.headers.get("Authorization") != "Bearer tap-test":
            self.send_error(401, "Unexpected fixture credential")
            return
        if self.path == f"/{service}/videos" and all(data.get(k) == v for k, v in {
            "prompt": "test input", "model": model, "async": True,
        }.items()):
            answer = {"task_id": TASK_ID}
        elif self.path == f"/{service}/tasks" and data == {"action": "retrieve", "id": TASK_ID}:
            answer = {"id": TASK_ID, "response": {"state": "succeeded", "video_url": "https://example.test/clip.mp4"}}
        else:
            self.send_error(400, "Unexpected fixture request")
            return
        body = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.server.calls.append(self.path)


def main():
    binaries = sys.argv[1:]
    if len(binaries) != len(CASES):
        raise SystemExit("Pass the installed HappyHorse and Wan CLI paths in order.")
    findings = []
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        env = dict(os.environ, ACEDATACLOUD_API_TOKEN="tap-test", ACEDATACLOUD_API_BASE_URL=f"http://127.0.0.1:{server.server_port}", NO_PROXY="127.0.0.1")
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            for binary, (service, model) in zip(binaries, CASES, strict=True):
                server.calls = []
                server.case = (service, model)
                submit = subprocess.check_output([binary, "generate", "test input", "--model", model, "--async", "--json"], env=env, text=True, timeout=20)
                task_id = json.loads(submit)["task_id"]
                assert task_id == TASK_ID
                lookup = subprocess.check_output([binary, "task", task_id, "--json"], env=env, text=True, timeout=20)
                assert json.loads(lookup)["id"] == task_id
                assert server.calls == [f"/{service}/videos", f"/{service}/tasks"]
                version = subprocess.check_output([binary, "--version"], env=env, text=True, timeout=10).strip()
                findings.append({"service": service, "version": version, "paths": server.calls})
        finally:
            server.shutdown()
            worker.join()
    print(json.dumps({"products": findings, "paid_calls": 0}))


if __name__ == "__main__":
    main()
