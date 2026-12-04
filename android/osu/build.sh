#!/usr/bin/env bash
# Builds the osu! Android benchmark APK into artifacts/apk, using local dotnet/android and/or dotnet/runtime builds
# when ANDROID_REPO / RUNTIME_PACKAGES are set (see config.sh).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -f "$here/config.local.sh" ]] && source "$here/config.local.sh"
source "$here/config.sh"

osu="$here/osu"
project="$osu/osu.Game.Tests.Android/osu.Game.Tests.Android.csproj"
out="$here/artifacts/apk"

if [[ ! -f "$project" ]]; then
    echo "Missing $project; run: git submodule update --init $here/osu" >&2
    exit 1
fi

if [[ -n "$ANDROID_REPO" ]]; then
    dotnet=("$ANDROID_REPO/dotnet-local.sh")
    if [[ ! -x "$ANDROID_REPO/dotnet-local.sh" ]]; then
        echo "ANDROID_REPO=$ANDROID_REPO does not contain dotnet-local.sh" >&2
        exit 1
    fi
else
    dotnet=(dotnet)
fi

# global.json in the submodule rolls forward to the newest (including prerelease) SDK available to this dotnet.
sdk_version=$(cd "$osu" && "${dotnet[@]}" --version)
sdk_major=${sdk_version%%.*}
tfm=${TARGET_FRAMEWORK:-net${sdk_major}.0-android}
tfm_major=${tfm#net}
tfm_major=${tfm_major%%.*}

case "$RUNTIME" in
    coreclr) ;;
    mono)
        # Mono GC data comes from its logcat GC log; EventPipe tracing is CoreCLR-only in this harness.
        TRACE=0
        if [[ -n "$RUNTIME_PACKAGES" ]]; then
            echo "RUNTIME_PACKAGES is only supported with RUNTIME=coreclr." >&2
            exit 1
        fi
        ;;
    *) echo "RUNTIME must be coreclr or mono, got '$RUNTIME'." >&2; exit 1 ;;
esac

