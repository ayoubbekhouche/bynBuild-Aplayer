# bynBuild-Aplayer

## YouTube downloader (self-hosted)

Aplayer keeps its native Android DownloadManager for all downloads. YouTube links use the companion service in [`server/`](server/), which prepares an MP3 or MP4 file; the app then queues that file through the existing download engine. The existing purple theme and player screens are unchanged.

To enable YouTube downloads, deploy the Docker service described in [`server/README.md`](server/README.md), place it behind HTTPS, and enter its base URL and API key from the downloader settings inside Aplayer. The service is not hosted by this repository and YouTube downloads will remain unavailable until you deploy it. Only download content you own or are authorized to save.
