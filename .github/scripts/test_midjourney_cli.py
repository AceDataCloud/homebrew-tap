"""Exercise the installed Midjourney CLI against a local API fixture."""

import json
import os
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

TASK_ID = "00000000-0000-4000-8000-000000000074"
SUBMIT = "/midjourney/imagine"
LOOKUP = "/midjourney/tasks"


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        token = self.headers.get("Authorization")
        payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if token != "Bearer local-test-granted":
            self.server.requests.append((self.path, 403))
            self.send_error(403, "Application does not have Midjourney access")
            return
        if self.path == SUBMIT and payload == {
            "prompt": "test input",
            "mode": "fast",
            "action": "generate",
            "translation": False,
            "split_images": False,
            "async": True,
        }:
            reply = {"task_id": TASK_ID}
        elif self.path == LOOKUP and payload == {"action": "retrieve", "id": TASK_ID}:
            reply = {
                "id": TASK_ID,
                "response": {
                    "state": "succeeded",
                    "image_url": "https://example.test/image.png",
                },
            }
        else:
            self.server.requests.append((self.path, 400))
            self.send_error(400, "Unexpected fixture request")
            return
        body = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.server.requests.append((self.path, 200))
        self.wfile.write(body)


def main():
    binary = Path(sys.argv[1]).resolve()
    assert binary.is_file()
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.requests = []
        env = dict(
            os.environ,
            ACEDATACLOUD_API_BASE_URL=f"http://127.0.0.1:{server.server_port}",
            PYTHON_DOTENV_DISABLED="1",
            MIDJOURNEY_REQUEST_TIMEOUT="4",
            NO_PROXY="127.0.0.1",
        )
        env.pop("ACEDATACLOUD_API_TOKEN", None)
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            missing = subprocess.run(
                [binary, "task", TASK_ID, "--json"],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert (
                missing.returncode == 1
                and "API token not configured" in missing.stdout + missing.stderr
            ), missing
            assert server.requests == []
            denied = subprocess.run(
                [binary, "task", TASK_ID, "--json"],
                env=dict(env, ACEDATACLOUD_API_TOKEN="local-test-denied"),
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert (
                denied.returncode == 1
                and "Access denied" in denied.stdout + denied.stderr
            ), denied
            granted = dict(env, ACEDATACLOUD_API_TOKEN="local-test-granted")
            submission = subprocess.check_output(
                [binary, "imagine", "test input", "--mode", "fast", "--json"],
                env=granted,
                text=True,
                timeout=15,
            )
            assert json.loads(submission)["task_id"] == TASK_ID
            readback = subprocess.check_output(
                [binary, "task", TASK_ID, "--json"], env=granted, text=True, timeout=15
            )
            result = json.loads(readback)
            assert (
                result["id"] == TASK_ID and result["response"]["state"] == "succeeded"
            )
            assert server.requests == [(LOOKUP, 403), (SUBMIT, 200), (LOOKUP, 200)]
        finally:
            server.shutdown()
            worker.join()
    print(
        json.dumps(
            {
                "service": "midjourney",
                "loopback_requests": server.requests,
                "paid_calls": 0,
            }
        )
    )


if __name__ == "__main__":
    main()
