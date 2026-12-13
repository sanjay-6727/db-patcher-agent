
"""SQLGuard Operations Dashboard - Read-only monitoring API."""

import json
import uuid
from pathlib import Path
from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
RUNS = ROOT / "runs"


def read_json(path, default=None):
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return default


def get_runs():
    runs = []

    for path in RUNS.glob("*/report.json"):
        report = read_json(path)

        if isinstance(report, dict):
            runs.append({
                **report,
                "id": path.parent.name
            })

    return sorted(
        runs,
        key=lambda r: r.get("utc", ""),
        reverse=True
    )


def get_run(run_id):
    try:
        if str(uuid.UUID(run_id)) != run_id:
            return None
    except ValueError:
        return None

    folder = RUNS / run_id

    if not folder.is_dir():
        return None

    events = []
    baselines = []

    try:
        for line in (folder / "audit.jsonl").read_text(
            encoding="utf-8-sig"
        ).splitlines():
            try:
                events.append(json.loads(line.lstrip("\ufeff")))
            except ValueError:
                continue
    except OSError:
        pass

    for path in folder.glob("*-baseline.json"):
        data = read_json(path)

        if isinstance(data, dict):
            baselines.append({
                "node": path.name.replace("-baseline.json", ""),
                **data
            })

    return {
        "id": run_id,
        "report": read_json(folder / "report.json", {}),
        "events": events,
        "baselines": baselines
    }


class Handler(BaseHTTPRequestHandler):

    def respond(self, body, kind, status=200):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(body)

    def send_json(self, data, status=200):
        self.respond(
            json.dumps(data).encode("utf-8"),
            "application/json; charset=utf-8",
            status
        )

    def do_GET(self):
        path = urlsplit(self.path).path

        if path == "/":
            self.respond(
                (ROOT / "web/index.html").read_bytes(),
                "text/html; charset=utf-8"
            )

        elif path == "/api/runs":
            self.send_json(get_runs())

        elif path == "/api/overview":
            runs = get_runs()
            latest = get_run(runs[0]["id"]) if runs else None

            self.send_json({
                "totalRuns": len(runs),
                "latest": latest,
                "history": runs
            })

        elif path.startswith("/api/runs/"):
            run_id = path.removeprefix("/api/runs/")
            result = get_run(run_id)

            if result is None:
                self.send_json({"error": "Run not found"}, 404)
            else:
                self.send_json(result)

        elif path == "/favicon.ico":
            self.respond(b"", "image/x-icon", 204)

        else:
            self.send_json({"error": "Not found"}, 404)


if __name__ == "__main__":
    print("SQLGuard dashboard: http://127.0.0.1:8765")
    ThreadingHTTPServer(
        ("127.0.0.1", 8765), Handler
    ).serve_forever()
