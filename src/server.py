import base64
import json
import os
import re
import subprocess
import threading
import time
import uuid
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HOST = "127.0.0.1"
PORT = 41920
AUTH_TOKEN = "roblox-ps-bridge"
COMMAND_TIMEOUT = 60

_cwd_lock = threading.Lock()
_current_cwd = os.getcwd()

_jobs_lock = threading.Lock()
_jobs: dict[str, dict] = {}


def decode_bytes(data: bytes) -> str:
    if not data:
        return ""
    for encoding in ("utf-8", "cp949"):
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    return data.decode("utf-8", errors="replace")


def clean_clixml(text: str) -> str:
    if not text.startswith("#< CLIXML"):
        return text
    xml_body = text.split("\n", 1)[1] if "\n" in text else ""
    if not xml_body.strip():
        return ""
    try:
        root = ET.fromstring(xml_body)
        lines: list[str] = []
        for elem in root.iter():
            if elem.tag.endswith("S") and elem.attrib.get("S") in ("Error", "Warning"):
                if elem.text:
                    cleaned = elem.text.replace("_x000D__x000A_", "\n").replace("_x000A_", "\n")
                    lines.append(cleaned)
        result = "".join(lines).strip()
        return result
    except ET.ParseError:
        return re.sub(r"<[^>]+>", "", xml_body).strip()


