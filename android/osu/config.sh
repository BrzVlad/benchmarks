# Benchmark configuration. Every value can be overridden from the environment or from config.local.sh (git-ignored),
# which is sourced before this file. Leave the custom build paths empty to use the stock SDK, workload and runtime packs.

# dotnet/android checkout with a completed local build (`make prepare && make all` or `./build.sh`).
# When set, its bundled SDK and workload packs are used via `<repo>/dotnet-local.sh`.
: "${ANDROID_REPO:=}"

# Directory containing a locally built Microsoft.NETCore.App.Runtime.android-arm64.<version>.nupkg,
# typically <runtime>/artifacts/packages/Release/Shipping after
# `./build.sh clr+libs+packs -os android -arch arm64 -c Release`.
: "${RUNTIME_PACKAGES:=}"

# coreclr, or mono (UseMonoRuntime=true; no EventPipe trace, GC data comes from Mono's logcat GC log instead).
: "${RUNTIME:=coreclr}"

# Target framework of the test APK. Empty selects net<SDK major>.0-android.
: "${TARGET_FRAMEWORK:=}"
: "${CONFIGURATION:=Release}"

: "${ANDROID_SDK_DIRECTORY:=${ANDROID_HOME:-$HOME/android-toolchain/sdk}}"
: "${JAVA_SDK_DIRECTORY:=$HOME/android-toolchain/jdk-25}"

# 1 builds the APK with the EventPipe diagnostic port (suspends at startup until dotnet-trace connects).
: "${TRACE:=1}"
: "${DIAGNOSTIC_PORT:=9000}"
# GC keyword (0x1) at Informational: GCStart/End, SuspendEE/RestartEE, heap stats. OsuBench supplies phase markers.
: "${TRACE_PROVIDERS:=Microsoft-Windows-DotNETRuntime:0x1:4,OsuBench}"
# Block is lossless (.NET 11+); Drop is the lossy circular buffer.
: "${TRACE_BUFFERING:=Block}"

# Measured gameplay time (split evenly across the four rulesets) and unmeasured warmup per ruleset.
: "${MEASURE_SECONDS:=180}"
: "${WARMUP_SECONDS:=10}"
: "${RUNS:=1}"
: "${COOLDOWN_SECONDS:=60}"

: "${DOTNET_TRACE:=$(command -v dotnet-trace || echo "$HOME/.dotnet/tools/dotnet-trace")}"
: "${DOTNET_DSROUTER:=$(command -v dotnet-dsrouter || echo "$HOME/.dotnet/tools/dotnet-dsrouter")}"
: "${ADB:=$(command -v adb || echo "$ANDROID_SDK_DIRECTORY/platform-tools/adb")}"
