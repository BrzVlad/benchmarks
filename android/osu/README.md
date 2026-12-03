# osu! Android gameplay GC benchmark

Runs osu! autoplay gameplay (osu, taiko, fruits, mania) on a connected Android device with CoreCLR and collects:

- complete per-GC data through `dotnet-trace` (EventPipe over `dotnet-dsrouter`),
- FPS data printed by the app to logcat,
- the full logcat of the run.

The app-side code is on the `android-gc-bench` branch of https://github.com/BrzVlad/osu, included as the `osu` submodule.
See `osu/osu.Game.Tests.Android/README.md` for the logcat format.

## Setup

```sh
git submodule update --init android/osu/osu
dotnet tool install -g dotnet-trace
dotnet tool install -g dotnet-dsrouter
```

Requirements:

- a .NET 11+ SDK (the CoreCLR EventPipe diagnostic server on Android ships in .NET 11+),
- the Android SDK (`ANDROID_SDK_DIRECTORY`, default `~/android-toolchain/sdk`) and a JDK (`JAVA_SDK_DIRECTORY`, default `~/android-toolchain/jdk-25`),
- one device connected through `adb`. The app shows over the lock screen, but the screen must be able to turn on.

## Usage

```sh
./bench.sh [label]   # build.sh + run.sh
./build.sh           # build the APK into artifacts/apk
./run.sh [label]     # install, run, collect, analyze
```

Results go to `results/<timestamp>[-label]/run-N/`.

## Configuration

All settings are in `config.sh`. Override them in the environment or in a git-ignored `config.local.sh`:

```sh
# config.local.sh
ANDROID_REPO=~/repos/android                                    # local dotnet/android (uses its dotnet-local.sh)
RUNTIME_PACKAGES=~/repos/runtime/artifacts/packages/Release/Shipping  # local runtime pack folder
MEASURE_SECONDS=180
```

| Setting | Default | Meaning |
| --- | --- | --- |
| `ANDROID_REPO` | empty | Local dotnet/android checkout. When set, builds with its `dotnet-local.sh`. |
| `RUNTIME_PACKAGES` | empty | Folder with exactly one `Microsoft.NETCore.App.Runtime.android-arm64.<ver>.nupkg`. Its major version must match the TFM. |
| `TARGET_FRAMEWORK` | `net<sdk major>.0-android` | TFM of the test app. |
| `CONFIGURATION` | `Release` | Build configuration. |
| `TRACE` | `1` | Build with the diagnostic port and collect a trace. `0` collects only logcat. |
| `TRACE_PROVIDERS` | `Microsoft-Windows-DotNETRuntime:0x1:4,OsuBench` | GC keyword at Informational level, plus the benchmark phase markers. |
| `TRACE_BUFFERING` | `Block` | `Block` makes the runtime wait instead of dropping events. |
| `MEASURE_SECONDS` / `WARMUP_SECONDS` | `180` / `10` | Measured and warmup time, split across the four rulesets. |
| `RUNS` / `COOLDOWN_SECONDS` | `1` / `60` | Repetitions and the pause between them. |

With a local runtime pack, `build.sh` removes the cached copy from `~/.nuget/packages`, points the `Microsoft.NETCore.App` `KnownFrameworkReference` to the local version (`msbuild/LocalRuntimePack.targets`) and fails if restore resolved a different version.
`build.sh` rebuilds from scratch when the configuration changes.

## Outputs

Each `run-N` folder contains:

| File | Content |
| --- | --- |
| `summary.md`, `summary.json` | Per-ruleset and combined FPS and GC statistics. |
| `logcat.txt` | Full `adb logcat -v threadtime` of the run. |
| `trace.nettrace` | EventPipe trace. Open it with PerfView or TraceEvent. |
| `gcs.csv` | One row per GC (TraceGC data). |
| `pauses.csv` | One row per runtime suspension: start, duration, reason, GCs involved. |
| `fps-windows.csv`, `slow-frames.csv` | FPS windows and slow frames from logcat. |
| `result.txt` | `PASS` or the failure reason. |
| `device.txt`, `battery-*.txt`, `thermal-*.txt` | Device model and state before and after the run. |
| `dsrouter.log`, `dotnet-trace.log` | Tool logs. |

`build-info.txt` (copied from `artifacts/apk/` into the results folder) records the SDK, TFM, commits, the requested and resolved runtime pack and the `libcoreclr.so` hash.

## Metrics

- **Frames** are draw-loop iterations, timestamped with `Stopwatch` on the draw thread. They are not Android presentation times.
- **FPS windows**: frame count in each window of at least 500 ms. The summary reports average, minimum and p5.
- **Slow frames**: intervals between frames longer than 30 ms.
- **GC pauses**: from `GCSuspendEEStart` to `GCRestartEEStop`. A background GC can contribute several pauses. Non-GC suspensions are kept, with their reason.
- **Slow frames overlapping a pause**: slow frames whose interval overlaps a pause. The logcat and trace clocks are aligned with the phase markers present in both; the summary reports the alignment spread.

## Mono baseline

The harness targets CoreCLR. For a one-off Mono baseline, build with `UseMonoRuntime=true` (for example on .NET 10) and `TRACE=0`. The FPS data then comes only from logcat.
