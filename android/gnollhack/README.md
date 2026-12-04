# GnollHack Android replay GC benchmark

Plays a recorded GnollHack game (a replay provided by the GnollHack developers) unattended on a connected Android
device with CoreCLR and collects:

- complete per-GC data through `dotnet-trace` (EventPipe over `dotnet-dsrouter`),
- map frame data printed by the app to logcat,
- the full logcat of the run.

The app-side code is on the `android-gc-bench` branch of https://github.com/BrzVlad/GnollHack, included as the
`GnollHack` submodule. See `GnollHack/README-android-gc-bench.md` for the intent extras and the logcat format.

By default the benchmark uses the configuration the developers identified as problematic:

- the map is drawn in a `TextureView` (Settings > Direct GL View off) instead of the SurfaceView-based GL view,
- the runtime's default gen0 budget instead of the 128 MiB nursery the app normally ships with. This is the upstream
  `GnhGcBenchmark=true` build (package `com.soundmindentertainment.gnollhack.gcbenchmark`, environment file
  `Platforms/Android/EnvironmentGcBenchmark.txt`), the same as the developers' GC test APK.

## Setup

```sh
git submodule update --init android/gnollhack/GnollHack
dotnet tool install -g dotnet-trace
dotnet tool install -g dotnet-dsrouter
```

Requirements:

- macOS or Linux with clang, `make`, `curl` and `unzip` (the game data compilers are built from source),
- a .NET 11+ SDK with the `maui-android` workload,
- the Android SDK (`ANDROID_SDK_DIRECTORY`), NDK (`ANDROID_NDK_DIRECTORY`) and a JDK (`JAVA_SDK_DIRECTORY`),
- one device connected through `adb`. The app shows over the lock screen, but the screen must be able to turn on.

## Usage

```sh
./bench.sh [label]          # build.sh + run.sh
./prepare-native.sh         # native library, game data and external assets (build.sh runs it; cached)
./build.sh                  # build the APK into artifacts/apk
./run.sh [label]            # install, push the replay, run, collect, analyze
```

Results go to `results/<timestamp>[-label]/run-N/`.

`prepare-native.sh` builds the host tools (`makedefs`, `levcomp`, `dgncomp`, `dlb`), compiles the game data into
`nhdat`, builds `libgnollhackdroid.so` for arm64 with the NDK and downloads the tileset and the FMOD sound banks into
the submodule. Its outputs are ignored by git there.

## Configuration

All settings are in `config.sh`. Override them in the environment or in a git-ignored `config.local.sh`.

| Setting | Default | Meaning |
| --- | --- | --- |
| `NURSERY` | `default` | `default`: the runtime's gen0 budget (`GnhGcBenchmark` build). `app`: the 128 MiB gen0 budget of the normal app. |
| `SURFACE_VIEW` | `0` | `0` draws the map in a `TextureView`, `1` in the SurfaceView-based GL view the app uses by default. |
| `REPLAY` | the provided replay | File name in `replays/`. Its `rpcont-*` continuation files are pushed too. |
| `RUNTIME` | `coreclr` | `coreclr` or `mono` (`mono` only with `NURSERY=app`). |
| `ANDROID_REPO` | empty | Local dotnet/android checkout. When set, builds with its `dotnet-local.sh`. |
| `RUNTIME_PACKAGES` | empty | Folder with exactly one `Microsoft.NETCore.App.Runtime.android-arm64.<ver>.nupkg`. |
| `CONFIGURATION` | `Release` | Build configuration. |
| `TRACE` | `1` | Build with the diagnostic port and collect a trace. `0` collects only logcat. |
| `TRACE_PROVIDERS` | `Microsoft-Windows-DotNETRuntime:0x1:4,GnhBench` | GC keyword at Informational level, plus the benchmark phase markers. |
| `TRACE_BUFFERING` | `Block` | `Block` makes the runtime wait instead of dropping events. |
| `MEASURE_SECONDS` / `WARMUP_SECONDS` | `120` / `10` | Measured and warmup replay time. |
| `RUNS` / `COOLDOWN_SECONDS` | `1` / `60` | Repetitions and the pause between them. |

The replay must not end before warmup + measure time, otherwise the run fails. The provided replay lasts about
135-140 s from its first input at normal speed on a Pixel 7a,
so warmup + measure must stay below that.

With a local runtime pack, `build.sh` removes the cached copy from `~/.nuget/packages`, points the `Microsoft.NETCore.App`
`KnownFrameworkReference` to the local version (`msbuild/LocalRuntimePack.targets`) and fails if restore resolved a
different version. `build.sh` rebuilds from scratch when the configuration changes.

## Flow

1. `run.sh` installs the APK and pushes the replay to `/sdcard/Android/data/<package>/files/bench/`.
2. The app starts with `--ez run-replay-benchmark true` and waits for the main menu.
3. It imports the replay into its replay folder, selects the map view, and opens the game page in replay mode, the
   same way as the in-app Performance Suite.
4. After the first replayed input, it plays `WARMUP_SECONDS` unmeasured, then `MEASURE_SECONDS` measured, stops the
   replay and prints `RESULT PASS`.

## Outputs

Each `run-N` folder contains:

| File | Content |
| --- | --- |
| `summary.md`, `summary.json` | FPS and GC statistics of the measured replay. |
| `logcat.txt` | Full `adb logcat -v threadtime` of the run. |
| `trace.nettrace` | EventPipe trace. Open it with PerfView or TraceEvent. |
| `gcs.csv` | One row per GC (TraceGC data). |
| `pauses.csv` | One row per runtime suspension: start, duration, reason, GCs involved. |
| `fps-windows.csv`, `slow-frames.csv` | FPS windows and slow frames from logcat. |
| `result.txt` | `PASS` or the failure reason. |
| `device.txt`, `battery-*.txt`, `thermal-*.txt` | Device model and state before and after the run. |
| `dsrouter.log`, `dotnet-trace.log` | Tool logs. |

## Metrics

- **Frames** are paints of the map canvas, timestamped with `Stopwatch` on the thread that paints the map. They are not Android
  presentation times. GnollHack only repaints the map while something changes, so idle stretches of the replay
  show up as lower FPS.
- **FPS windows**: frame count in each window of at least 500 ms. The summary reports average, minimum and p5.
- **Slow frames**: intervals between frames longer than 30 ms.
- **GC pauses**: from `GCSuspendEEStart` to `GCRestartEEStop`.
- **Slow frames overlapping a pause**: slow frames whose interval overlaps a pause. The logcat and trace clocks are
  aligned with the phase markers present in both.

## Changes on the submodule branch

Besides the benchmark code, the `android-gc-bench` branch:

- drops the `workloadVersion` pin from `GnollHackM/global.json` so any installed .NET 11 workload set builds it,
- uses SkiaSharp 4.158.0 instead of 4.159.0, which was not available from the package feeds the branch was
  built with. Drop that commit when 4.159.0 can be restored.
