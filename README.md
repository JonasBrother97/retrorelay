<div align="center">

# RetroRelay

**Pick a game from a torrent pack and send it to Batocera.**

A self-hosted **qBittorrent → Batocera** companion written in **Zig**.

[Docker Hub](https://hub.docker.com/r/jonasbrother97/retrorelay) · [Getting started](#getting-started) · [Configuration](#configuration) · [Report a bug](https://github.com/JonasBrother97/retrorelay/issues) · [Buy me a coffee](https://buymeacoffee.com/jonasbrother97)

</div>

## How it works

1. Add the MiNERVA pack to qBittorrent and make sure its metadata is available. Add its hash and platform to RetroRelay's configuration.
2. Search the pack by filename and choose a game. RetroRelay raises the priority of the chosen file while preserving existing selections.
3. RetroRelay waits for that file to reach 100%, even when the torrent itself was already reported as complete.
4. It copies playable disc images or extracts ZIP archives, then publishes the completed game folder to `roms/psx` or `roms/ps2`. Refresh the game list from Batocera after the job is ready.

The original stays in qBittorrent for seeding. A stopped pack with other incomplete files selected requires a selection review in qBittorrent before RetroRelay will start it. A conflicting destination is reported for manual resolution, and archive paths and PS1 CUE references are validated before publishing.

## Getting started

### Docker

The initial container build targets Linux amd64. Build manually from a checkout or use a published tag listed on [Docker Hub](https://hub.docker.com/r/jonasbrother97/retrorelay/tags).

```sh
docker build -t retrorelay:local .
docker volume create retrorelay-data
docker run --rm --name retrorelay \
  --env-file .env \
  -p 127.0.0.1:8686:8686 \
  -v /path/to/torrent-downloads:/downloads:ro \
  -v /path/to/batocera/roms:/roms \
  -v retrorelay-data:/data \
  retrorelay:local
```

Open [RetroRelay locally](http://127.0.0.1:8686). For network access, put the service behind Authentik or another authenticating reverse proxy, and make the backend unreachable to clients that can bypass the proxy. The container runs as UID/GID 1000 and needs write access to the platform folders and SQLite volume. The app operates with one instance per database.

### Build from source

Install Zig 0.17.1, make, a C toolchain and the development packages for libcurl, libarchive, SQLite and libmicrohttpd. Run `make`, set the environment variables below, and start `./retrorelay`. Native runs bind to loopback by default.

## Configuration

Set these values in your environment or in an untracked `.env` for Docker:

| Setting | Purpose |
| --- | --- |
| `QBIT_URL` | qBittorrent Web API base URL, reachable from RetroRelay |
| `QBIT_API_KEY` | qBittorrent Web API bearer key, kept outside Git |
| `RELAY_PACKS` | JSON array of objects with `hash`, `platform` (`psx` or `ps2`) and display `name` |
| `QBIT_DOWNLOADS_ROOT` | Path prefix as reported by qBittorrent, default `/downloads/torrents` |
| `DOWNLOADS_DIR` | Mount corresponding to that path prefix, default `/downloads` in Docker |
| `BATOCERA_ROMS_DIR` | Batocera ROM tree, default `/roms` in Docker |
| `RELAY_DB` | SQLite file, default `/data/retrorelay.db` in Docker |
| `BIND_ADDRESS`, `PORT` | Listen address and port, default native `127.0.0.1:8686` |

Example pack configuration:

```dotenv
RELAY_PACKS=[{"hash":"0123456789abcdef0123456789abcdef01234567","platform":"ps2","name":"Redump • PlayStation 2"}]
```

The first release focuses on existing PS1/PS2 torrent packs, ZIP disc images and supported unarchived disc formats. Use the qBittorrent Web UI to manage the torrents themselves. Only GitHub and manual container publication are planned for this initial phase. Automated deployments and image scans such as Trivy can follow once the release process is stable.

## References

- [qBittorrent Web API](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29)
- [Batocera disc image formats](https://wiki.batocera.org/disk_image_compression)
- [Prontarr](https://github.com/JonasBrother97/prontarr)
