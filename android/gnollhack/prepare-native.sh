#!/usr/bin/env bash
# Produces, on macOS or Linux, everything the GnollHack Android APK needs that the upstream
# Windows + WSL build normally provides:
#   - the mobile data pipeline (makedefs, levcomp, dgncomp, dlb built for the host) -> nhdat
#   - libgnollhackdroid.so for arm64-v8a, cross-compiled with the Android NDK
#   - tilesets and FMOD sound banks downloaded from their GitHub releases
#   - an empty ghsecrets.sjson
# All outputs are gitignored in the GnollHack submodule. Steps are skipped when their outputs
# are up to date; FORCE_NATIVE=1 redoes everything.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$SCRIPT_DIR/config.local.sh" ]] && source "$SCRIPT_DIR/config.local.sh"
source "$SCRIPT_DIR/config.sh"

GH="$GNOLLHACK_REPO"
MAUI="$GH/win/win32/xpl/GnollHackM"
DROID_GNH="$MAUI/Platforms/Android/gnh"
DROID_LIBS="$MAUI/Platforms/Android/libs/arm64-v8a"
DROID_TILESET="$MAUI/Platforms/Android/tileset"
DROID_BANKS="$MAUI/Platforms/Android/banks"
WORK="$SCRIPT_DIR/artifacts/native"
TOOLS="$WORK/tools"
DOWNLOADS="$WORK/downloads"
mkdir -p "$TOOLS" "$DOWNLOADS" "$DROID_GNH" "$DROID_LIBS" "$DROID_TILESET" "$DROID_BANKS"

HOST_CC="${HOST_CC:-cc}"
TOOL_DEFINES=(-DGNH_MOBILE -DGNH_ANDROID -DUSE_TILES -DDLB -DLIB_GRAPHICS -DSAFEPROCS -DNOTTYGRAPHICS)
TOOL_INCLUDES=(-I"$GH/include" -I"$GH/win/win32/xpl/gnollhackdroid")
HOST_CFLAGS=(-O1 -w "${TOOL_DEFINES[@]}" "${TOOL_INCLUDES[@]}")

stamp_of()
{
    # Hash of the inputs a step depends on, used to skip up-to-date steps.
    (cd "$GH" && git rev-parse HEAD; cd "$GH" && git status --porcelain -- src include util sys dat win/win32/xpl/libshare win/win32/xpl/gnollhackdroid; echo "$*") | shasum -a 256 | cut -c1-16
}

up_to_date()
{
    local name="$1" stamp="$2"
    [[ "${FORCE_NATIVE:-0}" != "1" && -f "$WORK/$name.stamp" && "$(cat "$WORK/$name.stamp")" == "$stamp" ]]
}

host_tool()
{
    local out="$1"; shift
    echo "  cc $out"
    "$HOST_CC" "${HOST_CFLAGS[@]}" -o "$TOOLS/$out" "$@"
}

# ---------------------------------------------------------------------------
# 1. Host data tools and the mobile data pipeline
# ---------------------------------------------------------------------------
data_stamp="$(stamp_of data "$HOST_CC")"
if up_to_date data "$data_stamp" && [[ -f "$DROID_GNH/nhdat" ]]; then
    echo "data: up to date"
