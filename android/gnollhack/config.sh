# Benchmark configuration. Every value can be overridden from the environment or from config.local.sh (git-ignored),
# which is sourced before this file. Leave the custom build paths empty to use the stock SDK, workload and runtime packs.

: "${GNOLLHACK_REPO:=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/GnollHack}"

# dotnet/android checkout with a completed local build (`make prepare && make all` or `./build.sh`).
# When set, its bundled SDK and workload packs are used via `<repo>/dotnet-local.sh`.
: "${ANDROID_REPO:=}"

# Directory containing a locally built Microsoft.NETCore.App.Runtime.android-arm64.<version>.nupkg,
# typically <runtime>/artifacts/packages/Release/Shipping after
# `./build.sh clr+libs+packs -os android -arch arm64 -c Release`.
: "${RUNTIME_PACKAGES:=}"

# coreclr or mono.
: "${RUNTIME:=coreclr}"
: "${CONFIGURATION:=Release}"

# default: no DOTNET_GCgen0size/GCGen0MaxBudget (the runtime's default gen0 budget, like the developer's GC test APK).
# app: the 128 MiB gen0 budget GnollHack normally ships with (Platforms/Android/EnvironmentCoreCLR.txt).
: "${NURSERY:=default}"
# 0 draws the map in a TextureView (Settings > Direct GL Draw off), 1 in the SurfaceView-based GL view.
: "${SURFACE_VIEW:=0}"

: "${ANDROID_SDK_DIRECTORY:=${ANDROID_HOME:-$HOME/android-toolchain/sdk}}"
: "${ANDROID_NDK_DIRECTORY:=${ANDROID_NDK_HOME:-$HOME/android-toolchain/ndk}}"
: "${ANDROID_NATIVE_API_LEVEL:=26}"
: "${JAVA_SDK_DIRECTORY:=$HOME/android-toolchain/jdk-21}"

# External GnollHack assets (prepare-native.sh).
: "${TILESET_RELEASE:=4.3.0-1}"
: "${SOUNDBANK_URL:=https://github.com/hyvanmielenpelit/GnollHackSoundSet/releases/download/4.3.0-9/SoundBanks-430-9.zip}"

# Replay played by the benchmark; continuation files (rpcont-*) next to it are pushed too.
: "${REPLAY:=replay-TestCharacter-T1-430-50-9862691220053562653.gnhrec.gz}"

# 1 builds the APK with the EventPipe diagnostic port (suspends at startup until dotnet-trace connects).
: "${TRACE:=1}"
: "${DIAGNOSTIC_PORT:=9000}"
# GC keyword (0x1) at Informational: GCStart/End, SuspendEE/RestartEE, heap stats. GnhBench supplies phase markers.
: "${TRACE_PROVIDERS:=Microsoft-Windows-DotNETRuntime:0x1:4,GnhBench}"
# Block is lossless (.NET 11+); Drop is the lossy circular buffer.
: "${TRACE_BUFFERING:=Block}"

# Measured replay time and unmeasured warmup before it.
: "${MEASURE_SECONDS:=120}"
: "${WARMUP_SECONDS:=10}"
: "${RUNS:=1}"
: "${COOLDOWN_SECONDS:=60}"

: "${DOTNET_TRACE:=$(command -v dotnet-trace || echo "$HOME/.dotnet/tools/dotnet-trace")}"
: "${DOTNET_DSROUTER:=$(command -v dotnet-dsrouter || echo "$HOME/.dotnet/tools/dotnet-dsrouter")}"
: "${ADB:=$(command -v adb || echo "$ANDROID_SDK_DIRECTORY/platform-tools/adb")}"
