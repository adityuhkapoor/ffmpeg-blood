# ffmpeg-blood

A high-performance, multi-call drop-in **`ffmpeg` & `ffprobe`** acceleration layer written in **Blood v0.0.24**, featuring:

- **Pure-Blood zero-subprocess fast-paths** for the highest-frequency latency-dominated media commands:
  - **Sub-millisecond native `ffprobe`** (`0.07–0.20 ms` parse/format; **7–11× faster** end-to-end than stock `ffprobe`) for **MP4/MOV/M4V/M4A (ISO BMFF)**, **Matroska/WebM (EBML)**, **WAV (RIFF)**, **PNG (`IHDR`)**, **JPEG (`SOF0`/`SOF1`/`SOF2`)**, **WebP (`VP8`/`VP8L`/`VP8X`)**, **GIF (`GIF87a`/`GIF89a`)**, **FLAC (`STREAMINFO`)**, **MP3 (MPEG/Xing/VBRI)**, and **OGG (Opus/Vorbis)** using targeted `read_at` header/atom reads (never reads gigabyte `mdat` payloads!).
  - **Native MP4/MOV copy, trim, concat & `+faststart` atom relocator** (**2.9× faster** than stock `ffmpeg`, **4.2× faster** than a wrapper) for `-c copy -movflags +faststart`, `-c copy -an [-movflags +faststart]`, keyframe-aligned `-ss`/`-to`/`-t` stream-copy trims, and `-f concat` remuxing with automatic `stco` → `co64` promotion, all written directly in Blood.
  - **Native canonical WAV/PCM audio fast-paths** for sample-aligned trim, concat, linear/dB volume gain (`s16le` clamped & `f32le`), and `anullsrc` silence generation (`RIFF`/`WAVE`).
  - **Native pure-Blood PNG codec & image fast-paths** (`src/image_sheet.blood`) for 8-bit non-interlaced PNG decode (Grayscale, RGB, Indexed `PLTE`/`tRNS`, Grayscale+Alpha, RGBA; all 5 scanline filters) and RGB/RGBA encode, handling `scale`/`crop` chains and multi-input `hstack`, `vstack`, `xstack`, and `concat+tile` contact sheets with zero subprocess spawn and strict `-n` protection.
- **Deterministic fallback ledger & gap reporter** (`--fallback-stats [--json] [--clear]`, alias `--gaps`) logging compact, privacy-sanitized JSONL entries (flag/codec/extension tokens only — never paths or URLs) whenever execution falls back to upstream `ffprobe` or software/unaccelerated `ffmpeg`, auto-rotated at ~1 MiB.
- **Zero-copy Apple Silicon VideoToolbox / Metal / AudioToolbox acceleration** (`h264_videotoolbox`, `hevc_videotoolbox` + `hvc1`, `prores_videotoolbox`, `aac_at`, `scale_vt`, `transpose_vt`, `yadif_videotoolbox`) + **cross-machine NVENC** (`h264_nvenc`, `hevc_nvenc`, `-hwaccel cuda`) with bulletproof automatic software fallback.
- **Apple Silicon QoS-aware dual-pool `flock` scheduler** with macOS `kern.sched_recommended_cores` thermal/battery-aware slot scaling and zero-overhead `execv` passthrough for info/bypass commands.

## Measured Benchmarks (Apple M5 Max, 18-core, synthetic 10s 1080p60)

All benchmarks use purely synthetic media (`ffmpeg -f lavfi -i testsrc2=...`) and are reproducible via `./scripts/bench.sh`.

