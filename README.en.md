# PICO Connect Mac Fix

An open-source, non-invasive performance fix for severe frame drops and high encoding latency in **PICO Connect** desktop streaming on **Apple Silicon Macs**.

- **Zero modification to official files**: `/Applications/PICO Connect.app` and `/Library/Application Support/PICO Streaming Service.app` are never altered.
- **One-click isolated install**: clones only the ~27 MB streaming service into `~/Applications/PICO-Connect-Fix/`, compiles `libpicofix.dylib` locally from source, and injects it via `DYLD_INSERT_LIBRARIES`.
- **One-command revert**: switch back to the untouched official service or uninstall completely at any time.

> **Compatibility & Disclaimer**:
> - **Currently tested and compatible ONLY with `PICO Connect 20.7.5` / `PICO Streaming Service (ps_server) 2.5.7.5`.** Other versions are untested and may not work (internal symbols, encoder parameters, or IPC behavior may differ).
> - Unofficial community optimization. No PICO binaries or assets are redistributed.
> - Tested environment: **Apple M2 Max / macOS 26.5.1 / PICO Connect 20.7.5 (`ps_server 2.5.7.5`)**.

[中文文档](./README.md)

## Root Causes Found

1. **`RealTime=true` triggers a deterministic 3-second AVE throttle (biggest hidden bug)**: standalone per-second `VideoToolbox` benchmarks prove that with `kVTCompressionPropertyKey_RealTime=true`, Apple's `ave.hevc` encoder drops permanently into a slow gear at **`t = 3.0s`** (`4096×2304`: `12.3 → 15.8 ms`; `3840×2176`: `11.7 → 21.0 ms`; `3840×2160`: up to `56.1 ms`). Forcing **`RealTime=false`** completely eliminates the throttle (rock-flat for 18s).
2. **Slow default `MotionEstimationSearchMode`**: M2 Max `ave.hevc` defaults to `mode=4` (`320×192`, `CacheMode=1`). Switching to **`mode=0` (`192×96`, `CacheMode=0`)** saves **`2.55 ms/frame`** on `4096×2304` (`12.16 → 9.61 ms`) and **`3.6 ms/frame`** on `3840×2176`, while keeping 4× larger search area than `mode=6` (`96×64`).
3. **Missing VideoToolbox speed hints**: `ps_server` omits `PrioritizeEncodingSpeedOverQuality=true`, `MaximizePowerEfficiency=false`, and `SpatialAdaptiveQPLevel=Disable`, while allowing 140–168 Mbps average / 440–670 Mbps spike bitrates.
4. **BGRA input (`37.7 MB/frame`)**: feeding `BGRA` instead of `420v (NV12)` adds ~4.0 ms/frame at `4K@90fps` (`15.89 ms` vs `11.91 ms`).
5. **Apple `VTEncoderXPCService` dual-session throttle**: whenever two real-time HEVC `VTCompressionSession`s actively encode inside the same process, the second (or both) drop into a slow gear (`3072×1984` solo: **`7.43 ms`**; dual-session: **`25.9–27.5 ms`**, >3× slower).
6. **Never enable `EnableLowLatencyRateControl` / `EncoderUsage=1` / `CBR`**: `EnableLowLatencyRateControl` halves 4K HEVC throughput (`41.5 fps / 24.09 ms`); `EncoderUsage=1` fails all frames; `CBR=60M` spikes to `49.5 ms` at `t=3s`.
7. **Debug log spam**: default `ps_server` writes ~20 MB of debug logs every 5 minutes.

## What Changed ([src/picofix.m](./src/picofix.m))

