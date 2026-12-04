#!/usr/bin/env bash
# Runs the benchmark APK from artifacts/apk on the connected device: pushes the replay, plays it unattended and
# collects logcat, an EventPipe GC trace (when the APK was built with TRACE=1) and an analysis summary for every run.
#
# Usage: ./run.sh [label]      results go to results/<timestamp>[-label]/run-<n>/
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -f "$here/config.local.sh" ]] && source "$here/config.local.sh"
source "$here/config.sh"

apk_dir="$here/artifacts/apk"
apk="$apk_dir/gnollhack-bench.apk"
if [[ ! -f "$apk" ]]; then
    echo "No APK in $apk_dir; run ./build.sh first." >&2
    exit 1
fi
apk_trace=$(sed -n 's/^trace=//p' "$apk_dir/build-info.txt")
port=$(sed -n 's/^diagnostic_port=//p' "$apk_dir/build-info.txt")
package=$(sed -n 's/^package=//p' "$apk_dir/build-info.txt")

if ! [[ "$MEASURE_SECONDS" =~ ^[0-9]+$ && "$WARMUP_SECONDS" =~ ^[0-9]+$ && "$RUNS" =~ ^[0-9]+$ ]] \
    || (( MEASURE_SECONDS < 4 || MEASURE_SECONDS > 1800 || WARMUP_SECONDS > 120 || RUNS < 1 )); then
    echo "MEASURE_SECONDS must be 4-1800, WARMUP_SECONDS 0-120 and RUNS >= 1." >&2
    exit 2
fi
case "$SURFACE_VIEW" in
    0) use_surface_view=false ;;
    1) use_surface_view=true ;;
    *) echo "SURFACE_VIEW must be 0 or 1." >&2; exit 2 ;;
esac

replay_dir="$here/replays"
if [[ ! -f "$replay_dir/$REPLAY" ]]; then
    echo "Replay $replay_dir/$REPLAY not found." >&2
    exit 1
