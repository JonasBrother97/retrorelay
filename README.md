<div align="center">

# RetroRelay

**Pick a game from a torrent pack and send it to Batocera.**

A self-hosted **qBittorrent → Batocera** companion written in **Zig**.

[![CI](https://github.com/JonasBrother97/retrorelay/actions/workflows/ci.yml/badge.svg)](https://github.com/JonasBrother97/retrorelay/actions/workflows/ci.yml)
[![Docker Hub](https://img.shields.io/docker/v/jonasbrother97/retrorelay?label=Docker%20Hub&logo=docker&logoColor=white)](https://hub.docker.com/r/jonasbrother97/retrorelay)
[![Zig](https://img.shields.io/badge/Zig-0.17.1-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/download/)
[![Buy Me a Coffee](https://img.shields.io/badge/Support-Buy%20Me%20a%20Coffee-ffdd00?logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/jonasbrother97)

[Getting started](#getting-started) · [Configuration](#configuration) · [Tests](#tests) · [Report a bug](https://github.com/JonasBrother97/retrorelay/issues)

</div>

## How it works

1. Paste one or more magnet/direct HTTPS links separated by spaces, upload several `.torrent` files at once, or open an existing configured pack.
2. Filter by game name and region (only regions present in the selected pack are offered), review the filename tags, size and estimated action, then select the files you want and choose an output destination. A pack can point at several folders of the same torrent, each with its own console, so mixed collections are imported in one pass.
3. Use **Baixados** to see files marked in qBittorrent that already reached 100%. They are checked in the interface and only enter the import queue when you submit the selection. Games already in the import queue stay checked and are listed under **Baixando**, next to the completed count. **Atualizar do qBittorrent** refreshes that status from torrent metadata.
4. RetroRelay waits for each selected file to reach 100%, even when the torrent itself was already reported as complete.
5. It copies playable files or extracts disc ZIPs, then publishes the completed game folder. Refresh the game list from Batocera after the job is ready.

Directly playable files (cartridge ZIPs, ISO, CHD, RVZ and similar) are hardlinked into the destination by default, so they keep a single copy on disk and survive removal from qBittorrent. Disc archives that need extraction still produce new files. Set `RELAY_LINK_MODE=copy` when downloads and ROMs are on different filesystems or mounts; the app falls back to a copy when linking fails.

Update and DLC packs are modeled as companions, not games. Mark a pack with **Marcar como updates/DLC**; it is hidden from the normal pack selector unless **Mostrar packs de updates/DLC** is checked. The role is also set per folder: a single torrent can mix a console folder and an updates/DLC folder, and a pack with at least one games folder is listed as a normal pack. Folders marked as updates/DLC stay out of the game list but still match base games. When a base game is imported, RetroRelay matches update/DLC files by normalized title and region, in the same pack and in companion packs of the same platform, and downloads only those files. **Baixar updates/DLC faltantes** runs the same check for every game already downloaded in the pack and queues only the missing companions, keeping the newest update version. Selecting **Todos os packs** in the pack list runs both **Baixar updates/DLC faltantes** and **Reprocessar publicados** across every pack instead of just the selected one. Games with a published output show an **Importado** marker and per-game **Remover** and **Reprocessar** actions. Remover deletes only the Batocera folder; Reprocessar rewrites the output using the current rules without downloading again. **Reprocessar publicados** does the same for every published item in the pack and skips active downloads; it migrates older flat outputs (for example past Xbox 360 title updates) into the current layout. **Importar baixados** queues every base game already at 100% in qBittorrent that has no job yet, so downloaded games that were never selected appear in Batocera; with **Todos os packs** it does this for every pack. The torrent and downloaded file stay in qBittorrent. The import queue is paginated and each row has a **Remover** action that also cancels the qBittorrent file when the job is still active. Companions go to the final folders the emulator reads from Batocera's shared userdata, never inside `roms/<platform>`. Vita base games are extracted to `saves/psvita/ux0/app/<TITLEID>` and get a `<name> [<TITLEID>].psvita` launcher in `roms/psvita`; Vita updates go to `saves/psvita/ux0/patch/<TITLEID>` and DLC to `saves/psvita/ux0/addcont/<TITLEID>/<DLCID>`, but only when that title is installed in `ux0/app`; otherwise the job explains that the base release is missing. Xbox 360 title updates are placed as STFS files in `saves/xbox360/0000000000000000/<TITLEID>/000B0000/`, replacing older title updates for the same title. Other platforms still fall back to `UPDATES_DIR/<platform>`. Everything lands on the same SMB share Batocera uses, so no copy step is needed; only emulator-specific installation that has no folder convention stays manual. Matching uses filename tags such as `[UPD]`, `[Update]`, `[DLC]`, `(Update)` and `(DLC)`; import the companion pack directly when the names do not match. Only one update is queued per game: when several regional or language variants exist, the app prefers an exact region match, then the language matching the game's region, then the newest version. Language-specific updates (for example `(World) (De)`) are ignored unless the base game is from that language's region.

The **qBittorrent** button in the header shows the configured URL, downloads root, connection status and qBittorrent/Web API versions, and runs a connection test. Credentials stay in the environment or Kubernetes Secret; the app never returns the API key and stores no connection settings of its own.

New magnets fetch metadata before stopping, and new packs stay stopped while RetroRelay deselects their files. Existing packs retain their selections. Links are limited to explicit HTTPS hosts and the downloader does not follow redirects. Use an uploaded `.torrent` for other sources. The original stays in qBittorrent for seeding. A stopped pack with other incomplete files selected requires a selection review in qBittorrent before RetroRelay will start it. A conflicting destination is reported for manual resolution, and archive paths and PS1 CUE references are validated before publishing.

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

The published image is built from `debian:trixie-slim` pinned by digest and never upgraded wholesale: the runtime installs only the named packages it needs, from the base image plus the `trixie-security` archive, so every change is visible in the `Dockerfile`. Updating the base is a deliberate digest change.

### Build from source

Install Zig 0.17.1, make, a C toolchain and the development packages for libcurl, libarchive, SQLite and libmicrohttpd. Run `make`, set the environment variables below, and start `./retrorelay`. Native runs bind to loopback by default.

## Tests

CI runs the same checks on every push and pull request, and repeats them before a release:

| Job | What it runs |
| --- | --- |
| Source security | Gitleaks and TruffleHog over the whole history, `node --check` on the interface scripts and a parse of `index.html` |
| Formatting | `zig fmt --check main.zig torrent.zig` |
| Unit tests | `zig test torrent.zig`, inside the pinned toolchain (`docker build --target unit`) |
| Build and smoke | `make && python3 tests/smoke.py` |
| Image build | `docker build --target runtime`, cached and exported as an artifact |
| Container smoke test | Starts the published image, checks `/health`, the page and that it still runs as UID 1000 |
| Syft SBOM | SPDX document of the runtime image, kept 14 days |
| Grype | Scans the SBOM and fails on fixable high/critical findings |
| Trivy | Scans the image and fails on fixable high/critical findings |

A `v*` tag additionally runs **Publish image**: it verifies the tag is semantic, that the commit belongs to `main`, that the image labels carry the version and revision, and only then pushes `jonasbrother97/retrorelay` to Docker Hub with `latest`, `major.minor` and `version` tags, provenance and an image SBOM. It needs the repository secret `DOCKERHUB_TOKEN` and the variable or secret `DOCKERHUB_USERNAME`; the `dockerhub` environment can hold approvals.

The smoke test starts the compiled server with an in-process qBittorrent fixture, so no real qBittorrent instance is needed. It covers torrent ingestion, per-file selection, extraction, PS1/PS2/PSP publishing, companions, reprocessing, the queue filters and the write validation.

## Configuration

Set these values in your environment or in an untracked `.env` for Docker:

| Setting | Purpose |
| --- | --- |
| `QBIT_URL` | qBittorrent Web API base URL, reachable from RetroRelay |
| `QBIT_API_KEY` | qBittorrent Web API bearer key, kept outside Git |
| `RELAY_PACKS` | Optional existing packs, as a JSON array with `hash` and `platform`. Names come from the torrent folders and can be changed in the interface |
| `RELAY_DESTINATIONS` | Optional JSON array of extra destinations with unique `id`, `label`, mounted `root` and optional display path `display`. The interface can rename a destination; the path stays in this configuration |
| `BATOCERA_ROMS_LABEL` | Optional host path shown in the interface for the default Batocera destination |
| `TORRENT_LINK_HOSTS` | Comma-separated HTTPS domains for direct links, defaults to the MiNERVA Archive domains |
| `QBIT_DOWNLOADS_ROOT` | Path prefix as reported by qBittorrent, default `/downloads/torrents` |
| `DOWNLOADS_DIR` | Mount corresponding to that path prefix, default `/downloads` in Docker |
| `BATOCERA_ROMS_DIR` | Batocera ROM tree, default `/roms` in Docker |
| `RELAY_DB` | SQLite file, default `/data/retrorelay.db` in Docker |
| `UPDATES_DIR` | Fallback root for update/DLC companion packs on platforms without a Batocera final layout; files are published under `<root>/<platform>` |
| `BATOCERA_SAVES_DIR` | Batocera `saves` root used for Vita and Xbox 360 content; defaults to the `saves` folder next to `BATOCERA_ROMS_DIR` |
| `RELAY_WORKERS` | Number of parallel publish workers, 1–4 (default 1). Two workers usually help because extraction is CPU- and disk-bound; more than two can thrash a single HDD |
| `RELAY_MAX_EXTRACT_GB` | Maximum extracted size per archive/job, in GiB (1–4096, default 160). Guards against zip bombs and corrupt archives; raise it for very large disc images |
| `RELAY_LINK_MODE` | `hardlink` (default) links directly playable files instead of copying them; `copy` duplicates. Hardlinks need downloads and ROMs on the same filesystem/mount |
| `BIND_ADDRESS`, `PORT` | Listen address and port, default native `127.0.0.1:8686` |

Example pack configuration:

```dotenv
RELAY_PACKS=[{"hash":"0123456789abcdef0123456789abcdef01234567","platform":"ps2"}]
```

**Onde vou jogar** lists the destinations this deployment offers. A destination is a path mounted into the container, so adding one is deployment configuration, not an interface setting; the interface only renames it (the override lives in SQLite, and an empty name returns to the configured label). Mount each place you play on, then name it for what it is:

```dotenv
RELAY_DESTINATIONS=[{"id":"pc","label":"PC pessoal","root":"/mnt/pc/roms","display":"\\\\DESKTOP-ABC\\roms"},{"id":"outro","label":"Outro PC","root":"/mnt/outro/roms"}]
```

The default `Batocera` destination uses `BATOCERA_ROMS_DIR` and shows `BATOCERA_ROMS_LABEL` in the interface. Mounts must be distinct paths; overlapping roots are rejected at startup.

RetroRelay covers the main file-based consoles and handhelds found in No-Intro and Redump sets (Nintendo, Sega, Sony, Microsoft, Atari, NEC, SNK, Bandai and others), plus arcade sets for FBNeo and MAME. Arcade ROM zips are copied as-is to `roms/fbneo` or `roms/mame`; select the console in **Console do pack** when the pack name does not identify it. Arcade romsets, computer systems and folder-based titles (for example PS4 and Wii U folder installs, or PS3 `.ps3` folders) do not fit the one-file-per-game model and are not imported; Wii U single-file `.wua`, `.wud` and `.wux` dumps are imported as regular disc files. PS3 decrypted ISO, PSN and SquashFS images are handled as regular disc files. Console detection checks the pack and file paths, with a manual override. Region, revision, disc number and language tags come from filenames. Supported cartridge ZIPs pass through unchanged. Disc archives are extracted and PS1 CUE tracks within the ZIP are validated. Separate disc archives remain separate game folders. CUE tracks inside disc archives are validated before publishing. Vita ZIPs are installed into `saves/psvita/ux0/app/<TITLEID>` and exposed to Batocera through a `.psvita` launcher named with the title ID, so Vita3K starts the installed game directly; NoNpDrm archives keep their title folder and Mai dumps are identified by `sce_sys/param.sfo`. PSN content dumps that ship a retail `.pkg` with `work.bin` go to `saves/psvita/ux0/pkg/<TITLEID>` — the title ID is read from the content id in the package header — and still get the launcher, so the game appears in Batocera and starts once the package is installed in Vita3K. Switch game files are copied or extracted, while emulator-specific update and DLC installation remains in the emulator. Xbox images must already be in XISO format for xemu; RetroRelay copies them unchanged. The console shown for each game comes from the pack folder, and the per-game console selector only appears when the pack does not identify one. **Pastas e consoles do pack** lists the paths inside the torrent used by the pack, each with an optional console and a role (games or updates/DLC). **Escolher pastas** opens a filterable folder list for multi-selection, and typing a path appends another folder. A single torrent can feed several folders at once; each content keeps its own console and role, and the game list merges the games folders. Adding a `.torrent` or link opens a setup dialog with the pack name and the folders already configured (or the torrent root), so the first folder can be a console, another folder another console, and another one updates/DLC.

Pack names are derived from the deepest folder shared by the torrent files, so MiNERVA packs show the console instead of the site name. The interface can rename a pack; the override is stored in `pack-names.json` next to the SQLite file (an empty name returns to the automatic label). Each folder has its own console selector; **Automático** returns to detection for that folder. When a torrent mixes collections or nests the games inside a subfolder, **Pastas e consoles do pack** selects the folders that hold the real content; only files directly in those folders are listed, detected and imported — files inside subfolders are left out unless the subfolder is chosen as well (empty means the torrent root, which includes every file). Each folder is detected on its own, and the automatic pack label comes from the shared folder only while there is a single content; with several contents the torrent name stays until renamed. After adding a `.torrent`, the setup dialog reports the final pack name it selected and lets you adjust the folders before saving. Configured packs keep the platform from `RELAY_PACKS`. Packs are listed alphabetically. Removing a pack offers app-only, app plus qBittorrent torrent, or app plus torrent and downloaded files. An optional checkbox also deletes the published game folders in the Batocera tree (hardlinks or copies), without touching saves. Job history for the removed pack is cleared. Torrent ingestion supports BitTorrent v1 (including v1-compatible hybrids). Use qBittorrent to configure trackers, seed settings or custom pack layouts. A magnet needs a peer to obtain metadata. The generic destination uses the same platform subdirectories as Batocera for an operator-managed folder.

The container image is published by the pipeline: a `v*` tag (or a manual workflow run) builds linux/amd64 after the formatting, unit and smoke jobs pass and pushes `jonasbrother97/retrorelay` to Docker Hub, using the `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` repository secrets.

## References

- [qBittorrent Web API](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-5.0%29)
- [Batocera disc image formats](https://wiki.batocera.org/disk_image_compression)
- [Prontarr](https://github.com/JonasBrother97/prontarr)