1. **Force `RealTime=false` + `MotionEstimationSearchMode=0` + 6/6 VideoToolbox speed hints** (clamps `ps_server`'s `RealTime=true` back to `false`; never sets `EnableLowLatencyRateControl`).
2. **Bitrate & color clamps**: `4K` capped at `60/90 Mbps`, `<4K` at `30/45 Mbps`, non-zero GOP raised to `450`, color tags normalized to `ITU_R_709_2` (BT.709).
3. **Zero-copy `ScreenCaptureKit 420v` (`PICOFIX_SCK=1`)**: swaps encoder input directly with native `420v` `IOSurface` (`0.00 ms` conversion), `showsCursor=0` (prevents double cursor in VR), `queueDepth=3`, explicit BT.709. Uses non-prompting `CGPreflightScreenCaptureAccess()` and falls back automatically to a Metal `BGRA → 420v` compute shader if permission isn't granted.
4. **Single active HW `VTCompressionSession` (`PICOFIX_SINGLE_VT=1`)**: hands `ps_server` an un-prepared `64×64` dummy handle and keeps strictly **one** live hardware encoder across dual displays (debounced `80 ms` on focus switch, `~10–30 ms` recreate), completely eliminating dual-session throttling.
5. **Debug log suppression**: calls `ps_base::LogWriter::SetOuputLogLevel(1)` if exported.
6. **Optional queue drain (`PICOFIX_DRAIN=0` by default)**: disabled because `ps_server` requests an IDR keyframe on `FrameDropped`, which can trigger IDR storms.

## Measured Gains

Environment: Apple M2 Max (30-core GPU, 32 GB), macOS `26.5.1`, PICO Connect `20.7.5` / `ps_server 2.5.7.5`, Wi-Fi 5GHz 80MHz (RTT `4.9 ms`, 0% loss).

### Live Headset Streaming

| Display | Official `2.5.7.5` | `v5.2–v5.4` | **`v5.6` (`RealTime=false` + `me=0`)** |
| :--- | :--- | :--- | :--- |
| Main `4096×2304 @ 90fps` | `32–46 ms` (**33%–64.5%** drops) | `11.4–13.6 ms` (slow gear `20.5 ms`) | **`9.74–10.15 ms`** (min **`8.60 ms`**, **0%–0.26%** drops at `45–56.8 Mbps`, 0 slow gears) |
| Built-in `3072×1984 @ 90fps` | `25.9–27.5 ms` (min `17.4 ms`) | `8.39–9.52 ms` (min `7.51 ms`) | **`7.22–7.51 ms`** (min **`6.04 ms`**, **0** proactive drops, `pending_gap=0.024`) |

### Standalone 18s Benchmark (0 errors, 0 throttles)

| Resolution | Default (`RealTime=YES, me=4`) | `RealTime=NO` only | **`RealTime=NO + me=0` (`v5.6`)** |
| :--- | :---: | :---: | :---: |
| `4096×2304 @ 90fps` | `15.8 ms` steady (flips at 3s) | `12.16 ms` | **`9.61 ms`** (min `8.41 ms`) |
| `3840×2176 @ 90fps` | `21.0 ms` steady (flips at 3s) | — | **`8.78 ms`** (min `7.66 ms`) |
| `3072×1984 @ 90fps` | `13.9 ms` slow gear | — | **`9.05 ms`** (min `7.84 ms`) |

## Quick Start

Requires **PICO Connect `20.7.5` (`ps_server 2.5.7.5`)**, Apple Silicon Mac, and Xcode Command Line Tools (`xcode-select --install`).

```zsh
git clone https://github.com/hiyasame/pico-connect-mac-fix.git
cd pico-connect-mac-fix
./install.sh
```

Options: `--dry-run`, `--build-only`, `--no-start`, `--force`.

### Enable Zero-Copy ScreenCaptureKit (one-time)
1. **System Settings → Privacy & Security → Screen & System Audio Recording**
2. Add `~/Applications/PICO-Connect-Fix/streaming-service/Contents/MacOS/ps_server`
3. Restart the isolated service:
   ```zsh
   launchctl kickstart -k "gui/$(id -u)/com.picoxr.streaming.swan.service.agent"
   ```

### Management
```zsh
~/Applications/PICO-Connect-Fix/bin/status.sh     # Status & latest encode stats
~/Applications/PICO-Connect-Fix/bin/start.sh      # Start fix (run once after reboot)
~/Applications/PICO-Connect-Fix/bin/restore.sh    # Revert to official service
~/Applications/PICO-Connect-Fix/bin/uninstall.sh  # Revert & delete isolated dir
```

## License

[MIT](./LICENSE)
