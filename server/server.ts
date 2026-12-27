// simple-media-transcoder — background service (Bun, zero external deps).
//
// Runs an HTTP server (web UI + JSON API), owns a small SQLite database, holds
// the schedule, and starts/stops library runs by spawning transcode.sh. The
// shell script is the proven transcoder; this daemon only orchestrates it and
// turns its @@SMT event stream into live status + persisted history.
//
// Built entirely on Bun built-ins: Bun.serve, Bun.spawn, bun:sqlite. No npm.

import { Database } from "bun:sqlite";
import { existsSync, mkdirSync, statSync, appendFileSync, rmSync, readFileSync, writeFileSync, unlinkSync, readdirSync, realpathSync, renameSync, rmdirSync, lstatSync } from "node:fs";
import { dirname, join, basename, isAbsolute } from "node:path";

// ----------------------------------------------------------------------------
// Paths & data directory
// ----------------------------------------------------------------------------

const SERVER_DIR = import.meta.dir;
const REPO_DIR = dirname(SERVER_DIR);
const SCRIPT = join(REPO_DIR, "transcode.sh");
const PUBLIC_DIR = join(SERVER_DIR, "public");

const HOME = process.env.HOME || process.env.USERPROFILE || ".";
// SMT_DATA_DIR points a test instance at its own config, database and log.
const DATA_DIR =
  process.env.SMT_DATA_DIR || join(HOME, "Library", "Application Support", "simple-media-transcoder");
const CONFIG_PATH = join(DATA_DIR, "config.json");
const DB_PATH = join(DATA_DIR, "smt.db");
const LOG_PATH = join(DATA_DIR, "run.log");

mkdirSync(DATA_DIR, { recursive: true });

// Where to look for ffmpeg/ffprobe when launched from launchd (which has a bare PATH).
const FFMPEG_PATH_PREFIX = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";

// ----------------------------------------------------------------------------
// Logging
// ----------------------------------------------------------------------------

function log(line: string) {
  const stamped = `[${new Date().toISOString()}] ${line}`;
  try {
    appendFileSync(LOG_PATH, stamped + "\n");
  } catch {}
  console.log(stamped);
}

function logRaw(line: string) {
  // Raw passthrough of transcode.sh's human output (no extra timestamp noise).
  try {
    appendFileSync(LOG_PATH, line + "\n");
  } catch {}
}

// ----------------------------------------------------------------------------
// Config
// ----------------------------------------------------------------------------

// Stage 2: the slow x265 attempt for files VideoToolbox cannot shrink.
type Stage2Config = {
  // x265 encodes at once, 0 (off) to MAX_STAGE2_CONCURRENCY.
  concurrency: number;
  // Stage 1 is not good enough if it saves less than this ...
  minSavedPct: number;
  // ... or if the total bitrate of its output is above this.
  maxKbps: number;
  // Sources at or below this total bitrate never go to stage 2. Applies to
  // 1920x1080 and is scaled down for smaller pictures (see minSourceKbps).
  minSourceKbps1080: number;
  // x265 is a real gain if it saves at least this much of the source.
  gainPct: number;
  // A scheduled run starts no new x265 encode after this many hours. The rest
  // of the backlog continues in the next run.
  hours: number;
  // Libraries whose path matches (case-insensitive) are TV: DTS-HD MA audio
  // becomes E-AC-3 there. Everywhere else audio is copied.
  tvPathPattern: string;
};

// Episodes below the library folder `path`, optionally limited to an inclusive
// range such as from "S02E13" or to "S02E12", in episode order.
type PriorityRule = { path: string; from?: string; to?: string };

type Schedule = { enabled: boolean; time: string; days: number[] };
type Config = {
  port: number;
  host: string;
  defaultQuality: number;
  concurrency: number;
  scanConcurrency: number;
  schedule: Schedule;
  stage2: Stage2Config;
  // Files that go first, rule by rule (see PriorityRule).
  priority: PriorityRule[];
  // Where replaced originals are kept, and for how long, so that a file being
  // streamed is not pulled away. Must be on the same volume as the libraries.
  originalsDir: string;
  originalsKeepDays: number;
  // Internal bookkeeping for the failure-skip (see ENCODE_RECIPE). Not part of
  // the user-facing config surface.
  encodeRecipe?: string;
  encodeRecipeAt?: string;
};

// How many files may be transcoded at the same time. Hard upper bound keeps a
// fat-fingered config from spawning an unreasonable number of ffmpeg processes.
// Note: the VideoToolbox hardware encoder and disk I/O saturate well before 32,
// so very high values tend to slow a run down rather than speed it up.
const MAX_CONCURRENCY = 32;

// How many files may be probed at once during scanning. Probing (ffprobe) is far
// lighter than encoding, so a high ceiling here is harmless.
const MAX_SCAN_CONCURRENCY = 32;

// Identifier for the current ffmpeg encode recipe in transcode.sh. Bump this
// whenever that command changes in a way that could make a previously-failing
// file succeed (e.g. dropping cover-art streams). On startup a changed value
// re-arms the failure-skip: only failures recorded *after* the change count, so
// every file gets a fresh attempt under the new recipe before it can be skipped.
const ENCODE_RECIPE = "2026-07-drop-junk-streams-short-sidecar";

// A file that fails to encode this many times at the same quality, under the
// current recipe, with its bytes unchanged, is added to the skip set so we stop
// burning an encode slot on it every run. A recipe bump or a size change on disk
// re-arms it for another attempt. Keep this >1 so a one-off (e.g. a stale temp
// file or a transient hardware hiccup) never sidelines an otherwise-fine file.
const SKIP_AFTER_FAILURES = 2;

// x265 uses many cores per encode, so more than two at once gain nothing.
const MAX_STAGE2_CONCURRENCY = 2;

// Only stage 1 replacements made at this quality or higher may be encoded again
// by stage 2. Older ones (q65-70) already lost detail.
const STAGE2_MIN_QUALITY = 80;

function clampConcurrency(n: any): number {
  const v = Math.round(Number(n));
  if (!isFinite(v)) return 3;
  return Math.min(MAX_CONCURRENCY, Math.max(1, v));
}

function clampScanConcurrency(n: any): number {
  const v = Math.round(Number(n));
  if (!isFinite(v)) return 6;
  return Math.min(MAX_SCAN_CONCURRENCY, Math.max(1, v));
}

function defaultConfig(): Config {
  return {
    port: 8787,
    host: "0.0.0.0",
    defaultQuality: 70,
    concurrency: 3,
    scanConcurrency: 6,
    schedule: { enabled: false, time: "03:00", days: [0, 1, 2, 3, 4, 5, 6] },
    stage2: {
      concurrency: 2,
      minSavedPct: 30,
      maxKbps: 8000,
      minSourceKbps1080: 6000,
      gainPct: 15,
      hours: 6,
      tvPathPattern: "(^|/)(tv|tv[-_ ]?shows?|shows|series)(/|$)",
    },
    priority: [
      { path: "Friends", from: "S02E13" },
      { path: "Friends", to: "S02E12" },
    ],
    originalsDir: "/Volumes/Bulk/.smt-originals",
    originalsKeepDays: 3,
  };
}

function loadConfig(): Config {
  if (!existsSync(CONFIG_PATH)) {
    const cfg = defaultConfig();
    Bun.write(CONFIG_PATH, JSON.stringify(cfg, null, 2));
    log(`Created ${CONFIG_PATH}`);
    return cfg;
  }
  try {
    const parsed = JSON.parse(readFileSync(CONFIG_PATH, "utf8"));
    const merged = { ...defaultConfig(), ...parsed, schedule: { ...defaultConfig().schedule, ...(parsed.schedule || {}) } };
    merged.stage2 = { ...defaultConfig().stage2, ...(parsed.stage2 || {}) };
    const s2 = Math.round(Number(merged.stage2.concurrency));
    merged.stage2.concurrency = isFinite(s2) ? Math.min(MAX_STAGE2_CONCURRENCY, Math.max(0, s2)) : 0;
    if (!Array.isArray(merged.priority)) merged.priority = [];
    merged.concurrency = clampConcurrency(merged.concurrency);
    merged.scanConcurrency = clampScanConcurrency(merged.scanConcurrency);
    // Drop any password left over from an older auth-enabled config.
    if ("password" in merged) {
      delete (merged as any).password;
      Bun.write(CONFIG_PATH, JSON.stringify(merged, null, 2));
    }
    return merged;
  } catch (e) {
    log(`WARNING: could not parse config.json (${e}); using defaults`);
    return defaultConfig();
  }
}

