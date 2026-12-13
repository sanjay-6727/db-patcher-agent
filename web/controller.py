
import subprocess
import threading
import uuid
from pathlib import Path
from datetime import datetime, timezone

ROOT = Path(__file__).resolve().parents[1]

LOCK = threading.Lock()

JOB = {
    "id": None,
    "mode": None,
    "status": "IDLE",
    "output": [],
    "exitCode": None,
    "startedAt": None,
    "finishedAt": None
}

ALLOWED_MODES = {"Diagnostics", "Validate"}


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def get_status():
    with LOCK:
        return {
            **JOB,
            "output": list(JOB["output"])
        }


def execute(mode):
    process = None

    try:
        command = [
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-File",
            str(ROOT / "Invoke-SQLGuard.ps1"),
            "-Config",
            str(ROOT / "config.json"),
            "-Mode",
            mode
        ]

        process = subprocess.Popen(
            command,
            cwd=str(ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
            bufsize=1,
            shell=False
        )

        for line in process.stdout:
            with LOCK:
                JOB["output"].append(line.rstrip())
                JOB["output"] = JOB["output"][-1000:]

        code = process.wait()

        with LOCK:
            JOB["exitCode"] = code
            JOB["status"] = "FINISHED" if code == 0 else "FAILED"

    except Exception as error:
        with LOCK:
            JOB["output"].append(str(error))
            JOB["status"] = "FAILED"

    finally:
        with LOCK:
            JOB["finishedAt"] = utc_now()


def start_job(mode):
    if mode not in ALLOWED_MODES:
        return {"error": "Execution mode not permitted"}, 400

    with LOCK:
        if JOB["status"] == "RUNNING":
            return {"error": "Another execution is running"}, 409

        JOB.update({
            "id": str(uuid.uuid4()),
            "mode": mode,
            "status": "RUNNING",
            "output": [],
            "exitCode": None,
            "startedAt": utc_now(),
            "finishedAt": None
        })

        job_id = JOB["id"]

    threading.Thread(
        target=execute,
        args=(mode,),
        daemon=True
    ).start()

    return {"id": job_id, "status": "RUNNING"}, 202