fi
# replay-<stem>.gnhrec[.gz] continues in rpcont-<stem>_<n>.gnhrec[.gz]
stem=${REPLAY#replay-}
stem=${stem%%.*}
replay_files=("$replay_dir/$REPLAY")
for f in "$replay_dir/rpcont-${stem}_"*; do
    [[ -e "$f" ]] && replay_files+=("$f")
done

adb=("$ADB")
[[ -n "${ANDROID_SERIAL:-}" ]] && adb+=(-s "$ANDROID_SERIAL") || adb+=(-d)
label=${1:-}
results="$here/results/$(date +%Y%m%d-%H%M%S)${label:+-$label}"
mkdir -p "$results"
cp "$apk_dir/build-info.txt" "$results/"

analyzer="$here/analyzer/bin/Release/net10.0/GnhBenchAnalyzer.dll"
dotnet build "$here/analyzer/GnhBenchAnalyzer.csproj" -c Release -nologo -v quiet -clp:NoSummary > /dev/null

"${adb[@]}" get-state > /dev/null
echo "Installing $package"
"${adb[@]}" install -r "$apk" > /dev/null
activity=$("${adb[@]}" shell cmd package resolve-activity --brief \
    -a android.intent.action.MAIN -c android.intent.category.LAUNCHER "$package" | tr -d '\r' | tail -n 1)
if [[ "$activity" != "$package/"* ]]; then
    echo "Could not resolve the launcher activity: $activity" >&2
    exit 1
fi

# The app copies these into its replay directory at the start of every run.
bench_dir="/sdcard/Android/data/$package/files/bench"
"${adb[@]}" shell mkdir -p "$bench_dir"
"${adb[@]}" push "${replay_files[@]}" "$bench_dir/" > /dev/null
# adb creates the directory as shell with mode 2770, which the app cannot list
"${adb[@]}" shell chmod -R a+rwX "$bench_dir"

pids=()
stop_background() {
    for pid in ${pids[@]+"${pids[@]}"}; do
        kill "$pid" 2> /dev/null || true
    done
    for pid in ${pids[@]+"${pids[@]}"}; do
        wait "$pid" 2> /dev/null || true
    done
    pids=()
}

cleanup() {
    stop_background
    "${adb[@]}" shell am force-stop "$package" > /dev/null 2>&1 || true
    [[ "$apk_trace" == 1 ]] && "${adb[@]}" reverse --remove "tcp:$port" > /dev/null 2>&1 || true
}
trap cleanup EXIT

run_once() {
    local dir=$1 status=1 trace_pid="" trace_args=() started=$SECONDS
    mkdir -p "$dir"
    "${adb[@]}" shell am force-stop "$package"
    "${adb[@]}" shell getprop ro.product.model > "$dir/device.txt"
    "${adb[@]}" shell getprop ro.build.fingerprint >> "$dir/device.txt"
    "${adb[@]}" shell dumpsys battery > "$dir/battery-before.txt"
    "${adb[@]}" shell dumpsys thermalservice > "$dir/thermal-before.txt"
    "${adb[@]}" logcat -c

    "${adb[@]}" logcat -v threadtime > "$dir/logcat.txt" &
    pids+=($!)

    if [[ "$apk_trace" == 1 ]]; then
        # dsrouter listens for the device runtime on host port+1; adb reverse maps the device's port to it.
        "${adb[@]}" reverse "tcp:$port" "tcp:$((port + 1))" > /dev/null
        "$DOTNET_DSROUTER" android > "$dir/dsrouter.log" 2>&1 &
        local router=$!
        pids+=($router)
        sleep 2
        # The app emits GnhBench/PhaseMarker name=finished once done, which stops and finalizes the trace.
        trace_args=(collect -p "$router" -o "$dir/trace.nettrace" --providers "$TRACE_PROVIDERS"
            --buffering-mode "$TRACE_BUFFERING" --rundown false
            --stopping-event-provider-name GnhBench --stopping-event-event-name PhaseMarker
            --stopping-event-payload-filter name:finished)
    fi

    # The app shows itself over the lock screen; this only wakes the display.
    "${adb[@]}" shell input keyevent KEYCODE_WAKEUP
    "${adb[@]}" shell am start -n "$activity" --ez run-replay-benchmark true --es replay "$REPLAY" \
        --ei benchmark-seconds "$MEASURE_SECONDS" --ei warmup-seconds "$WARMUP_SECONDS" \
        --ez use-surface-view "$use_surface_view" > /dev/null

    if [[ "$apk_trace" == 1 ]]; then
        "$DOTNET_TRACE" "${trace_args[@]}" < /dev/null > "$dir/dotnet-trace.log" 2>&1 &
        trace_pid=$!
        pids+=($trace_pid)
    fi

    # Startup unpacks the game data on the first launch after installation, which can take a while.
    local deadline=$((SECONDS + MEASURE_SECONDS + WARMUP_SECONDS + 420))
    local result=""
    while (( SECONDS < deadline )); do
        result=$(sed -n 's/.*GNHBENCH *: RESULT //p' "$dir/logcat.txt" | tr -d '\r' | head -n 1)
        [[ -n "$result" ]] && break
        if (( SECONDS - started > 30 )) && ! "${adb[@]}" shell pidof "$package" > /dev/null; then
            result="FAIL: process exited"
            break
        fi
        sleep 2
    done
    echo "${result:-FAIL: timed out}" > "$dir/result.txt"
    [[ "$result" == PASS ]] && status=0

    if [[ -n "$trace_pid" ]]; then
        local trace_deadline=$((SECONDS + 60))
        while kill -0 "$trace_pid" 2> /dev/null && (( SECONDS < trace_deadline )); do
            sleep 1
        done
        if kill -0 "$trace_pid" 2> /dev/null; then
            echo "dotnet-trace did not stop on the finished marker; the trace may be incomplete." | tee -a "$dir/result.txt" >&2
            status=1
        fi
    fi

    "${adb[@]}" shell dumpsys battery > "$dir/battery-after.txt"
    "${adb[@]}" shell dumpsys thermalservice > "$dir/thermal-after.txt"
    sleep 1
    "${adb[@]}" shell am force-stop "$package"
    stop_background
    [[ "$apk_trace" == 1 ]] && "${adb[@]}" reverse --remove "tcp:$port" > /dev/null 2>&1 || true

    local analyze=(--logcat "$dir/logcat.txt" --out "$dir")
    [[ -f "$dir/trace.nettrace" ]] && analyze+=(--trace "$dir/trace.nettrace")
    dotnet "$analyzer" "${analyze[@]}" || status=1
    return $status
}

failed=0
for ((run = 1; run <= RUNS; run++)); do
    echo "=== Run $run/$RUNS -> $results/run-$run"
    run_once "$results/run-$run" || failed=1
    if (( run < RUNS )); then
        sleep "$COOLDOWN_SECONDS"
    fi
done

echo "Results: $results"
exit $failed
