#!/bin/bash
# =============================================================================
# ESF-Decomp server game library builder (Phase 1 "hybrid" build).
#
# Compiles the recovered ESF server code (src/server + src/bot) against a
# patched copy of Valve's Half-Life SDK and links a loadable game library:
#
#   win32    -> hl.dll      (MinGW-w64 i686; run on Linux CI or in MSYS2 MinGW32)
#   linux32  -> hl_i386.so  (g++ -m32; needs gcc-multilib / g++-multilib)
#
# Usage — from the root of your ESF-Decomp checkout:
#     HLSDK=/path/to/halflife ./esf-build/build_game.sh win32
#
# Env overrides:
#   HLSDK   Half-Life SDK clone      (default: <repo>/../hlsdk)
#   BUILD   staged SDK headers dir   (default: /tmp/esf_build_sdk)
#   OBJDIR  object output dir        (default: /tmp/esf_build_obj)
#   OUTDIR  library output dir      (default: <repo>/esf-build/out)
#   CXX     compiler                 (default: i686-w64-mingw32-g++ / g++)
#   M32     32-bit flag for linux32  (default: -m32;  M32=  for a 64-bit
#                                     syntax-only smoke test — output NOT loadable)
#   OPT     optimization             (default: -O2)
#
# Header staging is delegated to the project's own tools/syntax_check.sh,
# which injects the ESF-specific fields into the SDK headers. Compiling
# here requires only python3 in addition to the compiler.
# =============================================================================
set -uo pipefail

TARGET=${1:-win32}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HLSDK=${HLSDK:-$(cd "$ROOT/.." && pwd)/hlsdk}
BUILD=${BUILD:-/tmp/esf_build_sdk}
OBJDIR=${OBJDIR:-/tmp/esf_build_obj}
OUTDIR=${OUTDIR:-$ROOT/esf-build/out}
OPT=${OPT:--O2}

[ -d "$HLSDK" ] || { echo "ERROR: Half-Life SDK clone not found at '$HLSDK'"; echo "       git clone --depth 1 https://github.com/ValveSoftware/halflife.git <path> and set HLSDK=<path>"; exit 1; }
command -v python3 >/dev/null || { echo "ERROR: python3 required for SDK header staging"; exit 1; }
mkdir -p "$OUTDIR"

# --- 1) Stage the patched HL SDK headers (the project's own tooling) -------
if [ ! -d "$BUILD/dlls" ]; then
  echo "== staging patched HL SDK headers -> $BUILD"
  ( cd "$ROOT" && HLSDK="$HLSDK" BUILD="$BUILD" OBJ_DIR= bash tools/syntax_check.sh ) || exit 1
fi

# --- 2) Pick compiler + flags ------------------------------------------------
INC="-I $ROOT/include -I $BUILD/dlls -I $BUILD/engine -I $BUILD/common -I $BUILD/pm_shared -I $BUILD/public -I $HLSDK/game_shared"

case "$TARGET" in
  win32)
    CXX=${CXX:-i686-w64-mingw32-g++}
    CFLAGS="$OPT -c -fpermissive -w -std=gnu++11"
    OUT="$OUTDIR/hl.dll"
    LINKFLAGS="-shared -static-libgcc -static-libstdc++ -Wl,--export-all-symbols"
    ;;
  linux32)
    CXX=${CXX:-g++}
    M32=${M32--m32}
    CFLAGS="$M32 -fPIC $OPT -c -fpermissive -w -std=gnu++11 -DLINUX -D_LINUX -Dstricmp=strcasecmp -Dstrnicmp=strncasecmp"
    OUT="$OUTDIR/hl_i386.so"
    LINKFLAGS="$M32 -shared"
    ;;
  *)
    echo "ERROR: unknown target '$TARGET' (use win32 or linux32)"; exit 1 ;;
esac

command -v "$CXX" >/dev/null || { echo "ERROR: compiler '$CXX' not found (win32 needs mingw-w64 i686: 'apt install mingw-w64' or MSYS2 'mingw-w64-i686-gcc')"; exit 1; }
[ -z "${M32:-}" ] && [ "$TARGET" = linux32 ] && echo "NOTE: 64-bit smoke-test mode (M32 empty) — output will NOT load in the game."

# --- 3) Compile every recovered source ---------------------------------------
rm -rf "$OBJDIR"; mkdir -p "$OBJDIR"
FILES=$(find "$ROOT/src" -name '*.cpp' | grep -v 'sdk/mpstubb.cpp' | sort)
NFILES=$(echo "$FILES" | wc -l)
echo "== compiling $NFILES files with $CXX"
FAIL=0; DONE=0
while IFS= read -r f; do
  o="$OBJDIR/$(echo "${f#$ROOT/}" | tr '/' '_').o"
  if LC_ALL=C "$CXX" $CFLAGS $INC "$f" -o "$o" 2> "$OBJDIR/.err"; then
    DONE=$((DONE+1))
  else
    echo "FAILED: $f"
    grep -E 'error' "$OBJDIR/.err" | head -5
    FAIL=$((FAIL+1))
  fi
done < <(echo "$FILES")
[ $FAIL -eq 0 ] || { echo "ERROR: $FAIL of $NFILES files failed to compile"; exit 1; }
echo "== compiled $DONE/$NFILES objects"

# --- 4) Link ------------------------------------------------------------------
echo "== linking $OUT"
"$CXX" $LINKFLAGS -o "$OUT" "$OBJDIR"/*.o || { echo "ERROR: link failed"; exit 1; }

# --- 5) Engine-interface sanity check ---------------------------------------
NMCMD=$(command -v i686-w64-mingw32-nm || command -v nm)
nm "$OUT" > "$OUTDIR/.syms" 2>/dev/null || nm -D "$OUT" > "$OUTDIR/.syms" 2>/dev/null
echo "== engine entry points (engine resolves these by name at load):"
MISSING=""
for sym in GetEntityAPI GetEntityAPI2 GiveFnptrsToDll player worldspawn weapon_kamehameha env_explosion func_door; do
  if grep -qE "(T|D) $sym\$" "$OUTDIR/.syms"; then
    echo "   OK   $sym"
  else
    echo "   MISS $sym"
    MISSING="$MISSING $sym"
  fi
done
NSYMS=$(grep -cE ' (T|D|B|R) ' "$OUTDIR/.syms")
echo "== $OUT  ($(du -h "$OUT" | cut -f1), $NSYMS symbols)"
if [ -n "$MISSING" ]; then
  echo "WARNING: engine-visible symbols missing:$MISSING"
  echo "         The engine creates entities by calling exports named after entity"
  echo "         classes; a missing name means that entity will fail to spawn."
  exit 2
fi
echo "== done."
