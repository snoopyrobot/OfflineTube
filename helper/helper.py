"""OfflineTube PC helper: downloads YouTube links with yt-dlp for the phone app.

API (every call needs the X-Pair-Code header):
  GET    /ping
  POST   /jobs                {"url": ..., "have": [youtube ids], "format": "mp3" or "mp4"}
  GET    /jobs/<id>
  GET    /jobs/<id>/files/<n>
  DELETE /jobs/<id>/files/<n>  phone has it, delete the PC copy
  DELETE /jobs/<id>            cancel and clean up
Open http://localhost:8787 on this PC to see the pairing details.
"""
import hmac
import html
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

PORT = int(os.environ.get("OFFLINETUBE_PORT", "8787"))
HOME = Path(os.environ.get("OFFLINETUBE_HOME") or Path(os.environ["LOCALAPPDATA"]) / "OfflineTubeHelper")
JOBS_DIR = HOME / "jobs"
CODE_FILE = HOME / "pair-code.txt"
LOG_FILE = HOME / "helper.log"
UPDATE_STAMP = HOME / "last-update.txt"

ALLOWED_HOSTS = {"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"}
VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
FORMAT_ARGS = {
    "mp4": ["-f", "bv*[vcodec^=avc1][height<=1080]+ba[acodec^=mp4a]/b[vcodec^=avc1][height<=1080]",
            "--merge-output-format", "mp4"],
    "mp3": ["-f", "ba/b", "-x", "--audio-format", "mp3", "--audio-quality", "192K",
            "--embed-thumbnail", "--convert-thumbnails", "jpg"],
}
ABANDONED_AFTER = 60 * 60
MIN_FREE_BYTES = 2 * 1024**3
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)

jobs = {}
jobs_lock = threading.Lock()
work_lock = threading.Lock()  # one job downloads at a time


def log(text):
    with open(LOG_FILE, "a", encoding="utf-8") as f:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {text}\n")


def load_code():
    if CODE_FILE.exists():
        code = CODE_FILE.read_text(encoding="utf-8").strip()
        if code:
            return code
    alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
    code = "".join(secrets.choice(alphabet) for _ in range(8))
    CODE_FILE.write_text(code, encoding="utf-8")
    return code


def lan_ip():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("192.0.2.1", 9))  # sends nothing, just picks the outgoing interface
            return s.getsockname()[0]
        except OSError:
            return "unknown"


def valid_link(url):
    try:
        parts = urlsplit(url)
        return parts.scheme in ("http", "https") and (parts.hostname or "").lower() in ALLOWED_HOSTS
    except ValueError:
        return False


def python_exe():
    # The helper runs under pythonw.exe, but children need a real stdout.
    return str(Path(sys.executable).with_name("python.exe"))


