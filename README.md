# simple-media-transcoder

A small macOS shell script for converting a media library to HEVC/H.265.

There are capable tools for automated media transcoding, but some setups do not need a server, web UI, database, worker nodes, or a complex workflow. Sometimes an FFmpeg script and a cron job are enough.

If you _do_ want a dashboard, scheduling, per-library quality settings, and a history database, there is now an optional background service for macOS — see [Background service & web UI](#background-service--web-ui). The plain CLI below keeps working exactly as before.

`transcode.sh` recursively scans a media folder and:

* Skips files that are already HEVC/H.265 or AV1/VP9
* Never touches sources it would degrade: 10-bit, HDR/Dolby Vision, interlaced, or larger than 1080p
* Skips files modified in the last hour (may still be importing)
* Encodes other video files to HEVC using Apple VideoToolbox hardware acceleration
* Tries hardware decoding first and falls back to software decoding when needed
* Keeps the original resolution
* Copies audio tracks, subtitles, chapters, attachments, and metadata
* Replaces the original only after verifying the output (duration, streams, a full
  software decode of the new video with a frame count, and an unchanged source)
* Keeps the original when the transcoded file is not smaller
* Shows separate scanning, transcoding, and per-file encode progress with relative paths

Supported containers: MKV, MP4, M4V, and MOV.

## Requirements

Install FFmpeg with Homebrew:

```bash
brew install ffmpeg
```

## Usage

```bash
chmod +x transcode.sh
./transcode.sh "/Volumes/YourNAS/Media"
```

You can pass multiple folders. The script scans each folder first, then
transcodes one combined queue:

```bash
./transcode.sh "/Volumes/YourNAS/Movies" "/Volumes/YourNAS/Shows"
```

The default quality setting is `80` (near-transparent on 1080p remuxes; 65-70
visibly smeared grain). Override it for a specific run with:

```bash
QUALITY=75 ./transcode.sh "/Volumes/YourNAS/Media"
```

## Trying it on a single file

Before running the transcoder on a whole library, you can test-drive it against
one file. `tryout.sh` encodes a single file to a sidecar output **without
touching the original** and reports the input size, output size, and space
saved:

```bash
chmod +x tryout.sh
./tryout.sh "/Volumes/YourNAS/Media/example.mkv"
```

It reuses `transcode.sh`'s probing and FFmpeg encode command, so the result
matches what a real run would produce.

Sweep several quality values to pick one before committing to a library run:

```bash
QUALITIES="55 65 70 80" ./tryout.sh "/Volumes/YourNAS/Media/example.mkv"
```

Encoded sidecar files are kept (named `example.tryout-q70.mkv`, etc.) so you can
compare them visually. Set `KEEP=0` to delete each one after measuring when you
only care about the sizes.

## Background service & web UI

Beyond the one-shot CLI, SMT can run as an always-on macOS background service with
a small web UI to start, stop, and schedule runs, configure libraries (each with
its own quality), run several transcodes in parallel, and watch live progress. Every
processed file is logged to
SQLite: path, size before/after, space saved, whether it was replaced (only when
the HEVC output is smaller), the decode path used (hardware/software), the
encoder, and the encode time.

It is built on [Bun](https://bun.sh) with zero external dependencies — Bun's
built-in HTTP server, `bun:sqlite`, and process spawning. The service simply
orchestrates the same `transcode.sh` you use from the CLI.

### Requirements

In addition to FFmpeg, install Bun:

```bash
curl -fsSL https://bun.sh/install | bash
```

### Install (auto-start at login)

```bash
bash install/install.sh
```

This installs a per-user LaunchAgent (`ch.marvinvr.smt`) that starts the service
at login and restarts it if it crashes. It runs as you, so it can see your
mounted volumes under `/Volumes`.

Then open the web UI:

* On this Mac: <http://localhost:8787>
* From your phone or another device on the same network:
  `http://<your-mac-name>.local:8787`

There is no login — the dashboard is open to anyone who can reach it on your
network, so keep it on a trusted LAN.

### Using it

* **Settings** → add your library folders, each with its own quality (1–100).
  Paths are stored in SQLite, so you never have to type them again.
* **Run now** transcodes all enabled libraries. **Stop** aborts safely — originals
  are only ever replaced after a verified, smaller HEVC output, so a stop at worst
  discards an in-progress temporary file.
* **Concurrency** — run several transcodes at once (Settings, or adjust it live
  during a run). Scanning can probe multiple files in parallel too.
* **Schedule** a daily or weekly automatic run in Settings (the service has its own
  scheduler; no cron needed).
* The dashboard shows live per-file progress, projected time left and savings for the
  active run, lifetime space saved, recent files, and past runs.

### Stage 2: x265 for grainy sources

VideoToolbox handles film grain badly: grainy Blu-ray remuxes often come out
larger than the source. The service (not the plain CLI) therefore has a second
stage:

1. A file is encoded with VideoToolbox as usual. If that saves less than 30 %, or
   the result is still above 8 Mbps in total, the result is dropped and the file
   goes to the stage 2 queue. Sources of 6 Mbps or less (at 1080p, 3.3 Mbps at
   720p) never do.
2. Stage 2 encodes the original with `libx265` (medium, CRF 24, 10-bit). It is
   used if it saves at least 15 % and is smaller than the stage 1 result.
   Otherwise the stage 1 result is used if that was smaller than the source, else
   the original stays.

In TV libraries (recognised by their path, e.g. `TV-Shows`), stage 2 also converts
DTS-HD MA audio to E-AC-3 640k, 7.1 becoming 5.1. All other audio is copied,
including Atmos and DTS:X.

After its stage 2 attempt a file is settled and not tried again unless it changes
on disk. An attempt that ends in an error is repeated once. Files that stage 1
handled before stage 2 existed get one attempt too: those kept as "not smaller",
and those replaced at q80 or higher that saved less than 30 % and are still above
8 Mbps.

Stage 2 runs next to the regular queue with its own two slots, at low CPU
priority, so a backlog does not hold up new files. A scheduled run starts no new
x265 encode after 6 hours, and any run stops starting them at the next scheduled
time. The rest continues in the next run. Files on the priority list go first,
then files that are new in this run, then the backlog in random order.

### Replaced originals

The service does not delete an original when it replaces it, because that would
break playback for anyone streaming the file. It moves it to
`/Volumes/Bulk/.smt-originals/<path within the library>` and deletes it there
after 3 days. Anything else you put in that folder is deleted by the same rule,
counted from when the service first sees it. The folder must be on the same volume
as the libraries and outside of them. Set `originalsDir` to `""` to overwrite
originals right away.

### Advanced settings

These have no field in the web UI. Edit `config.json`, then restart the service
(it reads the file only at startup). Missing keys use these defaults:

```json
{
  "stage2": {
    "concurrency": 2,
    "minSavedPct": 30,
    "maxKbps": 8000,
    "minSourceKbps1080": 6000,
    "gainPct": 15,
    "hours": 6,
    "tvPathPattern": "(^|/)(tv|tv[-_ ]?shows?|shows|series)(/|$)"
  },
  "priority": [
    { "path": "Friends", "from": "S02E13" },
    { "path": "Friends", "to": "S02E12" }
  ],
  "originalsDir": "/Volumes/Bulk/.smt-originals",
  "originalsKeepDays": 3
}
```

`stage2.concurrency` can be 0 (off), 1 or 2. Each `priority` entry is a folder
within a library, optionally limited to a range of episodes, which run in episode
order.

### Where data lives

`~/Library/Application Support/simple-media-transcoder/`

* `config.json` — port, default quality, schedule
* `smt.db` — SQLite history (runs, files with stage and encoder, libraries, and
  the originals waiting for deletion)
* `run.log` — service and run output

Set `SMT_DATA_DIR` to run a second instance with its own config and database, for
example for testing.

### Run in the foreground (without installing)

```bash
bun run server/server.ts
```

### Uninstall

```bash
bash install/uninstall.sh
```

This stops and removes the service but keeps your database. The uninstaller prints
the exact command to fully purge the data directory if you want to.

## Cron example

Run the script every night at 03:00:

```cron
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
0 3 * * * /absolute/path/to/transcode.sh "/Volumes/YourNAS/Media" >> /tmp/simple-media-transcoder.log 2>&1
```

## Warning

This script replaces original files after a successful conversion. Test it against a copied folder before running it on your full library.