def run_powershell(command: str) -> tuple[str, str | None, str]:
    global _current_cwd

    marker = f"__PS_BRIDGE_CWD_{uuid.uuid4().hex}__"

    ps_script = (
        "$ProgressPreference = 'SilentlyContinue'\n"
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n"
        "$OutputEncoding = [System.Text.Encoding]::UTF8\n"
        f"{command}\n"
        f'Write-Output "{marker}$((Get-Location).Path)"\n'
    )
    encoded_cmd = base64.b64encode(ps_script.encode("utf-16-le")).decode("ascii")

    with _cwd_lock:
        working_dir = _current_cwd

    proc = subprocess.Popen(
        [
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-OutputFormat",
            "Text",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
            encoded_cmd,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=working_dir,
    )

    try:
        stdout_bytes, stderr_bytes = proc.communicate(timeout=COMMAND_TIMEOUT)
    except subprocess.TimeoutExpired:
        if os.name == "nt":
            subprocess.run(
                ["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        else:
            proc.kill()
        proc.communicate()
        return (
            f"[Timeout] Command execution exceeded {COMMAND_TIMEOUT} seconds and was terminated. "
            "(Check for an infinite loop or a command waiting for user input.)",
            None,
            working_dir,
        )

    stdout_text = decode_bytes(stdout_bytes)
    stderr_text = clean_clixml(decode_bytes(stderr_bytes).strip())

    output_lines: list[str] = []
    for line in stdout_text.splitlines():
        if line.startswith(marker):
            new_path = line[len(marker):].strip()
            if new_path and os.path.isdir(new_path):
                with _cwd_lock:
                    _current_cwd = new_path
        else:
            output_lines.append(line)

    clean_output = "\n".join(output_lines).strip()
    clean_error = stderr_text if stderr_text else None
    with _cwd_lock:
        latest_cwd = _current_cwd
    return clean_output, clean_error, latest_cwd


def _build_ps_process(command: str, marker: str, working_dir: str) -> subprocess.Popen:
    ps_script = (
        "$ProgressPreference = 'SilentlyContinue'\n"
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n"
        "$OutputEncoding = [System.Text.Encoding]::UTF8\n"
        f"{command}\n"
        f'Write-Output "{marker}$((Get-Location).Path)"\n'
    )
    encoded_cmd = base64.b64encode(ps_script.encode("utf-16-le")).decode("ascii")
    return subprocess.Popen(
        [
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-OutputFormat",
            "Text",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
            encoded_cmd,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=working_dir,
    )


def _kill_process_tree(proc: subprocess.Popen) -> None:
    if os.name == "nt":
        subprocess.run(
            ["taskkill", "/F", "/T", "/PID", str(proc.pid)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    else:
        proc.kill()


def start_powershell_job(command: str) -> tuple[str, str]:
    global _current_cwd

    job_id = uuid.uuid4().hex
    marker = f"__PS_BRIDGE_CWD_{uuid.uuid4().hex}__"

    with _cwd_lock:
        working_dir = _current_cwd

    proc = _build_ps_process(command, marker, working_dir)

    cond = threading.Condition()
    job = {
        "cond": cond,
        "output_lines": [],
        "stderr_chunks": [],
        "done": False,
        "cwd": working_dir,
        "finished_at": None,
        "seq": 0,
    }
    with _jobs_lock:
        now = time.time()
        expired = [k for k, v in _jobs.items() if v["finished_at"] and now - v["finished_at"] > 60]
        for k in expired:
            del _jobs[k]
        _jobs[job_id] = job

    def read_stdout() -> None:
        global _current_cwd
        assert proc.stdout is not None
        for raw_line in iter(proc.stdout.readline, b""):
            line = decode_bytes(raw_line).rstrip("\r\n")
            if line.startswith(marker):
                new_path = line[len(marker):].strip()
                if new_path and os.path.isdir(new_path):
                    with _cwd_lock:
                        _current_cwd = new_path
                    with cond:
                        job["cwd"] = new_path
                        job["seq"] += 1
                        cond.notify_all()
            else:
                with cond:
                    job["output_lines"].append(line)
                    job["seq"] += 1
                    cond.notify_all()

    def read_stderr() -> None:
        assert proc.stderr is not None
        for raw_chunk in iter(proc.stderr.readline, b""):
            with cond:
                job["stderr_chunks"].append(raw_chunk)
                job["seq"] += 1
                cond.notify_all()

    def monitor_job() -> None:
        t_out = threading.Thread(target=read_stdout, daemon=True)
        t_err = threading.Thread(target=read_stderr, daemon=True)
        t_out.start()
        t_err.start()

        try:
            proc.wait(timeout=COMMAND_TIMEOUT)
        except subprocess.TimeoutExpired:
            _kill_process_tree(proc)
            proc.wait()
            with cond:
                job["output_lines"].append(
                    f"[Timeout] Command execution exceeded {COMMAND_TIMEOUT} seconds and was terminated. "
                    "(Check for an infinite loop or a command waiting for user input.)"
                )
                job["seq"] += 1
                cond.notify_all()

        t_out.join(timeout=1.0)
        t_err.join(timeout=1.0)

        with _cwd_lock:
            latest_cwd = _current_cwd
        with cond:
            job["cwd"] = latest_cwd
            job["done"] = True
            job["finished_at"] = time.time()
            job["seq"] += 1
            cond.notify_all()

    threading.Thread(target=monitor_job, daemon=True).start()
    return job_id, working_dir


def get_job_status(job_id: str, since: int | None = None, wait_timeout: float = 0.0) -> dict | None:
    with _jobs_lock:
        job = _jobs.get(job_id)
    if not job:
        return None
    cond = job["cond"]
    with cond:
        if wait_timeout > 0 and since is not None and not job["done"] and job["seq"] == since:
            cond.wait_for(lambda: job["done"] or job["seq"] != since, timeout=wait_timeout)
        output_text = "\n".join(job["output_lines"]).strip()
        raw_err = b"".join(job["stderr_chunks"])
        stderr_text = clean_clixml(decode_bytes(raw_err).strip())
        return {
            "output": output_text,
            "error": stderr_text if stderr_text else None,
            "done": job["done"],
            "cwd": job["cwd"],
            "seq": job["seq"],
        }


def wait_job_initial(job_id: str, timeout: float = 0.08) -> dict | None:
    with _jobs_lock:
        job = _jobs.get(job_id)
    if not job:
        return None
    cond = job["cond"]
    with cond:
        if not job["done"]:
            cond.wait_for(lambda: job["done"], timeout=timeout)
        if not job["done"]:
            return None
        output_text = "\n".join(job["output_lines"]).strip()
        raw_err = b"".join(job["stderr_chunks"])
        stderr_text = clean_clixml(decode_bytes(raw_err).strip())
        return {
            "job_id": job_id,
            "done": True,
            "output": output_text,
            "error": stderr_text if stderr_text else None,
            "cwd": job["cwd"],
            "seq": job["seq"],
        }


class BridgeHandler(BaseHTTPRequestHandler):
    def _send_json(self, status_code: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        if parsed.path == "/ping":
            with _cwd_lock:
                cwd = _current_cwd
            self._send_json(200, {"status": "ok", "cwd": cwd})
            return

        if parsed.path == "/poll":
            token = self.headers.get("X-Auth-Token")
            if token != AUTH_TOKEN:
                self._send_json(401, {"error": "Unauthorized: Invalid or missing X-Auth-Token"})
                return
            qs = parse_qs(parsed.query)
            job_id = (qs.get("id") or [""])[0]
            if not job_id:
                self._send_json(400, {"error": "Missing 'id' query parameter"})
                return
            since_raw = (qs.get("since") or [None])[0]
            since: int | None = None
            if since_raw is not None:
                try:
                    since = int(since_raw)
                except ValueError:
                    since = None
            wait_timeout = 1.0 if since is not None else 0.0
            status = get_job_status(job_id, since=since, wait_timeout=wait_timeout)
            if not status:
                self._send_json(404, {"error": "Job not found"})
                return
            self._send_json(200, status)
            return

        self._send_json(404, {"error": "Not Found"})

    def do_POST(self) -> None:
        if self.path != "/exec":
            self._send_json(404, {"error": "Not Found"})
            return

        token = self.headers.get("X-Auth-Token")
        if token != AUTH_TOKEN:
            self._send_json(401, {"output": "", "error": "Unauthorized: Invalid or missing X-Auth-Token"})
            return

        content_length = int(self.headers.get("Content-Length", 0))
        if content_length <= 0:
            self._send_json(400, {"output": "", "error": "Empty request body"})
            return

        raw_body = self.rfile.read(content_length)
        try:
            data = json.loads(raw_body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            self._send_json(400, {"output": "", "error": f"Invalid JSON: {exc}"})
            return

        command = data.get("command")
        if not isinstance(command, str) or not command.strip():
            self._send_json(400, {"output": "", "error": "Missing or invalid 'command' field"})
            return

        try:
            if data.get("async") is True:
                job_id, cwd = start_powershell_job(command)
                immediate = wait_job_initial(job_id, timeout=0.08)
                if immediate is not None:
                    self._send_json(200, immediate)
                else:
                    self._send_json(200, {"job_id": job_id, "done": False, "cwd": cwd})
            else:
                output, error, latest_cwd = run_powershell(command)
                self._send_json(200, {"output": output, "error": error, "cwd": latest_cwd})
        except Exception as exc:
            self._send_json(500, {"output": "", "error": f"Internal Server Error: {exc}"})

    def log_message(self, format: str, *args) -> None:
        print(f"[{self.log_date_time_string()}] {self.address_string()} - {format % args}")


def main() -> None:
    server = ThreadingHTTPServer((HOST, PORT), BridgeHandler)
    print(f"PowerShell HTTP Bridge running at http://{HOST}:{PORT}")
    print(f"Initial working directory: {_current_cwd}")
    print("Press Ctrl+C to stop.")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down server...")
        server.server_close()


if __name__ == "__main__":
    main()