let config = loadConfig();

function saveConfig() {
  Bun.write(CONFIG_PATH, JSON.stringify(config, null, 2));
}

// Re-arm the failure-skip whenever the encode recipe changes. We stamp the
// moment the new recipe first runs so buildSkipFile only counts failures newer
// than that timestamp — every file gets a clean shot under the new command
// before its old failures can get it skipped again.
if (config.encodeRecipe !== ENCODE_RECIPE) {
  config.encodeRecipe = ENCODE_RECIPE;
  config.encodeRecipeAt = new Date().toISOString();
  saveConfig();
  log(`encode recipe now "${ENCODE_RECIPE}"; failure-skip re-armed at ${config.encodeRecipeAt}`);
}

// ----------------------------------------------------------------------------
// Database
// ----------------------------------------------------------------------------

const db = new Database(DB_PATH, { create: true });
db.exec("PRAGMA journal_mode = WAL;");
db.exec("PRAGMA foreign_keys = ON;");

db.exec(`
CREATE TABLE IF NOT EXISTS runs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  started_at TEXT NOT NULL,
  finished_at TEXT,
  status TEXT NOT NULL,
  trigger TEXT NOT NULL,
  quality INTEGER,
  libraries TEXT,
  total_files INTEGER DEFAULT 0,
  queued INTEGER DEFAULT 0,
  encoded INTEGER DEFAULT 0,
  skipped_hevc INTEGER DEFAULT 0,
  skipped_larger INTEGER DEFAULT 0,
  skipped_other INTEGER DEFAULT 0,
  failed INTEGER DEFAULT 0,
  bytes_before_total INTEGER DEFAULT 0,
  bytes_after_total INTEGER DEFAULT 0,
  bytes_saved_total INTEGER DEFAULT 0
);

CREATE TABLE IF NOT EXISTS files (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  run_id INTEGER NOT NULL,
  path TEXT NOT NULL,
  library TEXT,
  relative_path TEXT,
  source_codec TEXT,
  target_codec TEXT DEFAULT 'hevc',
  resolution TEXT,
  duration_seconds INTEGER,
  quality INTEGER,
  size_before INTEGER,
  size_after INTEGER,
  saved_bytes INTEGER,
  saved_pct REAL,
  replaced INTEGER DEFAULT 0,
  status TEXT,
  decode_mode TEXT,
  encode_seconds INTEGER,
  error TEXT,
  started_at TEXT,
  finished_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_files_run ON files(run_id);
CREATE INDEX IF NOT EXISTS idx_files_path ON files(path);

CREATE TABLE IF NOT EXISTS libraries (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  path TEXT UNIQUE NOT NULL,
  label TEXT,
  quality INTEGER NOT NULL DEFAULT 70,
  enabled INTEGER NOT NULL DEFAULT 1,
  created_at TEXT,
  updated_at TEXT
);

-- When each file in the originals folder was first seen there. The files keep
-- their old modification time, so that says nothing about how long they waited.
CREATE TABLE IF NOT EXISTS originals (
  path TEXT PRIMARY KEY,
  size INTEGER NOT NULL,
  mtime INTEGER NOT NULL,
  first_seen INTEGER NOT NULL
);
`);

// Columns added after the first release. Rows from before are all stage 1
// VideoToolbox encodes.
{
  const have = new Set((db.query("PRAGMA table_info(files)").all() as { name: string }[]).map((c) => c.name));
  if (!have.has("stage")) db.exec("ALTER TABLE files ADD COLUMN stage INTEGER NOT NULL DEFAULT 1");
  if (!have.has("encoder")) db.exec("ALTER TABLE files ADD COLUMN encoder TEXT NOT NULL DEFAULT 'videotoolbox'");
}

// ----------------------------------------------------------------------------
// Library records
// ----------------------------------------------------------------------------

type Library = { id: number; path: string; label: string; quality: number; enabled: number };

function listLibraries(): Library[] {
  return db.query("SELECT id, path, label, quality, enabled FROM libraries ORDER BY id").all() as Library[];
}

function replaceLibraries(items: { path: string; label?: string; quality?: number; enabled?: boolean | number }[]) {
  const insert = db.query(
    "INSERT INTO libraries (path, label, quality, enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)"
  );
  const now = new Date().toISOString();
  const tx = db.transaction((rows: typeof items) => {
    db.exec("DELETE FROM libraries");
    for (const r of rows) {
      const path = String(r.path).trim();
      const label = (r.label && String(r.label).trim()) || basename(path) || path;
      const quality = clampQuality(r.quality ?? config.defaultQuality);
      const enabled = r.enabled === false || r.enabled === 0 ? 0 : 1;
      insert.run(path, label, quality, enabled, now, now);
    }
  });
  tx(items);
  return listLibraries();
}

function clampQuality(q: any): number {
  const n = Math.round(Number(q));
  if (!isFinite(n)) return config.defaultQuality;
  return Math.min(100, Math.max(1, n));
}

// ----------------------------------------------------------------------------
// Run state (in-memory, single active run)
// ----------------------------------------------------------------------------

type CurrentFile = {
  slot: number;
  index: number;
  relPath: string;
  path: string;
  codec: string;
  res: string;
  durationSec: number;
  sizeBefore: number;
  quality: number;
  pct: number;
  outSec: number;
  fps: string;
  speed: string;
  etaSec: number | null;
  decode: string;
  stage: number;
  encoder: string;
  startedAt: string;
};

// One file selected during scanning that still needs transcoding. Carries the
// library it belongs to so the worker can be spawned with the right quality.
type QueueItem = {
  lib: Library;
  path: string;
  rel: string;
  codec: string;
  res: string;
  dur: number;
  stage: number;
  // Size of the discarded stage 1 output (stage 2 items only), 0 if unknown.
  s1Size: number;
};

type RunState = {
  runId: number;
  trigger: string;
  startedAt: string;
  startedAtEpoch: number;
  libraries: { path: string; label: string; quality: number }[];
  libraryTotal: number;
  libraryIndex: number;
  currentLibrary: { path: string; label: string; quality: number } | null;
  phase: "scanning" | "transcoding";
  // Resolved originals folder, "" if originals are to be overwritten.
  originalsRoot: string;
  concurrency: number;
  scanConcurrency: number;
  queueTotal: number;
  completed: number;
  // The x265 queue, kept apart from queueTotal/completed so a backlog of many
  // nights does not drown the progress of the regular queue.
  stage2: { total: number; completed: number; deadline: number };
  // Active transcodes keyed by worker slot (0 .. concurrency-1, and from
  // STAGE2_SLOT for x265).
  workers: Map<number, CurrentFile>;
  scan: { index: number; total: number; queued: number; relPath: string } | null;
  counters: {
    encoded: number;
    skippedHevc: number;
    skippedLarger: number;
    skippedOther: number;
    skippedWorklog: number;
    failed: number;
  };
  totals: { totalFiles: number; queued: number; bytesBefore: number; bytesAfter: number; bytesSaved: number };
};

let state: { status: "idle" | "running"; run: RunState | null } = { status: "idle", run: null };
// All live child processes (scan + workers) so a stop can terminate every one.
const liveProcs = new Set<any>();
let stopRequested = false;
// The schedule fired while a run was still going; start the run afterwards.
let scheduledRunDue = false;
// First worker slot of the x265 pool, above any stage 1 slot.
const STAGE2_SLOT = MAX_CONCURRENCY;
// Adds a file to the x265 queue of the active run (null outside phase 2).
let queueStage2: ((item: QueueItem) => void) | null = null;
// While a run is transcoding, this points at the active worker pool's "top up"
// function so a live concurrency increase can spawn additional workers. It is
// null at all other times (idle, or during the scan phase).
let topUpWorkers: (() => void) | null = null;

// ----------------------------------------------------------------------------
// Event parsing helpers
// ----------------------------------------------------------------------------