| Workload | Stock Homebrew `ffmpeg`/`ffprobe` | `ffmpeg-blood` (Blood v0.0.24) | Win |
|---|---|---|---|
| **10s 1080p60 → 1080p60** (`libx264` CRF 17 + `aac`) | `5.95 s` wall / `25.92 CPU-s` | **`1.86 s` wall / `0.63 CPU-s`** | **`3.2×` wall, `41×` less CPU** |
| **10s 1080p60 → 540p30 VBV `+faststart`** (`scale`, `fps=30`, `bt709`) | `1.93 s` wall / `9.31 CPU-s` | **`1.85 s` wall / `0.75 CPU-s`** | **Faster wall, `12.4×` less CPU** |
| **`-c copy -movflags +faststart`** (MP4 `moov` relocation) | `74.81 ms` | **`25.75 ms`** (`1.17 ms` internal) | **`2.9×` faster** (zero subprocess) |
| **`ffprobe` JSON** (MP4, 25-run avg) | `47.47 ms/call` | **`6.45 ms/call`** (`0.13 ms` internal) | **`7.4×` faster** |
| **`ffprobe` JSON** (MKV, 25-run avg) | `70.47 ms/call` | **`6.30 ms/call`** (`0.20 ms` internal) | **`11.2×` faster** |
| **`ffprobe` JSON** (PNG, 25-run avg) | `52.90 ms/call` | **`7.55 ms/call`** (`0.07 ms` internal) | **`7.0×` faster** |
| **Binary size (`--release --lto thin`)** | — | **`555 KB`** (multi-call `ffmpeg`+`ffprobe`) | `4.95 s` release build |

## Architecture

```
argv[0] / flags
  ├── ffprobe (or `--probe`)
  │     ├── Supported query + MP4/MOV/MKV/WebM/WAV/PNG ──► Pure-Blood `probe_native` (<0.2 ms, 0 fork)
  │     └── Complex flags / exotic container ─────────────► Zero-overhead `execv` to real `ffprobe`
  │
  └── ffmpeg
        ├── Info flags (`-version`, `-h`, ...) / bypass ──► Zero-overhead `execv` to real `ffmpeg`
        ├── Pure `-c copy -movflags +faststart` MP4 ──────► Pure-Blood `mp4_faststart` (0 fork)
        └── Transcode / filter / remux ───────────────────► `planner` (VT / NVENC / SW)
              ├── Dual-pool `flock` (`ffmpeg-hw` / `ffmpeg-cpu`, adaptive cores)
              ├── Zero-copy Metal/VT (`videotoolbox_vld`, `fps` before `scale_vt`/`transpose_vt`/`yadif_videotoolbox`)
              ├── Image-extraction guard (skips GPU->CPU readback on PNG/JPEG sequences)
              └── Automatic single-retry software fallback on any HW exit != 0
```

### Key Optimizations

1. **Pure-Blood Native `ffprobe` (`src/probe_native.blood`)**
   - Supports `-show_format`, `-show_streams`, `-show_packets`, `-show_entries`, `-select_streams`, and `-of json|default|compact|flat|csv` (including `noprint_wrappers=1`, `nokey=1`, `p=0`).
   - Reads H.264 profile and level from MP4/MOV `avcC`, plus color range, matrix, transfer and primaries from `colr` (`nclx` or `nclc`). Explicit queries for missing codec metadata retain the standard probe path.
   - Computes MP4/MOV `avg_frame_rate`, `codec_tag`, `time_base`, `start_pts`, `start_time`, `duration_ts`, `duration`, `nb_frames`, and non-fragmented MP4/MOV packet tables (`stream_index`, `pts`, `pts_time`, `dts`, `dts_time`, `duration`, `duration_time`, `size`, `pos`, `flags`, honoring `elst`/`ctts` v0 & v1/`stss` and byte-offset ordering across streams) with zero subprocess spawn.
   - Uses targeted `Fs.read_at` atom/chunk walking so multi-gigabyte MP4/WAV files only read headers and the `moov` atom.
   - Transparently falls back via `execv` to stock `ffprobe` for frame dumps, fragmented MP4 (`moof`/`mvex`), complex multi-entry `elst` edit lists when `start_time`/`start_pts` or packets are requested, network URLs, or unsupported containers.
