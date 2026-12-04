#!/usr/bin/env bash
# Builds the GnollHack Android benchmark APK into artifacts/apk: native engine and assets first (prepare-native.sh),
# then the .NET MAUI app, using local dotnet/android and/or dotnet/runtime builds when ANDROID_REPO / RUNTIME_PACKAGES
# are set (see config.sh).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -f "$here/config.local.sh" ]] && source "$here/config.local.sh"
source "$here/config.sh"

app_dir="$GNOLLHACK_REPO/win/win32/xpl/GnollHackM"
project="$app_dir/GnollHackM.csproj"
out="$here/artifacts/apk"
tfm=net11.0-android

if [[ ! -f "$project" ]]; then
    echo "Missing $project; run: git submodule update --init $here/GnollHack" >&2
    exit 1
fi

case "$RUNTIME:$NURSERY" in
    coreclr:default) package=com.soundmindentertainment.gnollhack.gcbenchmark ;;
    coreclr:app | mono:app) package=com.soundmindentertainment.gnollhack ;;
    mono:default)
        echo "NURSERY=default is CoreCLR only (GnhGcBenchmark); use NURSERY=app with RUNTIME=mono." >&2
        exit 2 ;;
    *)
        echo "RUNTIME must be coreclr or mono and NURSERY default or app." >&2
        exit 2 ;;
esac

"$here/prepare-native.sh"

if [[ -n "$ANDROID_REPO" ]]; then
    dotnet=("$ANDROID_REPO/dotnet-local.sh")
    if [[ ! -x "$ANDROID_REPO/dotnet-local.sh" ]]; then
        echo "ANDROID_REPO=$ANDROID_REPO does not contain dotnet-local.sh" >&2
        exit 1
    fi
else
    dotnet=(dotnet)
fi
sdk_version=$(cd "$app_dir" && "${dotnet[@]}" --version)

props=(
    -f "$tfm"
    -c "$CONFIGURATION"
    -p:RuntimeIdentifiers=android-arm64
    -p:AndroidPackageFormat=apk
    -p:AndroidSdkDirectory="$ANDROID_SDK_DIRECTORY"
    -p:JavaSdkDirectory="$JAVA_SDK_DIRECTORY"
    -p:GnhSentryUpload=false
    # Same EventSource/metrics trimming settings with and without tracing, so the two APKs only differ in the port.
    -p:EventSourceSupport=true
    -p:MetricsSupport=true
)
[[ "$NURSERY" == default ]] && props+=(-p:GnhGcBenchmark=true)
[[ "$RUNTIME" == mono ]] && props+=(-p:UseMonoRuntime=true)

if [[ "$TRACE" == 1 ]]; then
    props+=(
        -p:EnableDiagnostics=true
        -p:DiagnosticAddress=127.0.0.1
        -p:DiagnosticPort="$DIAGNOSTIC_PORT"
        -p:DiagnosticListenMode=connect
        -p:DiagnosticSuspend=true
    )
fi