function b64decode(s: string | undefined): string {
  if (!s) return "";
  try {
    return Buffer.from(s, "base64").toString("utf8");
  } catch {
    return "";
  }
}

function parseEventFields(parts: string[]): Record<string, string> {
  const f: Record<string, string> = {};
  for (const p of parts) {
    const eq = p.indexOf("=");
    if (eq < 0) continue;
    f[p.slice(0, eq)] = p.slice(eq + 1);
  }
  return f;
}

function computeEta(durationSec: number, outSec: number, speedStr: string): number | null {
  const s = parseFloat(speedStr);
  if (!isFinite(s) || s <= 0) return null;
  const remaining = durationSec - outSec;
  if (remaining <= 0) return 0;
  return Math.round(remaining / s);
}

const insertFile = db.query(`
  INSERT INTO files
    (run_id, path, library, relative_path, source_codec, target_codec, resolution,
     duration_seconds, quality, size_before, size_after, saved_bytes, saved_pct,
     replaced, status, decode_mode, encode_seconds, error, started_at, finished_at,
     stage, encoder)
  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
`);

function handleFileDone(run: RunState, item: QueueItem, slot: number, f: Record<string, string>) {
  const lib = item.lib;
  const path = b64decode(f.path_b64);
  const rel = b64decode(f.rel_b64);
  const meta = run.workers.get(slot) ?? null;

  const sizeBefore = Number(f.size_before) || 0;
  const sizeAfter = Number(f.size_after) || 0;
  let status = f.status || "failed";
  const decode = f.decode || "-";
  const enc = Number(f.enc) || 0;
  const error = f.err_b64 ? b64decode(f.err_b64) : null;

  // A failure whose source file has since vanished is almost always the library
  // volume dropping out mid-run (network share / external disk), not a real
  // encode problem. Reclassify it as 'unavailable' so it neither counts as a
  // failure nor feeds the failure-skip set — otherwise a flaky mount would
  // eventually sideline perfectly good files. The encode never deletes a source
  // it failed on, so "failed + source now missing" is a safe environmental tell.
  if (status === "failed" && path && !existsSync(path)) {
    status = "unavailable";
    log(`run ${run.runId}: source vanished mid-encode (volume dropped?); not counting as a failure: ${rel}`);
  }

  const replaced = status === "replaced" ? 1 : 0;

  const saved = sizeBefore && sizeAfter ? sizeBefore - sizeAfter : 0;
  const savedPct = sizeBefore > 0 ? (saved * 100) / sizeBefore : 0;

  insertFile.run(
    run.runId,
    path,
    lib.path,
    rel,
    meta?.codec ?? null,
    "hevc",
    meta?.res ?? null,
    meta?.durationSec ?? null,
    meta?.quality ?? lib.quality,
    sizeBefore,
    sizeAfter || null,
    saved,
    Math.round(savedPct * 10) / 10,
    replaced,
    status,
    decode,
    enc,
    error,
    meta?.startedAt ?? new Date().toISOString(),
    new Date().toISOString(),
    item.stage,
    f.encoder || "videotoolbox"
  );

  switch (status) {
    case "replaced":
      run.counters.encoded++;
      run.totals.bytesBefore += sizeBefore;
      run.totals.bytesAfter += sizeAfter;
      run.totals.bytesSaved += saved;
      break;
    case "not_smaller":
      run.counters.skippedLarger++;
      break;
    case "skipped_other":
      run.counters.skippedOther++;
      break;
    case "stage2_pending":
      // Not an outcome yet. If this run does not get to it, the row puts the
      // file straight into the stage 2 queue of the next one.
      queueStage2?.({ ...item, stage: 2, s1Size: sizeAfter });
      break;
    case "unavailable":
      // Environmental (source disappeared mid-run) — recorded for visibility but
      // deliberately uncounted so it never reaches the failure-skip set.
      break;
    default:
      run.counters.failed++;
  }
  run.workers.delete(slot);
  if (item.stage === 2) run.stage2.completed++;
  else run.completed++;
}

// Split a raw line into the SMT event type + fields, or null for plain output.
function parseSmtLine(line: string): { type: string; f: Record<string, string> } | null {
  if (!line.startsWith("@@SMT\t")) return null;
  const parts = line.split("\t");
  // parts[0] = "@@SMT", parts[1] = type, rest = "key=value" fields.
  return { type: parts[1], f: parseEventFields(parts.slice(2)) };
}

// Handle one line from a scan-mode process. Scanned files that need transcoding
// arrive as queue_item events and are appended to `collected`.
function handleScanLine(lib: Library, collected: QueueItem[], line: string) {
  const run = state.run;
  if (!run) return;
  const ev = parseSmtLine(line);
  if (!ev) {
    if (line.length) logRaw(line);
    return;
  }
  try {
    switch (ev.type) {
      case "scan_start":
        // New library: reset the per-library scan progress. Probes may complete
        // out of order (parallel), so index/queued are derived from the
        // per-file events below rather than trusted from the shell.
        run.phase = "scanning";
        run.scan = { index: 0, total: 0, queued: 0, relPath: "" };
        break;
      case "scan_total":
        if (run.scan) run.scan.total = Number(ev.f.total) || 0;
        run.totals.totalFiles += Number(ev.f.total) || 0;
        break;
      case "queue_item":
        collected.push({
          lib,
          path: b64decode(ev.f.path_b64),
          rel: b64decode(ev.f.rel_b64),
          codec: ev.f.codec || "",
          res: ev.f.res || "",
          dur: Number(ev.f.dur) || 0,
          stage: ev.f.stage === "2" ? 2 : 1,
          s1Size: Number(ev.f.s1) || 0,
        });
        if (run.scan) {
          run.scan.index++;
          run.scan.queued++;
          run.scan.relPath = b64decode(ev.f.rel_b64);
        }
        break;
      case "scan_skip":
        if (run.scan) {
          run.scan.index++;
          run.scan.relPath = b64decode(ev.f.rel_b64);
        }
        switch (ev.f.reason) {
          case "hevc":
            run.counters.skippedHevc++;
            break;
          case "worklog":
            run.counters.skippedWorklog++;
            break;
          default:
            run.counters.skippedOther++;
        }
        break;
      case "scan_done":
        if (run.scan) run.scan.index = run.scan.total;
        break;
    }
  } catch (e) {
    log(`scan event error (${ev.type}): ${e}`);
  }
}

// Handle one line from a file-mode worker bound to a given slot.
function handleWorkerLine(slot: number, item: QueueItem, line: string) {
  const run = state.run;
  if (!run) return;
  const ev = parseSmtLine(line);
  if (!ev) {
    if (line.length) logRaw(line);
    return;
  }
  try {
    switch (ev.type) {
      case "file_start":
        run.phase = "transcoding";
        run.workers.set(slot, {
          slot,
          index: Number(ev.f.index) || 0,
          relPath: b64decode(ev.f.rel_b64),
          path: b64decode(ev.f.path_b64),
          codec: ev.f.codec || "",
          res: ev.f.res || "",
          durationSec: Number(ev.f.dur) || 0,
          sizeBefore: Number(ev.f.size_before) || 0,
          quality: item.lib.quality,
          pct: 0,
          outSec: 0,
          fps: "",
          speed: "",
          etaSec: null,
          decode: "-",
          stage: item.stage,
          encoder: ev.f.encoder || "videotoolbox",
          startedAt: new Date().toISOString(),
        });
        break;
      case "file_prog": {
        const w = run.workers.get(slot);
        if (w) {
          w.pct = Number(ev.f.pct) || 0;
          w.outSec = Number(ev.f.out) || 0;
          w.fps = ev.f.fps || "";
          w.speed = ev.f.speed || "";
          w.etaSec = computeEta(Number(ev.f.dur) || 0, Number(ev.f.out) || 0, ev.f.speed || "");
        }
        break;
      }
      case "file_encoder": {
        const w = run.workers.get(slot);
        if (w) w.encoder = ev.f.encoder || w.encoder;
        break;
      }
      case "file_done":
        handleFileDone(run, item, slot, ev.f);
        break;
    }
  } catch (e) {
    log(`worker event error (${ev.type}): ${e}`);
  }
}

// ----------------------------------------------------------------------------
// Stream pump
// ----------------------------------------------------------------------------