2. **Pure-Blood Native `+faststart`, Trim & Concat Remuxer (`src/mp4_faststart.blood`, `src/mp4_copy.blood`, `src/mp4_edit.blood`)**
   - Intercepts clean `-i in.mp4 -c copy -movflags +faststart out.mp4` and `-c copy -an` calls, moves `moov` right after `ftyp`, shifts every 32-bit `stco` and 64-bit `co64` chunk offset recursively, and streams out `mdat` in 256 KB chunks.
   - Handles keyframe-aligned stream-copy trims (`-ss`/`-to`/`-t`) and `-f concat` remuxing — including `-an` and `-map 0:v[:0]` video-only concat that safely ignores differing audio tracks across inputs — (verifying matching track counts, `stsd` bytes, and `mdhd.timescale`; promoting `stco` → `co64` when needed) while emitting `ftyp + moov + mdat`.
   - Bails safely to real `ffmpeg` on fragmented MP4s (`mvex`/`moof`), `moov > 64 MiB`, incompatible tracks, `-n` collisions, or unsupported directives.
3. **Pure-Blood Native WAV/PCM Audio Fast-Paths (`src/wav_ops.blood`)**
   - Supports canonical PCM (`u8`/`s16le`/`s24le`/`s32le`) and IEEE float (`f32le`) for sample-aligned trim, matching-format concat, linear/dB `volume=` gain (`s16le` clamped and `f32le`), and `anullsrc` silence generation.
4. **Pure-Blood Native PNG Codec & Image Fast-Paths (`src/image_sheet.blood`)**
   - Clean-room 8-bit non-interlaced PNG decoder (`inflate_zlib`, color types 0/2/3/4/6, `PLTE` + optional `tRNS`, all 5 scanline filters, CRC32 check) and RGB/RGBA encoder (`deflate_zlib_level(..., 3)` + IEEE CRC32).
   - Handles single-input `-vf` `scale=W:H` (including `-1`/`-2` aspect preservation and `:flags=`) and `crop=W:H[:X:Y]` chains using separable 2-pass area/bilinear resampling with premultiplied alpha.
   - Handles multi-input `-filter_complex` `hstack`, `vstack`, `xstack`, and `concat+tile` contact sheets (including optional per-input `scale` stages), respecting `-n` no-overwrite and falling back safely to upstream `ffmpeg` for interlaced/16-bit PNGs, mismatched dimensions, or complex filter expressions.
5. **Zero-Copy VideoToolbox / Metal Pipeline (`src/planner.blood`)**
   - Upgrades `libx264` / `libx265` on rawvideo `pipe:0`/`-` inputs to `h264_videotoolbox` / `hevc_videotoolbox` (`-prio_speed 1 -allow_sw 1`, `-tag:v hvc1` for HEVC, `-q:v` CRF mapping, no replay fallback on stdin).
   - Rewrites `libx264` → `h264_videotoolbox`, `libx265` → `hevc_videotoolbox` (auto-adding `-tag:v hvc1` for MP4/MOV), `prores`/`prores_ks`/`prores_aw` → `prores_videotoolbox`, and `aac` → `aac_at`. With WAV inputs, the planner keeps `aac` to avoid AudioToolbox padding the final packet past the source duration. Explicit `aac_at` still works.
   - Rewrites simple `-vf` chains (`fps=N`, even `scale=W:H`, `transpose=0..3`, `yadif`) into zero-copy `videotoolbox_vld` chains (`fps=N,yadif_videotoolbox,transpose_vt=...,scale_vt=...`), placing `fps=` first so the GPU scales fewer frames.
   - Drops redundant trailing `-pix_fmt yuv420p` and `-colorspace/-color_primaries/-color_trc bt709` once Metal `scale_vt` stamps BT.709 directly on the GPU — preventing FFmpeg 8/9's `auto_scale_0` `-78 (Function not implemented)` failure in zero-copy pipelines.
   - With `-n`, runs the requested codecs and filters once. This preserves explicit hardware options and prevents a failed automatic hardware attempt from leaving a partial file that blocks the software retry.
   - Skips `-hwaccel` readback for CPU image sequence outputs (`.png`, `.jpg`, `.webp`, `image2`), keeping frame extraction fast.
   - Routes commands that already select a native hardware encoder (`h264_videotoolbox`, `hevc_videotoolbox`, `prores_videotoolbox`, `*_nvenc`, `*_vaapi`, `*_qsv`, `*_amf`) directly to the `ffmpeg-hw` pool (`nice=0`) with untouched args and zero fallback-ledger noise.
   - Respects x264/x265-specific guards (`-x264-params`, `-x265-params`, `-pass`, `-tune`, `-qp`, `-crf 0`, `-bf`, 10-bit/4:4:4 pixel formats, `-f null`, pipes).