else
    echo "data: building host tools"
    host_tool makedefs "$GH/src/animdef.c" "$GH/util/makedefs.c" "$GH/src/monst.c" "$GH/src/objects.c"
    (
        cd "$GH/util"
        for f in -v -o -p -z; do "$TOOLS/makedefs" $f; done
        cd "$GH/dat"
        for f in -d -r -q -h -s -a -e; do "$TOOLS/makedefs" $f; done
    )
    host_tool levcomp "$GH/src/alloc.c" "$GH/src/decl.c" "$GH/src/drawing.c" "$GH/sys/share/lev_lex.c" \
        "$GH/util/lev_main.c" "$GH/sys/share/lev_yacc.c" "$GH/src/monst.c" "$GH/src/objects.c" "$GH/util/panic.c"
    host_tool dgncomp "$GH/src/alloc.c" "$GH/sys/share/dgn_lex.c" "$GH/util/dgn_main.c" "$GH/sys/share/dgn_yacc.c" \
        "$GH/util/panic.c"
    host_tool dlb "$GH/src/alloc.c" "$GH/src/dlb.c" "$GH/util/dlb_main.c" "$GH/util/panic.c"

    echo "data: compiling levels and packing nhdat"
    (
        cd "$GH/dat"
        "$TOOLS/levcomp" ./*.des
        "$TOOLS/dgncomp" dungeon.pdf
        # Same file list as the dlbdroid.vcxproj RemotePostBuildEvent.
        "$TOOLS/dlb" cf nhdat help hh cmdhelp keyhelp history opthelp wizhelp credits dungeon tribute dispater.lev \
            baalz.lev bigrm-*.lev bovine?.lev quantum?.lev castle.lev fakewiz?.lev jubilex.lev knox.lev medusa-?.lev \
            minend-?.lev minefill.lev minetn-?.lev minotaur.lev modron?.lev oracle.lev orcus.lev sanctum.lev \
            soko?-?.lev tarrasque.lev tower?.lev treasure1.lev valley.lev wizard?.lev yeenaghu.lev mainfill.lev \
            hellfill.lev astral.lev air.lev earth.lev fire.lev water.lev ???-goal.lev ???-fil?.lev ???-loca.lev \
            ???-strt.lev bogusmon data engrave epitaph oracles options quest.dat rumors
    )
    cp "$GH/dat/nhdat" "$GH/dat/xcredits" "$GH/dat/license" "$GH/dat/symbols" "$DROID_GNH/"
    cp "$GH/win/win32/xpl/libshare/defaults.gnh" "$GH/win/win32/xpl/libshare/sysconf" "$DROID_GNH/"
    echo "$data_stamp" > "$WORK/data.stamp"
fi

# ---------------------------------------------------------------------------
# 2. libgnollhackdroid.so (arm64-v8a)
# ---------------------------------------------------------------------------
case "$(uname -s)" in
    Darwin) NDK_HOST=darwin-x86_64 ;;
    *) NDK_HOST=linux-x86_64 ;;
esac
NDK_CC="$ANDROID_NDK_DIRECTORY/toolchains/llvm/prebuilt/$NDK_HOST/bin/clang"
[[ -x "$NDK_CC" ]] || { echo "NDK clang not found at $NDK_CC (set ANDROID_NDK_DIRECTORY)" >&2; exit 1; }
NDK_TARGET="aarch64-linux-android${ANDROID_NATIVE_API_LEVEL}"

lib_stamp="$(stamp_of lib "$NDK_CC" "$NDK_TARGET" "$data_stamp")"
if up_to_date lib "$lib_stamp" && [[ -f "$DROID_LIBS/libgnollhackdroid.so" ]]; then
    echo "engine: up to date"
else
    echo "engine: compiling libgnollhackdroid.so ($NDK_TARGET)"
    # Source list and defines from win/win32/vs/gnollhackdroid.vcxproj (Release).
    engine_sources=()
    while IFS= read -r src; do
        src="${src//\$(SrcDir)/$GH/src/}"
        src="${src//\$(SysShareDir)/$GH/sys/share/}"
        src="${src//\$(WinShareDir)/$GH/win/share/}"
        src="${src//\$(LibShareDir)/$GH/win/win32/xpl/libshare/}"
        src="${src//\$(LibDroidDir)/$GH/win/win32/xpl/gnollhackdroid/}"
        engine_sources+=("$src")
    done < <(grep -oE '<ClCompile Include="[^"]+"' "$GH/win/win32/vs/gnollhackdroid.vcxproj" | sed 's/<ClCompile Include="//;s/"$//')

    # makedefs -v writes date_unix.h into include/; the engine looks for it next to the droid sources too.
    [[ -f "$GH/include/date_unix.h" ]] && mv -f "$GH/include/date_unix.h" "$GH/win/win32/xpl/gnollhackdroid/"

    objdir="$WORK/obj-arm64"
    rm -rf "$objdir"; mkdir -p "$objdir"
    ENGINE_CFLAGS=(--target="$NDK_TARGET" -O2 -g -fPIC -w
        -DGNH_MOBILE -DGNH_ANDROID -DUSE_TILES -DDLB -DLIB_GRAPHICS -DSAFEPROCS -DNOTTYGRAPHICS
        -DGNOLLHACK_MAIN_PROGRAM -DEXIT_THREAD_ON_EXIT -DDUMPLOG -DDUMPHTML -UWIN32 -USUSPEND
        -I"$GH/win/win32/xpl/gnollhackdroid" -I"$GH/include" -I"$GH/win/win32/xpl/libshare"
        -include "$GH/win/win32/xpl/gnollhackdroid/pch.h")
    jobs="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
    printf '%s\n' "${engine_sources[@]}" | xargs -P "$jobs" -I{} bash -c \
        'o="$0/$(basename "$1" .c).o"; "$2" "${@:3}" -c "$1" -o "$o" || { echo "FAILED: $1" >&2; exit 255; }' \
        "$objdir" {} "$NDK_CC" "${ENGINE_CFLAGS[@]}"
    "$NDK_CC" --target="$NDK_TARGET" -shared -o "$DROID_LIBS/libgnollhackdroid.so" "$objdir"/*.o \
        -lm -lc -llog -Wl,-z,max-page-size=16384 -Wl,-soname,libgnollhackdroid.so
    echo "$lib_stamp" > "$WORK/lib.stamp"
fi

# ---------------------------------------------------------------------------
# 3. Tilesets and sound banks
# ---------------------------------------------------------------------------
download()
{
    local url="$1" out="$2"
    [[ -f "$out" ]] || { echo "  downloading $url"; curl -fsSL --retry 3 -o "$out.tmp" "$url"; mv "$out.tmp" "$out"; }
}

for t in gnollhack_64x96_transparent_32bits gnollhack_64x96_transparent_32bits-2 gnollhack_64x96_transparent_32bits-3; do
    download "https://github.com/hyvanmielenpelit/GnollHackTileSet/releases/download/$TILESET_RELEASE/$t.png" \
        "$DOWNLOADS/$TILESET_RELEASE-$t.png"
    cp "$DOWNLOADS/$TILESET_RELEASE-$t.png" "$DROID_TILESET/$t.ghpng"
done

bank_zip="$DOWNLOADS/$(basename "$SOUNDBANK_URL")"
download "$SOUNDBANK_URL" "$bank_zip"
bank_dir="$DOWNLOADS/banks-$(basename "$SOUNDBANK_URL" .zip)"
if [[ ! -d "$bank_dir" ]]; then
    mkdir -p "$bank_dir.tmp"
    unzip -q -o "$bank_zip" -d "$bank_dir.tmp"
    mv "$bank_dir.tmp" "$bank_dir"
fi
for b in Master Master.strings Auxiliary Intro Music Preliminary; do
    src="$(find "$bank_dir" -path "*Mobile*" -name "$b.bank" | head -1)"
    [[ -n "$src" ]] || { echo "Mobile/$b.bank not found in $bank_zip" >&2; exit 1; }
    cp "$src" "$DROID_BANKS/$b.bank"
done

# ---------------------------------------------------------------------------
# 4. Secrets file (empty values are fine for a local build)
# ---------------------------------------------------------------------------
for d in "$MAUI/Assets" "$GH/win/win32/xpl/GnollHackX/GnollHackX/Assets"; do
    if [[ ! -f "$d/ghsecrets.sjson" ]]; then
        mkdir -p "$d"
        cat > "$d/ghsecrets.sjson" <<'EOF'
{
   "EncodedDefaultXlogRegisterationAddress": "",
   "EncodedDefaultXlogPostAddress": "",
   "EncodedDefaultXlogAntiForgeryToken": "",
   "EncodedDefaultSentryDSN": ""
}
EOF
    fi
done

echo "native inputs ready"