async function pumpLines(stream: ReadableStream<Uint8Array>, onLine: (line: string) => void) {
  const reader = stream.getReader();
  const dec = new TextDecoder();
  let buf = "";
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    let idx: number;
    while ((idx = buf.indexOf("\n")) >= 0) {
      onLine(buf.slice(0, idx));
      buf = buf.slice(idx + 1);
    }
  }
  if (buf.length) onLine(buf);
}

// ----------------------------------------------------------------------------
// Run manager
// ----------------------------------------------------------------------------

const updateRunRow = db.query(`
  UPDATE runs SET finished_at = ?, status = ?, total_files = ?, queued = ?,
    encoded = ?, skipped_hevc = ?, skipped_larger = ?, skipped_other = ?, failed = ?,
    bytes_before_total = ?, bytes_after_total = ?, bytes_saved_total = ?
  WHERE id = ?
`);

// ----------------------------------------------------------------------------
// Stage 2 decisions & priority
// ----------------------------------------------------------------------------

function kbps(size: number, seconds: number): number {
  return seconds > 0 ? (size * 8) / seconds / 1000 : 0;
}

// Total source bitrate up to which stage 2 is not worth it, for a picture size
// such as "1280x720". Bitrate needs grow slower than the pixel count, hence the
// exponent: 6000 at 1920x1080 means 3266 at 1280x720.
function minSourceKbps(res: string): number {
  const [w, h] = (res || "").split("x").map(Number);
  const scale = w > 0 && h > 0 ? Math.min(1, (w * h) / (1920 * 1080)) ** 0.75 : 1;
  return Math.round(config.stage2.minSourceKbps1080 * scale);
}

function isTvLibrary(lib: Library): boolean {
  try {
    return new RegExp(config.stage2.tvPathPattern, "i").test(lib.path);
  } catch (e) {
    log(`invalid stage2.tvPathPattern, copying all audio: ${e}`);
    return false;
  }
}

function episodeNumber(text: string | undefined): number | null {
  const m = /S(\d+)E(\d+)/i.exec(text ?? "");
  return m ? Number(m[1]) * 10_000 + Number(m[2]) : null;
}

// Position of a file in the priority list (lower goes first), null if it is not
// on it.
function priorityOf(item: { rel: string }): number | null {
  for (let i = 0; i < config.priority.length; i++) {
    const rule = config.priority[i];
    const folder = String(rule?.path ?? "").replace(/^\/+|\/+$/g, "");
    if (!folder || !item.rel.startsWith(folder + "/")) continue;
    const ep = episodeNumber(basename(item.rel));
    const from = episodeNumber(rule.from);
    const to = episodeNumber(rule.to);
    if (from !== null && (ep === null || ep < from)) continue;
    if (to !== null && (ep === null || ep > to)) continue;
    return i * 100_000_000 + (ep ?? 99_999_999);
  }
  return null;
}

// When a run stops starting x265 encodes. Scheduled runs get stage2.hours. Any
// run ends its backlog at the next scheduled start, so new files are picked up
// on time however long the backlog is.
function stage2Deadline(trigger: string): number {
  const next = nextScheduledISO();
  const limits = [next ? Date.parse(next) : Infinity];
  if (trigger === "scheduled") limits.push(Date.now() + (Number(config.stage2.hours) || 0) * 3_600_000);
  const deadline = Math.min(...limits);
  // Without a schedule a manual run works until it is done; keep it a real date.
  return isFinite(deadline) ? deadline : Date.now() + 365 * 86_400_000;
}

type Plan = { size: number; reason: "kept" | "failed" | "settled" | "stage2"; s1Size: number };

// Build the worklog file for a library: what earlier runs decided about each
// file, so the scan does not repeat it.
//   kept    — the HEVC output was not smaller at this exact quality.
//   settled — stage 2 already had its attempt, at whatever quality.
//   failed  — it has failed to encode >= SKIP_AFTER_FAILURES times under the
//             current recipe without its bytes changing, so retrying just fails
//             again and wastes an encode slot every run.
//   stage2  — not a skip: stage 1 is done and the file goes to the x265 queue.
//             That is a file left over from an earlier run, a kept file, or a
//             stage 1 replacement that saved too little and is still too large.
// Matching on size as well means a file swapped in under the same name is still
// re-evaluated, and the recipe timestamp (encodeRecipeAt) means a changed encode
// command gives every file a fresh attempt. Files are keyed by their
// library-relative path (not the absolute host path) so the skip set stays valid
// even when the library is mounted at a different location. Returns the temp file
// path, or null when there is nothing on record.
function buildSkipFile(lib: Library): string | null {
  // Later entries win, so the map holds the most recent decision per path.
  const map = new Map<string, Plan>();
  const s2 = config.stage2;
  const stage2On = s2.concurrency > 0;

  try {
    const rows = db
      .query(
        `SELECT relative_path AS rel, status, stage, quality, source_codec AS codec, resolution AS res,
                duration_seconds AS dur, size_before AS sizeBefore, size_after AS sizeAfter
         FROM files
         WHERE library = ? AND relative_path IS NOT NULL
           AND status IN ('not_smaller', 'replaced', 'stage2_pending')
         ORDER BY id`
      )
      .all(lib.path) as {
      rel: string; status: string; stage: number; quality: number; codec: string | null;
      res: string | null; dur: number | null; sizeBefore: number; sizeAfter: number;
    }[];
    for (const r of rows) {
      const dur = r.dur ?? 0;
      const worthIt = stage2On && kbps(r.sizeBefore, dur) > minSourceKbps(r.res ?? "");
      if (r.stage === 2) {
        map.set(r.rel, { size: r.status === "replaced" ? r.sizeAfter : r.sizeBefore, reason: "settled", s1Size: 0 });
      } else if (r.status === "stage2_pending") {
        if (worthIt) map.set(r.rel, { size: r.sizeBefore, reason: "stage2", s1Size: r.sizeAfter });
        else map.delete(r.rel);
      } else if (r.status === "not_smaller") {
        // Kept at another quality: stage 1 gets a new chance at this one.
        if (r.quality !== lib.quality) continue;
        map.set(r.rel, { size: r.sizeBefore, reason: worthIt ? "stage2" : "kept", s1Size: r.sizeAfter });
      } else {
        const retry =
          worthIt &&
          r.quality >= STAGE2_MIN_QUALITY &&
          !!r.codec && r.codec !== "hevc" &&
          r.sizeAfter > r.sizeBefore * (1 - s2.minSavedPct / 100) &&
          kbps(r.sizeAfter, dur) > s2.maxKbps;
        if (retry) map.set(r.rel, { size: r.sizeAfter, reason: "stage2", s1Size: 0 });
        else map.delete(r.rel);
      }
    }
  } catch (e) {
    log(`buildSkipFile history query failed for ${lib.path}: ${e}`);
  }

  // Files that keep failing under the current recipe. Grouping by (path, size)
  // counts only failures of the *same bytes*; the recipe timestamp filter ignores
  // failures from before the current encode command. Stages count separately.
  try {
    const rows = db
      .query(
        `SELECT relative_path, size_before, COUNT(*) AS fails, MAX(finished_at) AS lastAt
         FROM files
         WHERE library = ? AND quality = ? AND status = 'failed'
           AND relative_path IS NOT NULL AND size_before > 0
           AND finished_at >= ?
         GROUP BY relative_path, size_before, stage
         HAVING fails >= ?
         ORDER BY lastAt ASC`
      )
      .all(lib.path, lib.quality, config.encodeRecipeAt ?? "", SKIP_AFTER_FAILURES) as {
      relative_path: string;
      size_before: number;
    }[];
    for (const r of rows) {
      map.set(r.relative_path, { size: Number(r.size_before) || 0, reason: "failed", s1Size: 0 });
    }
  } catch (e) {
    log(`buildSkipFile fail-query failed for ${lib.path}: ${e}`);
  }

  if (map.size === 0) return null;

  let out = "";
  const counts = { kept: 0, failed: 0, settled: 0, stage2: 0 };
  for (const [p, v] of map) {
    out += `${v.size}\t${Buffer.from(p, "utf8").toString("base64")}\t${v.reason}\t${v.s1Size}\n`;
    counts[v.reason]++;
  }

  const file = join(DATA_DIR, `smt-skip-${lib.id}.tsv`);
  try {
    writeFileSync(file, out);
  } catch (e) {
    log(`buildSkipFile write failed for ${lib.path}: ${e}`);
    return null;
  }
  log(
    `run ${state.run?.runId}: skip set for ${lib.label} (q${lib.quality}) — ` +
      `${counts.kept} kept-before, ${counts.failed} kept-failing, ${counts.settled} settled by stage 2; ` +
      `${counts.stage2} waiting for stage 2`
  );
  return file;
}