def update_ytdlp():
    """YouTube changes often, so refresh yt-dlp at most once a day."""
    if UPDATE_STAMP.exists() and time.time() - UPDATE_STAMP.stat().st_mtime < 24 * 3600:
        return
    try:
        subprocess.run(
            [python_exe(), "-m", "pip", "install", "--disable-pip-version-check", "-q", "-U", "yt-dlp[default]"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            timeout=180, creationflags=NO_WINDOW, check=True,
        )
        UPDATE_STAMP.touch()
    except (subprocess.SubprocessError, OSError) as error:
        log(f"yt-dlp update failed, using the installed version: {error}")


class Job:
    def __init__(self, url, have, format):
        self.id = secrets.token_hex(8)
        self.url = url
        self.have = have
        self.format = format
        self.state = "listing"  # listing, downloading, done, failed
        self.error = None
        self.playlist = None
        self.playlist_id = None
        self.items = []
        self.cancelled = False
        self.process = None
        self.last_seen = time.time()
        self.dir = JOBS_DIR / self.id

    def snapshot(self):
        keys = ("index", "id", "title", "state", "progress", "error", "size")
        return {
            "id": self.id, "state": self.state, "error": self.error, "format": self.format,
            "playlist": self.playlist, "playlistID": self.playlist_id,
            "items": [{k: item.get(k) for k in keys} for item in self.items],
        }

    def run_ytdlp(self, args, on_line=None):
        """Runs yt-dlp and returns (exit code, stdout, last error line)."""
        command = [python_exe(), "-m", "yt_dlp", "--ignore-config", "--no-warnings", "--encoding", "utf-8", *args]
        process = subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace", creationflags=NO_WINDOW,
        )
        self.process = process
        if self.cancelled:
            self.kill()
        errors = []
        reader = threading.Thread(target=lambda: errors.extend(process.stderr), daemon=True)
        reader.start()
        output = []
        for line in process.stdout:
            if on_line:
                on_line(line.strip())
            else:
                output.append(line)
        process.wait()
        reader.join(5)
        self.process = None
        lines = [e.strip() for e in errors if e.strip()]
        message = next((e for e in reversed(lines) if e.startswith("ERROR:")), lines[-1] if lines else "")
        return process.returncode, "".join(output), message.removeprefix("ERROR:").strip()[:300]

    def kill(self):
        process = self.process
        if process and process.poll() is None:
            # /T also ends the ffmpeg that yt-dlp may have started.
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(process.pid)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=NO_WINDOW)

    def cancel(self):
        self.cancelled = True
        self.kill()

    def run(self):
        try:
            with work_lock:
                if not self.cancelled:
                    update_ytdlp()
                    self.dir.mkdir(parents=True, exist_ok=True)
                    self.list_items()
                    self.download_items()
        except Exception as error:  # report to the phone instead of dying silently
            log(f"job {self.id} failed: {error!r}")
            self.state, self.error = "failed", str(error)
        finally:
            if self.cancelled:
                shutil.rmtree(self.dir, ignore_errors=True)

    def list_items(self):
        code, output, error = self.run_ytdlp(["-J", "--flat-playlist", "--", self.url])
        if self.cancelled:
            return
        if code != 0 or not output.strip():
            raise RuntimeError(error or "YouTube returned nothing for that link.")
        info = json.loads(output)
        if info.get("_type") == "playlist":
            self.playlist = info.get("title") or "YouTube playlist"
            self.playlist_id = info.get("id")
            entries = info.get("entries") or []
        else:
            entries = [info]
        seen = set()
        items = []
        for entry in entries:
            video_id = (entry or {}).get("id") or ""
            if not VIDEO_ID.match(video_id) or video_id in seen:
                continue
            seen.add(video_id)
            items.append({
                "index": len(items), "id": video_id, "title": entry.get("title") or video_id,
                "state": "have" if video_id in self.have else "waiting",
                "progress": 0.0, "error": None, "size": None, "path": None,
            })
        if not items:
            raise RuntimeError("No videos found. Paste a link to a playlist or a video.")
        self.items = items

    def download_items(self):
        if self.cancelled:
            return
        self.state = "downloading"
        for item in self.items:
            if self.cancelled:
                return
            if item["state"] == "waiting":
                self.download(item)
        self.state = "done"

    def download(self, item):
        if shutil.disk_usage(self.dir).free < MIN_FREE_BYTES:
            item["state"], item["error"] = "failed", "The PC is almost out of disk space."
            return
        item["state"] = "downloading"

        def on_line(line):
            # Video and audio arrive as separate files, so this can run 0-100% twice.
            match = re.match(r"^PROGRESS\s+([\d.]+)%", line)
            if match:
                item["progress"] = float(match.group(1)) / 100

        target = self.dir / f"{item['id']}.{self.format}"
        code, _, error = self.run_ytdlp([
            *FORMAT_ARGS[self.format], "--no-playlist", "--newline", "--no-mtime",
            "--progress-template", "download:PROGRESS %(progress._percent_str)s",
            "-o", str(self.dir / "%(id)s.%(ext)s"),
            "--", f"https://www.youtube.com/watch?v={item['id']}",
        ], on_line)
        if self.cancelled:
            return
        if code == 0 and target.exists():
            item["path"], item["size"] = target, target.stat().st_size
            item["progress"], item["state"] = 1.0, "ready"
        else:
            item["state"], item["error"] = "failed", error or "Download failed."
            log(f"{item['id']} failed: {item['error']}")


def remove_job(job):
    with jobs_lock:
        jobs.pop(job.id, None)
    job.cancel()
    shutil.rmtree(job.dir, ignore_errors=True)


def clean_up_forever():
    while True:
        time.sleep(60)
        with jobs_lock:
            stale = [j for j in jobs.values() if time.time() - j.last_seen > ABANDONED_AFTER]
        for job in stale:
            log(f"job {job.id} abandoned, cleaning up")
            remove_job(job)


