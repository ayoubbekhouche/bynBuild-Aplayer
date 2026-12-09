import os
import re
import tempfile
import threading
import time
from pathlib import Path
from urllib.parse import urlparse

from flask import Flask, jsonify, request, send_file
from yt_dlp import YoutubeDL

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 16 * 1024
API_KEY = os.environ.get("APPLAYER_API_KEY", "").strip()
MAX_DURATION = int(os.environ.get("MAX_VIDEO_DURATION", "14400"))
DOWNLOADS_PER_MINUTE = int(os.environ.get("DOWNLOADS_PER_MINUTE", "5"))
DOWNLOAD_SLOTS = threading.BoundedSemaphore(int(os.environ.get("MAX_CONCURRENT_DOWNLOADS", "2")))
RATE_LOCK = threading.Lock()
REQUESTS = {}


def authorized():
    if not API_KEY:
        return False
    supplied = request.headers.get("Authorization", "")
    return supplied == f"Bearer {API_KEY}"


def youtube_url(raw):
    if not raw or len(raw) > 2048:
        raise ValueError("رابط الفيديو غير صالح")
    parsed = urlparse(raw)
    host = (parsed.hostname or "").lower().rstrip(".")
    allowed = host in {"youtu.be", "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtube-nocookie.com", "www.youtube-nocookie.com"}
    if parsed.scheme != "https" or not allowed:
        raise ValueError("يسمح بروابط YouTube الآمنة فقط")
    if parsed.username or parsed.password or parsed.port:
        raise ValueError("صيغة الرابط غير مسموحة")
    return raw


def rate_limit():
    now = time.time()
    ip = request.headers.get("X-Forwarded-For", request.remote_addr or "unknown").split(",")[0].strip()
    with RATE_LOCK:
        recent = [t for t in REQUESTS.get(ip, []) if now - t < 60]
        if len(recent) >= DOWNLOADS_PER_MINUTE:
            return False
        recent.append(now)
        REQUESTS[ip] = recent
    return True


def reject_long_video(info, incomplete):
    duration = int(info.get("duration") or 0)
    if duration > MAX_DURATION:
        return f"مدة الفيديو تتجاوز الحد المسموح ({MAX_DURATION // 60} دقيقة)"
    return None


def ydl_options():
    return {
        "quiet": True,
        "no_warnings": True,
        "noplaylist": True,
        "extract_flat": False,
        "socket_timeout": 20,
        "retries": 2,
        "fragment_retries": 2,
        "max_filesize": 2 * 1024 * 1024 * 1024,
        "match_filter": reject_long_video,
    }


def video_info(url):
    with YoutubeDL({**ydl_options(), "skip_download": True}) as ydl:
        info = ydl.extract_info(url, download=False)
    duration = int(info.get("duration") or 0)
    if duration > MAX_DURATION:
        raise ValueError(f"مدة الفيديو تتجاوز الحد المسموح ({MAX_DURATION // 60} دقيقة)")
    return {
        "id": info.get("id"),
        "title": info.get("title") or "YouTube video",
        "duration": duration,
        "duration_string": info.get("duration_string") or "",
        "thumbnail": info.get("thumbnail"),
        "webpage_url": info.get("webpage_url"),
    }


@app.before_request
def protect_api():
    if request.path == "/health":
        return None
    if not authorized():
        return jsonify(error="مفتاح API غير صحيح أو غير مضبوط على الخادم"), 401
    if request.path == "/api/download" and not rate_limit():
        return jsonify(error="تجاوزت عدد التنزيلات المسموح به. حاول بعد دقيقة."), 429


@app.get("/health")
def health():
    return jsonify(status="ok", service="aplayer-youtube", api_key_required=True)


@app.get("/api/info")
def info():
    try:
        url = youtube_url(request.args.get("url", ""))
        return jsonify(video_info(url))
    except ValueError as exc:
        return jsonify(error=str(exc)), 400
    except Exception:
        app.logger.exception("metadata extraction failed")
        return jsonify(error="تعذر قراءة معلومات الفيديو. تحقق من الرابط وحاول لاحقاً."), 502


@app.get("/api/download")
def download():
    if not DOWNLOAD_SLOTS.acquire(blocking=False):
        return jsonify(error="الخادم مشغول حالياً. حاول بعد قليل."), 503

    temp_dir = tempfile.mkdtemp(prefix="aplayer-")
    try:
        url = youtube_url(request.args.get("url", ""))
        media_format = request.args.get("format", "mp3").lower()
        quality = request.args.get("quality", "192")
        if media_format not in {"mp3", "mp4"}:
            cleanup(temp_dir)
            return jsonify(error="صيغة الملف غير مدعومة"), 400
        if media_format == "mp3":
            if quality not in {"128", "192", "256", "320"}:
                cleanup(temp_dir)
                return jsonify(error="جودة MP3 غير مدعومة"), 400
            opts = {
                **ydl_options(), "outtmpl": str(Path(temp_dir) / "%(title).150B.%(ext)s"),
                "format": "bestaudio/best",
                "postprocessors": [{"key": "FFmpegExtractAudio", "preferredcodec": "mp3", "preferredquality": quality}],
            }
        else:
            if quality not in {"360", "480", "720", "1080"}:
                cleanup(temp_dir)
                return jsonify(error="جودة MP4 غير مدعومة"), 400
            height = int(quality)
            opts = {
                **ydl_options(), "outtmpl": str(Path(temp_dir) / "%(title).150B.%(ext)s"),
                "format": f"bestvideo[height<={height}]+bestaudio/best[height<={height}]/best",
                "merge_output_format": "mp4",
            }

        with YoutubeDL(opts) as ydl:
            info = ydl.extract_info(url, download=True)
            filename = ydl.prepare_filename(info)
        if media_format == "mp3":
            filename = str(Path(filename).with_suffix(".mp3"))
        elif not Path(filename).exists():
            candidates = list(Path(temp_dir).glob("*.mp4"))
            if candidates:
                filename = str(candidates[0])
        path = Path(filename)
        if not path.is_file() or path.stat().st_size == 0:
            raise RuntimeError("لم ينتج الخادم ملفاً صالحاً")
        safe_name = re.sub(r"[^A-Za-z0-9._-]", "_", path.name)[:150]
        response = send_file(path, as_attachment=True, download_name=safe_name,
                             mimetype="audio/mpeg" if media_format == "mp3" else "video/mp4",
                             conditional=True)
        response.call_on_close(lambda: cleanup(temp_dir))
        return response
    except ValueError as exc:
        cleanup(temp_dir)
        return jsonify(error=str(exc)), 400
    except Exception:
        app.logger.exception("media download failed")
        cleanup(temp_dir)
        return jsonify(error="فشل تجهيز الملف. قد يكون الفيديو غير متاح أو تعذر التحويل."), 502
    finally:
        DOWNLOAD_SLOTS.release()


def cleanup(directory):
    import shutil
    shutil.rmtree(directory, ignore_errors=True)


if __name__ == "__main__":
    if not API_KEY:
        raise SystemExit("Set APPLAYER_API_KEY before starting the service")
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