function selectableLibraries(libraryIds?: number[]): Library[] {
  let libs = listLibraries().filter((l) => l.enabled);
  if (libraryIds && libraryIds.length) {
    const set = new Set(libraryIds.map(Number));
    libs = libs.filter((l) => set.has(l.id));
  }
  return libs;
}

function startRun(trigger: string, libraryIds?: number[]): { runId: number } {
  if (state.status === "running") {
    const err: any = new Error("already running");
    err.statusCode = 409;
    throw err;
  }

  const candidates = selectableLibraries(libraryIds);
  const available = candidates.filter((l) => {
    try {
      return statSync(l.path).isDirectory();
    } catch {
      return false;
    }
  });
  const missing = candidates.filter((l) => !available.includes(l));
  for (const m of missing) log(`skipping unavailable library: ${m.path}`);

  // Swapping needs the originals folder; without it every encode would fail at
  // the very end.
  const holdProblem = available.length ? originalsProblem(available) : null;
  if (holdProblem) {
    const err: any = new Error(holdProblem);
    err.statusCode = 400;
    throw err;
  }
  recoverSwaps();

  if (available.length === 0) {
    const err: any = new Error(
      candidates.length === 0 ? "no enabled libraries configured" : "no library paths are currently available"
    );
    err.statusCode = 400;
    throw err;
  }

  const startedAt = new Date().toISOString();
  const libsMeta = available.map((l) => ({ path: l.path, label: l.label, quality: l.quality }));
  const info = db
    .query("INSERT INTO runs (started_at, status, trigger, quality, libraries) VALUES (?, 'running', ?, ?, ?)")
    .run(startedAt, trigger, config.defaultQuality, JSON.stringify(libsMeta));
  const runId = Number(info.lastInsertRowid);

  stopRequested = false;
  state = {
    status: "running",
    run: {
      runId,
      trigger,
      startedAt,
      startedAtEpoch: Date.now(),
      libraries: libsMeta,
      libraryTotal: available.length,
      libraryIndex: 0,
      currentLibrary: null,
      phase: "scanning",
      originalsRoot: config.originalsDir ? originalsRoot()! : "",
      concurrency: clampConcurrency(config.concurrency),
      scanConcurrency: clampScanConcurrency(config.scanConcurrency),
      queueTotal: 0,
      completed: 0,
      stage2: { total: 0, completed: 0, deadline: stage2Deadline(trigger) },
      workers: new Map(),
      scan: null,
      counters: { encoded: 0, skippedHevc: 0, skippedLarger: 0, skippedOther: 0, skippedWorklog: 0, failed: 0 },
      totals: { totalFiles: 0, queued: 0, bytesBefore: 0, bytesAfter: 0, bytesSaved: 0 },
    },
  };

  log(`run ${runId} started (${trigger}) — ${available.length} librar${available.length === 1 ? "y" : "ies"}`);
  // Fire and forget; the HTTP response returns immediately.
  runAll(available).catch((e) => log(`run ${runId} crashed: ${e}`));
  return { runId };
}

// Scan one library (scan mode). Files needing transcoding are appended to
// `collected`; nothing is encoded here.
async function scanOneLibrary(lib: Library, collected: QueueItem[]) {
  const skipFile = buildSkipFile(lib);
  const proc = Bun.spawn([SCRIPT, lib.path], {
    cwd: REPO_DIR,
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
    env: {
      ...process.env,
      QUALITY: String(lib.quality),
      SMT_MACHINE: "1",
      SMT_MODE: "scan",
      SMT_SCAN_JOBS: String(clampScanConcurrency(config.scanConcurrency)),
      ...(skipFile ? { SMT_SKIP_FILE: skipFile } : {}),
      PATH: `${FFMPEG_PATH_PREFIX}:${process.env.PATH || ""}`,
    },
  });
  liveProcs.add(proc);
  try {
    const stderrPump = pumpLines(proc.stderr as ReadableStream<Uint8Array>, (l) => logRaw(l));
    await pumpLines(proc.stdout as ReadableStream<Uint8Array>, (l) => handleScanLine(lib, collected, l));
    await stderrPump;
    await proc.exited;
  } finally {
    liveProcs.delete(proc);
    if (skipFile) {
      try {
        unlinkSync(skipFile);
      } catch {}
    }
  }
}

// Fisher-Yates in-place shuffle. The work list is shuffled before transcoding
// so the files processed early on are a representative cross-section of the
// whole queue (mixed libraries, sizes and qualities) rather than scan order.
// That makes the live ETA/savings projection meaningful much sooner and keeps
// it from being skewed by whichever library happened to be scanned first.
function shuffleInPlace<T>(arr: T[]) {
  for (let i = arr.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    const tmp = arr[i];
    arr[i] = arr[j];
    arr[j] = tmp;
  }
}

// Transcode one queued file (file mode) on the given worker slot.
async function transcodeOneItem(slot: number, item: QueueItem, index: number, total: number) {
  const lib = item.lib;
  const s2 = config.stage2;
  const stageEnv: Record<string, string> =
    item.stage === 2
      ? {
          SMT_STAGE: "2",
          SMT_S1_SIZE: String(item.s1Size),
          SMT_STAGE2_GAIN_PCT: String(s2.gainPct),
          ...(isTvLibrary(lib) ? { SMT_AUDIO_DTSHD: "eac3" } : {}),
        }
      : {
          SMT_STAGE: "1",
          SMT_STAGE2: s2.concurrency > 0 ? "1" : "0",
          SMT_STAGE2_MIN_SAVED_PCT: String(s2.minSavedPct),
          SMT_STAGE2_MAX_KBPS: String(s2.maxKbps),
          SMT_STAGE2_MIN_SOURCE_KBPS: String(minSourceKbps(item.res)),
        };
  // x265 takes all the CPU it can get, so it only runs on what is left over.
  const proc = Bun.spawn(item.stage === 2 ? ["/usr/bin/nice", "-n", "10", SCRIPT] : [SCRIPT], {
    cwd: REPO_DIR,
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
    env: {
      ...process.env,
      QUALITY: String(lib.quality),
      SMT_MACHINE: "1",
      SMT_MODE: "file",
      SMT_FILE: item.path,
      SMT_LIBRARY: lib.path,
      SMT_CODEC: item.codec,
      SMT_RES: item.res,
      SMT_DURATION: String(item.dur),
      SMT_INDEX: String(index),
      SMT_TOTAL: String(total),
      SMT_ORIGINALS_DIR: state.run!.originalsRoot,
      ...stageEnv,
      PATH: `${FFMPEG_PATH_PREFIX}:${process.env.PATH || ""}`,
    },
  });
  liveProcs.add(proc);
  try {
    const stderrPump = pumpLines(proc.stderr as ReadableStream<Uint8Array>, (l) => logRaw(l));
    await pumpLines(proc.stdout as ReadableStream<Uint8Array>, (l) => handleWorkerLine(slot, item, l));
    await stderrPump;
    await proc.exited;
  } finally {
    liveProcs.delete(proc);
    // If the worker died before emitting file_done (e.g. killed on stop),
    // clear its slot so the UI does not show a stuck file.
    state.run?.workers.delete(slot);
  }
}