runtime_pack_version=""
if [[ -n "$RUNTIME_PACKAGES" ]]; then
    if [[ "$RUNTIME" != coreclr ]]; then
        echo "RUNTIME_PACKAGES supports only RUNTIME=coreclr." >&2
        exit 2
    fi
    pack_name=Microsoft.NETCore.App.Runtime.android-arm64
    packs=()
    for f in "$RUNTIME_PACKAGES"/$pack_name.*.nupkg; do
        [[ -e "$f" && "$f" != *.symbols.nupkg ]] && packs+=("$f")
    done
    if (( ${#packs[@]} != 1 )); then
        echo "Expected exactly one $pack_name.*.nupkg in $RUNTIME_PACKAGES, found ${#packs[@]}." >&2
        exit 1
    fi
    runtime_pack_version=$(basename "${packs[0]}" .nupkg)
    runtime_pack_version=${runtime_pack_version#$pack_name.}
    if [[ "${runtime_pack_version%%.*}" != 11 ]]; then
        echo "Runtime pack $runtime_pack_version does not match target framework $tfm." >&2
        exit 1
    fi

    # Local builds reuse versions such as 11.0.0-dev, so never trust a cached copy.
    rm -rf "${NUGET_PACKAGES:-$HOME/.nuget/packages}/microsoft.netcore.app.runtime.android-arm64/$runtime_pack_version"
    props+=(
        -p:CustomAfterMicrosoftCommonTargets="$here/msbuild/LocalRuntimePack.targets"
        -p:GnhBenchRuntimePackVersion="$runtime_pack_version"
        -p:RestoreAdditionalProjectSources="$RUNTIME_PACKAGES"
    )
fi

# GnhGcBenchmark builds into bin/GcBenchmark and obj/GcBenchmark; the normal build into bin and obj.
if [[ "$NURSERY" == default ]]; then
    bin_dir="$app_dir/bin/GcBenchmark/$CONFIGURATION/$tfm"
    obj_dir="$app_dir/obj/GcBenchmark"
else
    bin_dir="$app_dir/bin/$CONFIGURATION/$tfm"
    obj_dir="$app_dir/obj"
fi

# Switching SDK, runtime, runtime pack or diagnostics settings must not reuse the previous APK's intermediate state.
stamp="sdk=$sdk_version android=${ANDROID_REPO} runtime=$RUNTIME packs=${RUNTIME_PACKAGES}@${runtime_pack_version} nursery=$NURSERY trace=$TRACE config=$CONFIGURATION"
stamp_file="$obj_dir/gnhbench.stamp"
if [[ ! -f "$stamp_file" || "$(cat "$stamp_file")" != "$stamp" ]]; then
    echo "Build configuration changed; cleaning $bin_dir and $obj_dir."
    rm -rf "$bin_dir" "$obj_dir"
fi

mkdir -p "$here/artifacts"
echo "Building $package with SDK $sdk_version, $RUNTIME, runtime pack ${runtime_pack_version:-stock}, nursery=$NURSERY, trace=$TRACE"
(cd "$app_dir" && "${dotnet[@]}" build "$project" "${props[@]}" -nologo -clp:NoSummary -bl:"$here/artifacts/build.binlog")
mkdir -p "$obj_dir"
echo "$stamp" > "$stamp_file"

apk="$bin_dir/$package-Signed.apk"
rm -rf "$out"
mkdir -p "$out"
cp "$apk" "$out/gnollhack-bench.apk"

runtime_lib=libcoreclr.so
[[ "$RUNTIME" == mono ]] && runtime_lib=libmonosgen-2.0.so
resolved_pack=$(grep -o 'microsoft.netcore.app.runtime[a-z.]*android-arm64/[^/"]*' "$obj_dir"/project.nuget.cache 2> /dev/null | head -n 1 | cut -d/ -f2 || true)
commit_of() { [[ -n "$1" ]] && git -C "$1" rev-parse --short HEAD 2>/dev/null || echo ""; }

{
    echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "package=$package"
    echo "sdk=$sdk_version"
    echo "target_framework=$tfm"
    echo "configuration=$CONFIGURATION"
    echo "runtime=$RUNTIME"
    echo "nursery=$NURSERY"
    echo "trace=$TRACE"
    echo "diagnostic_port=$DIAGNOSTIC_PORT"
    echo "gnollhack_commit=$(commit_of "$GNOLLHACK_REPO")"
    echo "android_repo=$ANDROID_REPO"
    echo "android_repo_commit=$(commit_of "$ANDROID_REPO")"
    echo "runtime_packages=$RUNTIME_PACKAGES"
    echo "runtime_packages_commit=$(commit_of "$RUNTIME_PACKAGES")"
    echo "runtime_pack_requested=${runtime_pack_version:-stock}"
    echo "runtime_pack_resolved=$resolved_pack"
    echo "runtime_lib_sha256=$(unzip -p "$out/gnollhack-bench.apk" "lib/arm64-v8a/$runtime_lib" | shasum -a 256 | cut -d' ' -f1)"
} > "$out/build-info.txt"
echo "APK: $out/gnollhack-bench.apk"