class Handler(BaseHTTPRequestHandler):
    server_version = "OfflineTube"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 60

    def log_message(self, *args):
        pass  # pythonw has no console

    def reply(self, status, body=None, content_type="application/json"):
        data = body.encode() if isinstance(body, str) else json.dumps(body or {}).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        if status >= 400:
            self.close_connection = True
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        given = self.headers.get("X-Pair-Code", "").strip().upper()
        if hmac.compare_digest(given.encode(), CODE.encode()):
            return True
        time.sleep(1)  # makes guessing the code hopeless
        self.reply(401, {"error": "Wrong pairing code."})
        return False

    def find(self):
        """Returns (job, item) for the path; sends a 404 and returns None if there is no match."""
        match = re.match(r"^/jobs/([0-9a-f]{16})(?:/files/(\d+))?$", self.path)
        with jobs_lock:
            job = jobs.get(match.group(1)) if match else None
        if job is None:
            self.reply(404, {"error": "The PC no longer has this import. Start it again."})
            return None
        job.last_seen = time.time()
        if match.group(2) is None:
            return job, None
        index = int(match.group(2))
        if index >= len(job.items):
            self.reply(404, {"error": "No such file."})
            return None
        return job, job.items[index]

    def do_GET(self):
        if self.path == "/":
            return self.pairing_page()
        if not self.authorized():
            return
        if self.path == "/ping":
            return self.reply(200, {"ok": True})
        found = self.find()
        if not found:
            return
        job, item = found
        if item is None:
            return self.reply(200, job.snapshot())
        self.send_video(job, item)

    def send_video(self, job, item):
        if item["state"] != "ready":
            return self.reply(409, {"error": "That video isn't ready."})
        with open(item["path"], "rb") as f:
            self.send_response(200)
            self.send_header("Content-Type", "audio/mpeg" if job.format == "mp3" else "video/mp4")
            self.send_header("Content-Length", str(item["size"]))
            self.end_headers()
            try:
                while chunk := f.read(1024 * 1024):
                    self.wfile.write(chunk)
                    job.last_seen = time.time()
            except OSError:
                self.close_connection = True  # phone went away, it will retry

    def pairing_page(self):
        # Only for this PC. The Host check stops other websites from reading it via DNS tricks.
        host = self.headers.get("Host", "").rsplit(":", 1)[0]
        if self.client_address[0] != "127.0.0.1" or host not in ("localhost", "127.0.0.1"):
            return self.reply(404, {"error": "Not found."})
        self.reply(200, f"""<!doctype html><meta charset="utf-8"><title>OfflineTube helper</title>
<body style="font:18px system-ui;max-width:32em;margin:4em auto;line-height:1.6">
<h1>OfflineTube helper is running</h1><p>In the phone app, open <b>YouTube</b> and enter:</p>
<p>PC address: <b>{html.escape(lan_ip())}</b><br>Code: <b>{html.escape(CODE)}</b></p>
<p>Phone and PC must be on the same Wi-Fi.</p>""", "text/html; charset=utf-8")

    def do_POST(self):
        if not self.authorized():
            return
        if self.path != "/jobs":
            return self.reply(404, {"error": "Not found."})
        try:
            length = int(self.headers.get("Content-Length", ""))
            if not 0 < length <= 1_000_000:
                raise ValueError
            body = json.loads(self.rfile.read(length))
            url = body["url"].strip()
            have = {v for v in body.get("have", []) if isinstance(v, str)}
            file_format = body.get("format", "mp4")  # app 1.1 doesn't send it and expects mp4
            if file_format not in ("mp3", "mp4"):
                raise ValueError
        except (ValueError, KeyError, TypeError, AttributeError):
            return self.reply(400, {"error": "Bad request."})
        if not valid_link(url):
            return self.reply(400, {"error": "That isn't a YouTube link."})
        job = Job(url, have, file_format)
        with jobs_lock:
            if len(jobs) >= 5:
                return self.reply(429, {"error": "Too many imports at once."})
            jobs[job.id] = job
        threading.Thread(target=job.run, daemon=True).start()
        self.reply(200, job.snapshot())

    def do_DELETE(self):
        if not self.authorized():
            return
        found = self.find()
        if not found:
            return
        job, item = found
        if item is None:
            remove_job(job)
        elif item["state"] == "ready":
            item["state"] = "sent"
            Path(item["path"]).unlink(missing_ok=True)
        self.reply(200)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = False  # on Windows, reuse would let two helpers share the port


if __name__ == "__main__":
    HOME.mkdir(parents=True, exist_ok=True)
    CODE = load_code()
    try:
        server = Server(("0.0.0.0", PORT), Handler)
    except OSError as error:
        log(f"not starting, port {PORT} is unavailable (already running?): {error}")
        sys.exit(1)
    # Only after the port is ours, so a second copy can't wipe a running import.
    shutil.rmtree(JOBS_DIR, ignore_errors=True)
    JOBS_DIR.mkdir(parents=True, exist_ok=True)
    threading.Thread(target=clean_up_forever, daemon=True).start()
    log(f"listening on port {PORT}")
    server.serve_forever()