// Transcode the whole collected work list with a worker pool whose size tracks
// `run.concurrency`. That target may change mid-run (via the config API), so the
// pool is dynamic: lowering it lets the extra workers finish their current file
// and then stop taking new ones; raising it spawns more (see applyConcurrency).
async function transcodeCollected(collected: QueueItem[]) {
  const run = state.run!;
  const total = collected.length;
  run.phase = "transcoding";
  run.queueTotal = total;
  run.completed = 0;
  run.totals.queued += total;
  run.workers = new Map();
  if (total === 0) return;

  // Live concurrency target. Workers compare their slot against this each time
  // they look for the next file, so it can be changed while the run is going.
  run.concurrency = clampConcurrency(config.concurrency);

  let next = 0;
  const active = new Set<number>();

  await new Promise<void>((resolve) => {
    const maybeDone = () => {
      // The run is finished once no worker is busy and there is either no work
      // left or a stop was requested.
      if (active.size === 0 && (stopRequested || next >= collected.length)) {
        topUpWorkers = null;
        resolve();
      }
    };

    const worker = async (slot: number) => {
      // Keep pulling files until the queue drains, a stop is requested, or this
      // slot falls outside the (possibly lowered) concurrency target. A worker
      // never abandons a file it has already started — it only stops taking new
      // ones, so a lowered limit takes effect as in-flight encodes complete.
      while (!stopRequested && slot < run.concurrency) {
        const i = next++;
        if (i >= collected.length) break;
        try {
          await transcodeOneItem(slot, collected[i], i + 1, total);
        } catch (e) {
          log(`run ${run.runId}: worker ${slot} error: ${e}`);
        }
      }
    };

    // Launch a worker for every slot below the target that is not already busy.
    // Runs once at startup and again whenever the target is raised. Slot 0 is
    // always within the target (min concurrency is 1), so the queue can never
    // stall with work still pending.
    const ensureWorkers = () => {
      if (stopRequested) return;
      for (let slot = 0; slot < run.concurrency; slot++) {
        if (!active.has(slot) && next < collected.length) {
          active.add(slot);
          worker(slot).finally(() => {
            active.delete(slot);
            maybeDone();
          });
        }
      }
      maybeDone();
    };

    topUpWorkers = ensureWorkers;
    ensureWorkers();
  });
}

// Work through the x265 queue, stage2.concurrency files at a time, alongside the stage 1
// pool. `stage1` settles when no more files can come from there. Priority files
// go first, then files from this run's stage 1 (new arrivals), then the backlog
// in random order. Nothing new starts after the deadline; whatever is left is
// still on record in the database and continues in the next run.
async function transcodeStage2(backlog: QueueItem[], stage1: Promise<void>) {
  const run = state.run!;
  const queue = backlog.slice();
  const fresh = new Set<QueueItem>();
  let stage1Active = true;
  let wake: (() => void)[] = [];
  const wakeAll = () => {
    for (const w of wake) w();
    wake = [];
  };

  run.stage2.total = queue.length;
  queueStage2 = (item) => {
    queue.push(item);
    fresh.add(item);
    run.stage2.total++;
    wakeAll();
  };
  const stage1Over = () => {
    stage1Active = false;
    wakeAll();
  };
  stage1.then(stage1Over, stage1Over);

  const expired = () => Date.now() >= run.stage2.deadline;
  const take = (): QueueItem | null => {
    if (!queue.length) return null;
    let best = 0;
    const rank = (q: QueueItem) => {
      const p = priorityOf(q);
      return p !== null ? p : fresh.has(q) ? Number.MAX_SAFE_INTEGER - 1 : Number.MAX_SAFE_INTEGER;
    };
    for (let i = 1; i < queue.length; i++) if (rank(queue[i]) < rank(queue[best])) best = i;
    return queue.splice(best, 1)[0];
  };

  let started = 0;
  const worker = async (slot: number) => {
    while (!stopRequested && !expired()) {
      const item = take();
      if (!item) {
        if (!stage1Active) return;
        await new Promise<void>((r) => wake.push(r));
        continue;
      }
      // Files from this run's stage 1 are already counted there.
      if (!fresh.has(item)) run.totals.queued++;
      try {
        await transcodeOneItem(slot, item, ++started, run.stage2.total);
      } catch (e) {
        log(`run ${run.runId}: x265 worker error: ${e}`);
      }
    }
  };
  await Promise.all(Array.from({ length: config.stage2.concurrency }, (_, i) => worker(STAGE2_SLOT + i)));
  await stage1.catch(() => {});
  queueStage2 = null;
  if (queue.length && !stopRequested) {
    log(`run ${run.runId}: stage 2 window is over; ${queue.length} file(s) continue in the next run`);
  }
}

// Apply a concurrency change to the run that is currently transcoding. Raising
// the target tops up the worker pool immediately; lowering it just updates the
// target so surplus workers retire after their current file. A no-op when idle
// or still scanning (the new value is picked up when transcoding starts).
function applyConcurrencyToActiveRun() {
  const run = state.run;
  if (state.status !== "running" || !run) return;
  run.concurrency = clampConcurrency(config.concurrency);
  if (topUpWorkers) topUpWorkers();
}

async function runAll(libs: Library[]) {
  const run = state.run!;
  let finalStatus = "completed";
  const collected: QueueItem[] = [];
  try {
    // Phase 1 — scan every library, building one global work list.
    run.phase = "scanning";
    log(`run ${run.runId}: scanning with ${clampScanConcurrency(config.scanConcurrency)} probe(s) at a time`);
    for (let i = 0; i < libs.length; i++) {
      if (stopRequested) break;
      const lib = libs[i];
      run.libraryIndex = i + 1;
      run.currentLibrary = { path: lib.path, label: lib.label, quality: lib.quality };
      run.scan = null;
      log(`run ${run.runId}: scanning library ${i + 1}/${libs.length} — ${lib.path} (q=${lib.quality})`);
      try {
        await scanOneLibrary(lib, collected);
      } catch (e) {
        log(`run ${run.runId}: scan error for ${lib.path}: ${e}`);
        finalStatus = "failed";
      }
    }

    // Phase 2 — transcode the work list, several files at a time. Shuffle first
    // so the queue is processed in a random order, which keeps the live
    // ETA/savings projection representative from the earliest files onward.
    if (!stopRequested) {
      shuffleInPlace(collected);
      const stage1 = collected.filter((i) => i.stage === 1);
      const backlog = collected.filter((i) => i.stage === 2);
      // The priority list goes before the shuffled rest (sort is stable).
      stage1.sort((a, b) => (priorityOf(a) ?? Infinity) - (priorityOf(b) ?? Infinity) || 0);
      const n = Math.max(1, Math.min(clampConcurrency(config.concurrency), stage1.length || 1));
      log(`run ${run.runId}: ${stage1.length} file(s) queued (shuffled); transcoding ${n} at a time`);
      if (backlog.length) {
        log(
          `run ${run.runId}: ${backlog.length} file(s) waiting for stage 2 (x265), ` +
            `starting new ones until ${new Date(run.stage2.deadline).toLocaleString("sv-SE")}`
        );
      }
      const stage1Done = transcodeCollected(stage1);
      await transcodeStage2(backlog, stage1Done);
      await stage1Done;
    }

    if (stopRequested) finalStatus = "stopped";
  } catch (e) {
    log(`run ${run.runId} error: ${e}`);
    finalStatus = "failed";
  } finally {
    updateRunRow.run(
      new Date().toISOString(),
      finalStatus,
      run.totals.totalFiles,
      run.totals.queued,
      run.counters.encoded,
      run.counters.skippedHevc,
      run.counters.skippedLarger,
      run.counters.skippedOther,
      run.counters.failed,
      run.totals.bytesBefore,
      run.totals.bytesAfter,
      run.totals.bytesSaved,
      run.runId
    );
    log(
      `run ${run.runId} ${finalStatus}: ${run.counters.encoded} encoded, ` +
        `${run.counters.skippedLarger} kept, ${run.counters.skippedWorklog} pre-skipped (kept/failed before), ` +
        `${run.counters.failed} failed, ${(run.totals.bytesSaved / 1024 / 1024 / 1024).toFixed(2)} GB saved`
    );
    state = { status: "idle", run: null };
    liveProcs.clear();
    stopRequested = false;
    sweepOriginals();
  }
}

