# Aplayer private YouTube service

This is a self-hosted companion API for Aplayer. It uses `yt-dlp` and FFmpeg on your own server; it is not a public relay. The Flutter app requests metadata from `/api/info` and asks `/api/download` to prepare an MP3 or MP4 file. Android's existing DownloadManager then downloads that file into `Music/Aplayer`.

## Deploy

1. Install Docker Engine and the Docker Compose plugin on a Linux server.
2. Copy this `server` directory to the server.
3. Run `cp .env.example .env`, then replace `APPLAYER_API_KEY` with a long random secret.
4. Run `docker compose up -d --build`.
5. Put the service behind an HTTPS reverse proxy (Caddy, Nginx, or Traefik). The container binds to `127.0.0.1:8080`; do not expose it directly to the public internet without HTTPS and authentication.
6. In Aplayer Downloader, open the network/settings icon, enter the public HTTPS base URL and the same API key, then save.

Check `https://YOUR_HOST/health` for service status. The health route is intentionally unauthenticated and reveals no secrets.

## API

- `GET /health`
- `GET /api/info?url=YOUTUBE_URL` with `Authorization: Bearer YOUR_KEY`
- `GET /api/download?url=YOUTUBE_URL&format=mp3&quality=192` with the same header
- MP3 qualities: 128, 192, 256, 320 kbps
- MP4 height limits: 360, 480, 720, 1080p

The service only accepts HTTPS YouTube URLs, rejects playlists by default, caps duration (default 4 hours), limits concurrent downloads, and applies a per-IP request limit. Keep the API key private. Use only for videos and audio you own or are otherwise authorized to download, and comply with YouTube's terms and local law. Availability and formats remain subject to YouTube changes; keep yt-dlp updated.