6. **Cross-Machine NVENC Support**
   - Automatically detects CUDA/NVENC on Linux/Windows (or via `FFMPEG_BLOOD_BACKEND=nvenc`) and upgrades `libx264`/`libx265` to `h264_nvenc`/`hevc_nvenc` with mapped `-preset p1..p7` and `-rc vbr -cq`.
7. **Apple Silicon QoS-Aware Dual-Pool Scheduling**
   - `ffmpeg-hw` pool (`8` slots AC, adaptive via `kern.sched_recommended_cores`, `nice=0` to avoid macOS E-core throttling on Media Engine feeder threads, `-threads 2`).
   - `ffmpeg-cpu` pool (`3` slots AC, adaptive, `nice=5`, `-threads 4` / `-threads 6` for image extraction, `-filter_threads 2`).

## Build, Test & Install

Requires **Blood v0.0.24+** and a Clang/C11 toolchain.

```sh
# Run unit & integration tests + linter
blood test
blood lint

# Build optimized release binary
blood build --release --lto thin -o ./ffmpeg-blood

# Install as ~/.local/bin/ffmpeg-blood (leaves existing PATH shims untouched)
./install.sh

# Optionally replace ~/.local/bin/ffmpeg and ~/.local/bin/ffprobe shims
./install.sh --replace-path-shims

# Run reproducible synthetic benchmark & structural verification
./scripts/bench.sh
```

Inspect active installation and capabilities:
```sh
ffmpeg-blood --ffmpeg-blood-info
```

Inspect aggregated fallback statistics (or clear the ledger):
```sh
ffmpeg-blood --fallback-stats
ffmpeg-blood --gaps --json
ffmpeg-blood --fallback-stats --clear
```

Use native `ffprobe` mode directly (or via an `ffprobe` symlink):
```sh
ffmpeg-blood --probe -v error -show_format -show_streams -of json clip.mp4
```

## Environment Controls

| Variable | Legacy Alias | Effect |
|---|---|---|
| `FFMPEG_BLOOD_PASSTHROUGH=1` | `FFMPEG_RAW=1` | Full bypass via zero-overhead `execv` |
| `FFMPEG_BLOOD_TRACE=1` | `FFMPEG_DEBUG=1` | Log backend, pool, fast-path timing, and rewritten argv to stderr |
| `FFMPEG_BLOOD_SW=1` | `FFMPEG_SW=1` | Force software codecs (keeps pool & thread caps) |
| `FFMPEG_BLOOD_FG=1` | `FFMPEG_FG=1` | Bypass pool lock and `nice` (keeps HW accel & fast-paths) |
| `FFMPEG_BLOOD_NO_FASTPATH=1` | — | Disable pure-Blood `ffprobe`, `+faststart`, and `-c copy -an` fast-paths |
| `FFMPEG_BLOOD_FALLBACK_LOG=<path\|0>` | — | Override fallback JSONL path (`0`/`off`/`false` disables logging) |
| `FFMPEG_BLOOD_FALLBACK_WARN=1` | — | Emit a 1-line stderr notice on each fallback |
| `FFMPEG_BLOOD_BACKEND=...` | — | Override backend (`videotoolbox`, `nvenc`, `vaapi`, `sw`) |
| `FFMPEG_HW_SLOTS=8` | — | Override `ffmpeg-hw` pool concurrency |
| `FFMPEG_CPU_SLOTS=3` | — | Override `ffmpeg-cpu` pool concurrency |
| `FFMPEG_REAL=/path/to/ffmpeg` | — | Override underlying real `ffmpeg` binary |
| `FFPROBE_REAL=/path/to/ffprobe` | — | Override underlying real `ffprobe` binary |

## License

MIT — see [LICENSE](LICENSE).