function stopRun(): boolean {
  if (state.status !== "running") return false;
  stopRequested = true;
  scheduledRunDue = false;
  const run = state.run;
  log(`run ${run?.runId}: stop requested`);
  // SIGTERM every live child (scan + workers). transcode.sh's trap kills its
  // ffmpeg, cleans its temp sidecar, and exits.
  for (const proc of liveProcs) {
    try {
      proc.kill(15);
    } catch {}
  }
  // Belt-and-suspenders cleanup of every in-flight sidecar. transcode.sh writes
  // them next to the source as .smt-<pid>.partial / .smt-<pid>.error.log.
  if (run) {
    for (const w of run.workers.values()) {
      const dir = dirname(w.path);
      try {
        for (const name of readdirSync(dir)) {
          const m = /^\.smt-(\d+)\.partial$/.exec(name);
          if (!m) continue;
          rmSync(join(dir, name), { force: true });
          rmSync(join(dir, `.smt-${m[1]}.error.log`), { force: true });
        }
      } catch {}
    }
  }
  return true;
}

// ----------------------------------------------------------------------------
// Scheduler
// ----------------------------------------------------------------------------

let lastFiredKey = "";

function pad2(n: number): string {
  return String(n).padStart(2, "0");
}

function nextScheduledISO(): string | null {
  const s = config.schedule;
  if (!s.enabled || !Array.isArray(s.days) || s.days.length === 0) return null;
  const [hh, mm] = s.time.split(":").map((x) => Number(x));
  if (!isFinite(hh) || !isFinite(mm)) return null;
  const now = new Date();
  for (let add = 0; add < 8; add++) {
    const d = new Date(now);
    d.setDate(now.getDate() + add);
    d.setHours(hh, mm, 0, 0);
    if (s.days.includes(d.getDay()) && d.getTime() > now.getTime()) {
      return d.toISOString();
    }
  }
  return null;
}

function schedulerTick() {
  const s = config.schedule;
  if (scheduledRunDue && state.status === "idle") {
    scheduledRunDue = false;
    log("scheduler: starting the scheduled run that was waiting for the previous one");
    try {
      startRun("scheduled");
    } catch (e) {
      log(`scheduler: could not start run: ${e}`);
    }
    return;
  }
  if (!s.enabled) return;
  const now = new Date();
  const hhmm = `${pad2(now.getHours())}:${pad2(now.getMinutes())}`;
  if (s.time !== hhmm) return;
  if (!Array.isArray(s.days) || !s.days.includes(now.getDay())) return;
  const key = `${now.getFullYear()}-${now.getMonth()}-${now.getDate()} ${hhmm}`;
  if (key === lastFiredKey) return;
  lastFiredKey = key;
  if (state.status === "running") {
    scheduledRunDue = true;
    log("scheduler: a run is still active; the scheduled run starts when it ends");
    return;
  }
  log(`scheduler: firing scheduled run at ${hhmm}`);
  try {
    startRun("scheduled");
  } catch (e) {
    log(`scheduler: could not start run: ${e}`);
  }
}

setInterval(schedulerTick, 60_000);

// ----------------------------------------------------------------------------
// Originals folder
// ----------------------------------------------------------------------------

// Real path of the originals folder, or null if it is unusable: not configured,
// not there (volume not mounted), a volume root, or overlapping a library.
function originalsRoot(): string | null {
  const dir = String(config.originalsDir ?? "");
  if (!isAbsolute(dir)) return null;
  let root: string;
  try {
    root = realpathSync(dir);
    if (!lstatSync(root).isDirectory()) return null;
  } catch {
    return null;
  }
  const within = (child: string, parent: string) => (child + "/").startsWith(parent.replace(/\/+$/, "") + "/");
  if (root === "/" || dirname(root) === "/" || dirname(root) === "/Volumes" || within(HOME, root)) return null;
  for (const lib of listLibraries()) {
    let lp = lib.path;
    try {
      lp = realpathSync(lib.path);
    } catch {}
    if (within(lp, root) || within(root, lp)) return null;
  }
  return root;
}

// Why a run could not swap files, or null if it can. Creates the folder.
function originalsProblem(libs: Library[]): string | null {
  const dir = String(config.originalsDir ?? "");
  if (!dir) return null; // Switched off: originals are overwritten.
  try {
    // Never create the mount point of a volume that is not there.
    if (existsSync(dirname(dir))) mkdirSync(dir, { recursive: true });
  } catch {}
  const root = originalsRoot();
  if (!root) return `originals folder is missing or not usable: ${dir}`;
  const dev = statSync(root).dev;
  const other = libs.find((l) => statSync(l.path).dev !== dev);
  return other ? `originals folder ${dir} is not on the same volume as ${other.path}` : null;
}

type SwapEntry = { journal: string; file: string; held: string };

// Swaps that transcode.sh journaled (see swap_in): in progress, or interrupted.
function openSwaps(root: string): SwapEntry[] {
  const dir = join(root, ".smt-swap");
  if (!existsSync(dir)) return [];
  const out: SwapEntry[] = [];
  for (const name of readdirSync(dir)) {
    if (name.startsWith(".")) continue;
    const journal = join(dir, name);
    const [file, held] = readFileSync(journal, "utf8").trim().split("\t").map(b64decode);
    out.push({ journal, file: file || "", held: held || "" });
  }
  return out;
}

// Undo swaps that were cut off after the original had been moved away and
// before the new file took its place. Only while no run is active.
function recoverSwaps() {
  if (state.status === "running") return;
  const root = originalsRoot();
  if (!root) return;
  try {
    for (const { journal, file, held } of openSwaps(root)) {
      if (file && !existsSync(file) && held.startsWith(root + "/") && existsSync(held) && existsSync(dirname(file))) {
        renameSync(held, file);
        log(`interrupted swap: moved the original back to ${file}`);
      }
      if (!file || existsSync(file)) unlinkSync(journal);
    }
  } catch (e) {
    log(`could not check for interrupted swaps: ${e}`);
  }
}

// Delete originals that have been in the folder for originalsKeepDays. Files are
// first recorded when a sweep sees them, so files put there by hand follow the
// same rule. Touches nothing outside the folder and does not follow links.
function sweepOriginals() {
  const root = originalsRoot();
  if (!root) return;
  recoverSwaps();

  const days = Number(config.originalsKeepDays);
  if (!isFinite(days) || days <= 0) return;
  const now = Date.now();
  let deleted = 0;
  let bytes = 0;

  try {
    // An original whose swap is not finished may be the only copy.
    const busy = new Set(openSwaps(root).map((s) => s.held));
    const seen = new Set<string>();
    const get = db.query("SELECT size, mtime, first_seen AS firstSeen FROM originals WHERE path = ?");
    const put = db.query("INSERT OR REPLACE INTO originals (path, size, mtime, first_seen) VALUES (?, ?, ?, ?)");

    const walk = (dir: string) => {
      let removed = false;
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        const path = join(dir, entry.name);
        if (dir === root && entry.name === ".smt-swap") continue;
        if (entry.isDirectory()) {
          walk(path);
          continue;
        }
        if (!entry.isFile() || busy.has(path)) continue;
        let st;
        try {
          st = lstatSync(path);
        } catch {
          continue; // e.g. a "._" companion that went away with its file
        }
        const mtime = Math.round(st.mtimeMs);
        const row = get.get(path) as { size: number; mtime: number; firstSeen: number } | null;
        if (!row || row.size !== st.size || row.mtime !== mtime) {
          put.run(path, st.size, mtime, now);
          seen.add(path);
        } else if (now - row.firstSeen < days * 86_400_000) {
          seen.add(path);
        } else {
          unlinkSync(path);
          removed = true;
          deleted++;
          bytes += st.size;
        }
      }
      // Fails, as it should, if anything is left in it.
      if (removed && dir !== root) {
        try {
          rmdirSync(dir);
        } catch {}
      }
    };
    walk(root);

    for (const { path } of db.query("SELECT path FROM originals").all() as { path: string }[]) {
      if (!seen.has(path)) db.query("DELETE FROM originals WHERE path = ?").run(path);
    }
  } catch (e) {
    log(`originals cleanup stopped: ${e}`);
  }
  if (deleted) {
    log(`originals cleanup: deleted ${deleted} file(s) older than ${days} days, ${(bytes / 1024 ** 3).toFixed(2)} GB`);
  }
}


// ----------------------------------------------------------------------------
// HTTP helpers
// ----------------------------------------------------------------------------

function json(data: any, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });
}

async function readJson(req: Request): Promise<any> {
  try {
    return await req.json();
  } catch {
    return {};
  }
}