props=(
    -c "$CONFIGURATION"
    -p:AndroidTestTargetFramework="$tfm"
    -p:AndroidSdkDirectory="$ANDROID_SDK_DIRECTORY"
    -p:JavaSdkDirectory="$JAVA_SDK_DIRECTORY"
    # Same EventSource/metrics trimming settings with and without tracing, so the two APKs only differ in the port.
    -p:EventSourceSupport=true
    -p:MetricsSupport=true
)
# The .NET 11 SDK rejects Mono for mobile unless this (internal) check is disabled.
[[ "$RUNTIME" == mono ]] && props+=(-p:UseMonoRuntime=true -p:_DisableCheckForUnsupportedMonoMobileRuntime=true)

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
    packs=()
    for f in "$RUNTIME_PACKAGES"/Microsoft.NETCore.App.Runtime.android-arm64.*.nupkg; do
        [[ -e "$f" && "$f" != *.symbols.nupkg ]] && packs+=("$f")
    done
    if (( ${#packs[@]} != 1 )); then
        echo "Expected exactly one Microsoft.NETCore.App.Runtime.android-arm64.*.nupkg in $RUNTIME_PACKAGES, found ${#packs[@]}." >&2
        exit 1
    fi
    runtime_pack_version=$(basename "${packs[0]}" .nupkg)
    runtime_pack_version=${runtime_pack_version#Microsoft.NETCore.App.Runtime.android-arm64.}
    if [[ "${runtime_pack_version%%.*}" != "$tfm_major" ]]; then
        echo "Runtime pack $runtime_pack_version does not match target framework $tfm (SDK $sdk_version)." >&2
        echo "Set ANDROID_REPO to an SDK of the same major version, or TARGET_FRAMEWORK explicitly." >&2
        exit 1
    fi

    # Local builds reuse versions such as 12.0.0-dev, so never trust a cached copy.
    rm -rf "${NUGET_PACKAGES:-$HOME/.nuget/packages}/microsoft.netcore.app.runtime.android-arm64/$runtime_pack_version"
    props+=(
        -p:CustomAfterMicrosoftCommonTargets="$here/msbuild/LocalRuntimePack.targets"
        -p:OsuBenchRuntimePackVersion="$runtime_pack_version"
    )
fi

# Local dotnet/android SDKs pin a runtime pack that is often only published on the
# matching dotnet<major> feed, which osu's NuGet sources don't include.
extra_sources=()
[[ -n "$RUNTIME_PACKAGES" ]] && extra_sources+=("$RUNTIME_PACKAGES")
[[ -n "$ANDROID_REPO" ]] && extra_sources+=("https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${sdk_version%%.*}/nuget/v3/index.json")
if ((${#extra_sources[@]})); then
    joined=$(printf '%s%%3B' "${extra_sources[@]}")
    props+=("-p:RestoreAdditionalProjectSources=${joined%\%3B}")
fi

# Switching SDK, runtime pack or diagnostics settings must not reuse the previous APK's intermediate state.
stamp="sdk=$sdk_version tfm=$tfm android=${ANDROID_REPO} runtime=${RUNTIME_PACKAGES}@${runtime_pack_version} trace=$TRACE config=$CONFIGURATION runtime_flavor=$RUNTIME"
stamp_file="$osu/osu.Game.Tests.Android/obj/osubench.stamp"
if [[ ! -f "$stamp_file" || "$(cat "$stamp_file")" != "$stamp" ]]; then
    echo "Build configuration changed; cleaning osu.Game.Tests.Android bin/obj."
    rm -rf "$osu/osu.Game.Tests.Android/bin" "$osu/osu.Game.Tests.Android/obj"
fi

mkdir -p "$here/artifacts"
echo "Building $RUNTIME with SDK $sdk_version, $tfm, runtime pack ${runtime_pack_version:-stock}, trace=$TRACE"
(cd "$osu" && "${dotnet[@]}" build "$project" "${props[@]}" -nologo -clp:NoSummary -bl:"$here/artifacts/build.binlog")
mkdir -p "$(dirname "$stamp_file")"
echo "$stamp" > "$stamp_file"

apk="$osu/osu.Game.Tests.Android/bin/$CONFIGURATION/$tfm/osu.Game.Tests.Android-Signed.apk"
rm -rf "$out"
mkdir -p "$out"
cp "$apk" "$out/"

resolved_pack=$(grep -o 'microsoft.netcore.app.runtime.\(mono.\)\{0,1\}android-arm64/[^/]*' "$osu/osu.Game.Tests.Android/obj/project.nuget.cache" | head -n 1 | cut -d/ -f2 || true)
commit_of() { [[ -n "$1" ]] && git -C "$1" rev-parse --short HEAD 2>/dev/null || echo ""; }

{
    echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "sdk=$sdk_version"
    echo "target_framework=$tfm"
    echo "configuration=$CONFIGURATION"
    echo "runtime=$RUNTIME"
    echo "trace=$TRACE"
    echo "diagnostic_port=$DIAGNOSTIC_PORT"
    echo "osu_commit=$(commit_of "$osu")"
    echo "android_repo=$ANDROID_REPO"
    echo "android_repo_commit=$(commit_of "$ANDROID_REPO")"
    echo "runtime_packages=$RUNTIME_PACKAGES"
    echo "runtime_packages_commit=$(commit_of "$RUNTIME_PACKAGES")"
    echo "runtime_pack_requested=${runtime_pack_version:-stock}"
    echo "runtime_pack_resolved=$resolved_pack"
    runtime_lib=libcoreclr.so
    [[ "$RUNTIME" == mono ]] && runtime_lib=libmonosgen-2.0.so
    echo "${runtime_lib%%.so}_sha256=$(unzip -p "$out/osu.Game.Tests.Android-Signed.apk" "lib/arm64-v8a/$runtime_lib" | shasum -a 256 | cut -d' ' -f1)"
} > "$out/build-info.txt"

lower() { tr '[:upper:]' '[:lower:]' <<< "$1"; }
if [[ -n "$runtime_pack_version" && "$(lower "$resolved_pack")" != "$(lower "$runtime_pack_version")" ]]; then
    echo "Build resolved $resolved_pack instead of local runtime pack $runtime_pack_version." >&2
    exit 1
fi

cat "$out/build-info.txt"
echo "APK: $out/osu.Game.Tests.Android-Signed.apk"