async function serveFile(path: string, status = 200): Promise<Response> {
  const file = Bun.file(path);
  if (!(await file.exists())) return new Response("Not found", { status: 404 });
  return new Response(file, { status });
}

// ----------------------------------------------------------------------------
// Status snapshot
// ----------------------------------------------------------------------------

function statusSnapshot() {
  const run = state.run;
  return {
    status: state.status,
    run: run
      ? {
          runId: run.runId,
          trigger: run.trigger,
          startedAt: run.startedAt,
          quality: config.defaultQuality,
          libraries: run.libraries.map((l) => l.path),
          libraryTotal: run.libraryTotal,
          libraryIndex: run.libraryIndex,
          currentLibrary: run.currentLibrary,
          phase: run.phase,
          concurrency: run.concurrency,
          scanConcurrency: run.scanConcurrency,
          queueTotal: run.queueTotal,
          completed: run.completed,
          stage2: run.stage2,
          active: Array.from(run.workers.values()).sort((a, b) => a.slot - b.slot),
          scan: run.scan,
          counters: run.counters,
          elapsedSec: Math.floor((Date.now() - run.startedAtEpoch) / 1000),
        }
      : null,
    schedule: config.schedule,
    nextScheduled: nextScheduledISO(),
  };
}

// ----------------------------------------------------------------------------
// API handlers
// ----------------------------------------------------------------------------

function apiHistory(url: URL): Response {
  const limit = Math.min(500, Math.max(1, Number(url.searchParams.get("limit")) || 50));
  const offset = Math.max(0, Number(url.searchParams.get("offset")) || 0);
  const rows = db
    .query(
      `SELECT id, run_id AS runId, relative_path AS relPath, path, library, source_codec AS sourceCodec,
              target_codec AS targetCodec, resolution, duration_seconds AS durationSec, quality,
              size_before AS sizeBefore, size_after AS sizeAfter, saved_bytes AS savedBytes,
              saved_pct AS savedPct, replaced, status, decode_mode AS decode,
              encode_seconds AS encodeSeconds, stage, encoder, finished_at AS finishedAt
       FROM files ORDER BY id DESC LIMIT ? OFFSET ?`
    )
    .all(limit, offset);
  const total = (db.query("SELECT COUNT(*) AS c FROM files").get() as any).c;
  return json({ total, files: rows });
}

function apiRuns(url: URL): Response {
  const limit = Math.min(200, Math.max(1, Number(url.searchParams.get("limit")) || 20));
  const rows = db
    .query(
      `SELECT id, started_at AS startedAt, finished_at AS finishedAt, status, trigger, quality,
              total_files AS totalFiles, queued, encoded, skipped_hevc AS skippedHevc,
              skipped_larger AS skippedLarger, skipped_other AS skippedOther, failed,
              bytes_before_total AS bytesBefore, bytes_after_total AS bytesAfter,
              bytes_saved_total AS bytesSaved
       FROM runs ORDER BY id DESC LIMIT ?`
    )
    .all(limit);
  return json({ runs: rows });
}

function apiStats(): Response {
  const row = db
    .query(
      `SELECT
         (SELECT COUNT(*) FROM files WHERE replaced = 1) AS totalFilesReplaced,
         (SELECT COALESCE(SUM(saved_bytes), 0) FROM files WHERE replaced = 1) AS totalBytesSaved,
         (SELECT COUNT(*) FROM files WHERE status = 'not_smaller') AS totalKeptLarger,
         (SELECT COUNT(*) FROM files WHERE status = 'failed') AS totalFailed,
         (SELECT MAX(finished_at) FROM runs) AS lastRunAt`
    )
    .get();
  return json(row);
}

function configPublic() {
  return {
    port: config.port,
    host: config.host,
    defaultQuality: config.defaultQuality,
    concurrency: config.concurrency,
    scanConcurrency: config.scanConcurrency,
    schedule: config.schedule,
    stage2: config.stage2,
    priority: config.priority,
    originalsDir: config.originalsDir,
    originalsKeepDays: config.originalsKeepDays,
  };
}

function validSchedule(s: any): Schedule | null {
  if (!s || typeof s !== "object") return null;
  const time = typeof s.time === "string" && /^\d{2}:\d{2}$/.test(s.time) ? s.time : config.schedule.time;
  const days = Array.isArray(s.days) ? s.days.map(Number).filter((d: number) => d >= 0 && d <= 6) : config.schedule.days;
  return { enabled: !!s.enabled, time, days };
}

async function apiConfigPost(req: Request): Promise<Response> {
  const body = await readJson(req);
  if (body.defaultQuality !== undefined) config.defaultQuality = clampQuality(body.defaultQuality);
  if (body.concurrency !== undefined) {
    config.concurrency = clampConcurrency(body.concurrency);
    // If a run is mid-transcode, adapt its worker pool live.
    applyConcurrencyToActiveRun();
  }
  if (body.scanConcurrency !== undefined) config.scanConcurrency = clampScanConcurrency(body.scanConcurrency);
  if (body.schedule !== undefined) {
    const s = validSchedule(body.schedule);
    if (!s) return json({ error: "invalid schedule" }, 400);
    config.schedule = s;
  }
  saveConfig();
  return json(configPublic());
}

async function apiLibrariesPut(req: Request): Promise<Response> {
  const body = await readJson(req);
  const items = body.libraries;
  if (!Array.isArray(items)) return json({ error: "libraries must be an array" }, 400);
  const invalid: string[] = [];
  for (const it of items) {
    const p = it && typeof it.path === "string" ? it.path.trim() : "";
    if (!p || !p.startsWith("/")) invalid.push(String(it?.path ?? ""));
  }
  if (invalid.length) return json({ error: "each library needs an absolute path (starting with /)", invalid }, 400);
  // De-duplicate by path (libraries.path is UNIQUE).
  const seen = new Set<string>();
  const deduped = items.filter((it: any) => {
    const p = it.path.trim();
    if (seen.has(p)) return false;
    seen.add(p);
    return true;
  });
  const saved = replaceLibraries(deduped);
  return json({ libraries: saved });
}

// ----------------------------------------------------------------------------
// Router
// ----------------------------------------------------------------------------

async function handle(req: Request): Promise<Response> {
  const url = new URL(req.url);
  const path = url.pathname;
  const method = req.method;

  if (path === "/favicon.ico") return new Response(null, { status: 204 });

  if (path === "/" || path === "/index.html") {
    return serveFile(join(PUBLIC_DIR, "index.html"));
  }

  if (path.startsWith("/api/")) {
    if (path === "/api/status" && method === "GET") return json(statusSnapshot());
    if (path === "/api/start" && method === "POST") {
      const body = await readJson(req);
      try {
        const r = startRun("manual", Array.isArray(body.libraryIds) ? body.libraryIds : undefined);
        return json(r);
      } catch (e: any) {
        return json({ error: e.message || "could not start" }, e.statusCode || 500);
      }
    }
    if (path === "/api/stop" && method === "POST") {
      return stopRun() ? json({ ok: true }) : json({ error: "not running" }, 409);
    }
    if (path === "/api/history" && method === "GET") return apiHistory(url);
    if (path === "/api/runs" && method === "GET") return apiRuns(url);
    if (path === "/api/stats" && method === "GET") return apiStats();
    if (path === "/api/config" && method === "GET") return json(configPublic());
    if (path === "/api/config" && method === "POST") return apiConfigPost(req);
    if (path === "/api/libraries" && method === "GET") return json({ libraries: listLibraries() });
    if (path === "/api/libraries" && (method === "PUT" || method === "POST")) return apiLibrariesPut(req);

    return json({ error: "not found" }, 404);
  }

  return new Response("Not found", { status: 404 });
}

// ----------------------------------------------------------------------------
// Boot
// ----------------------------------------------------------------------------

const server = Bun.serve({
  port: config.port,
  hostname: config.host,
  async fetch(req) {
    try {
      return await handle(req);
    } catch (e) {
      log(`request error: ${e}`);
      return json({ error: "internal error" }, 500);
    }
  },
});

log(`simple-media-transcoder service listening on http://${config.host}:${server.port}`);
log(`web UI: http://localhost:${server.port}  (LAN: http://<this-mac>.local:${server.port})`);

sweepOriginals();
setInterval(sweepOriginals, 3_600_000);
