#!/usr/bin/env bash
# build-addon.sh - assemble the script.retroarch.libreelec Kodi addon zip.
# Usage: build-addon.sh <version> [output_dir]
# Output: <output_dir>/script.retroarch.libreelec-<version>.zip
#
# Requires: bash, curl, sha256sum, tar, unsquashfs (squashfs-tools), python3 (for yaml),
#           qemu-aarch64-static (qemu-user-static) for resolving aarch64 lib deps via ldd.
set -euo pipefail

VERSION="${1:?usage: build-addon.sh <version> [output_dir]}"
OUT_DIR="${2:-$(pwd)/dist}"
ADDON_ID="script.retroarch.libreelec"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$(mktemp -d -t addonbuild.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "[build] repo=$REPO_ROOT version=$VERSION work=$WORK_DIR out=$OUT_DIR"

# Tools
need() { command -v "$1" >/dev/null 2>&1 || { echo "missing tool: $1" >&2; exit 1; }; }
need curl; need sha256sum; need tar; need unsquashfs; need python3; need zip
# aarch64 emulator: prefer the -static binary (CI/Docker friendly) but accept
# the dynamic build too, since Ubuntu's qemu-user ships only the latter.
if command -v qemu-aarch64-static >/dev/null 2>&1; then
    QEMU_AARCH64=qemu-aarch64-static
elif command -v qemu-aarch64 >/dev/null 2>&1; then
    QEMU_AARCH64=qemu-aarch64
else
    echo "missing tool: qemu-aarch64-static (or qemu-aarch64). install qemu-user-static." >&2
    exit 1
fi
echo "[build] qemu binary: $QEMU_AARCH64"

# Parse runtime.yaml with a tiny python helper (no PyYAML dependency).
python3 -c "
import re,sys,json
y = open('$REPO_ROOT/recipe/runtime.yaml').read()
# Trivial flat extractor for the keys we need.
def get(key, default=None):
    m = re.search(r'^\s*' + re.escape(key) + r':\s*(.+)$', y, re.M)
    return m.group(1).strip() if m else default
out = {
    'tar_url': get('tar_url'),
    'tar_sha256_url': get('tar_sha256_url'),
    'inner_tar_dir': get('inner_tar_dir'),
}
print(json.dumps(out))
" > "$WORK_DIR/recipe.json"

TAR_URL=$(python3 -c "import json;print(json.load(open('$WORK_DIR/recipe.json'))['tar_url'])")
TAR_SHA_URL=$(python3 -c "import json;print(json.load(open('$WORK_DIR/recipe.json'))['tar_sha256_url'])")
INNER_DIR=$(python3 -c "import json;print(json.load(open('$WORK_DIR/recipe.json'))['inner_tar_dir'])")

echo "[build] tar=$TAR_URL"
echo "[build] inner_tar_dir=$INNER_DIR"

# Download tar + sha256 sidecar.
TAR_FILE="$WORK_DIR/lakka.tar"
SHA_FILE="$WORK_DIR/lakka.sha256"
echo "[build] downloading sha256 sidecar..."
curl -fsSL "$TAR_SHA_URL" -o "$SHA_FILE"
EXPECTED_SHA=$(awk '{print $1}' "$SHA_FILE")
echo "[build] expected sha256: $EXPECTED_SHA"

# Optional local cache: set LAKKA_TAR_CACHE to a path to reuse a downloaded tar
# across rebuilds (sha256 is still verified).
if [ -n "${LAKKA_TAR_CACHE:-}" ] && [ -f "$LAKKA_TAR_CACHE" ]; then
    echo "[build] using cached tar: $LAKKA_TAR_CACHE"
    ln -sf "$LAKKA_TAR_CACHE" "$TAR_FILE"
else
    echo "[build] downloading lakka tar (~950MB)..."
    curl -fL --progress-bar "$TAR_URL" -o "$TAR_FILE"
    if [ -n "${LAKKA_TAR_CACHE:-}" ]; then
        mkdir -p "$(dirname "$LAKKA_TAR_CACHE")"
        cp -a "$TAR_FILE" "$LAKKA_TAR_CACHE"
        echo "[build] cached tar at $LAKKA_TAR_CACHE"
    fi
fi
ACTUAL_SHA=$(sha256sum "$TAR_FILE" | awk '{print $1}')
echo "[build] actual sha256:   $ACTUAL_SHA"
[ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || { echo "sha256 mismatch" >&2; exit 1; }

# Extract just target/SYSTEM (squashfs).
echo "[build] extracting target/SYSTEM..."
SYSTEM_PATH="$INNER_DIR/target/SYSTEM"
tar -xf "$TAR_FILE" -C "$WORK_DIR" "$SYSTEM_PATH"
SQFS="$WORK_DIR/$SYSTEM_PATH"
ls -la "$SQFS"

# Unsquashfs only the dirs we need (saves time).
ROOT="$WORK_DIR/root"
echo "[build] unsquashing required paths..."
unsquashfs -no-xattrs -d "$ROOT" "$SQFS" \
    usr/bin/retroarch \
    usr/lib \
    usr/lib/libretro \
    etc/retroarch-joypad-autoconfig \
    >/dev/null

# Sanity
[ -x "$ROOT/usr/bin/retroarch" ] || { echo "retroarch binary missing in squashfs" >&2; exit 1; }

# Stage runtime/ tree.
RUNTIME="$WORK_DIR/addon/runtime"
mkdir -p "$RUNTIME/bin" "$RUNTIME/lib" "$RUNTIME/cores" "$RUNTIME/etc/vulkan/icd.d" "$RUNTIME/config" "$RUNTIME/system"

cp -a "$ROOT/usr/bin/retroarch" "$RUNTIME/bin/retroarch"
chmod +x "$RUNTIME/bin/retroarch"

# Cores
echo "[build] copying cores..."
for core in mupen64plus_next; do
    src="$ROOT/usr/lib/libretro/${core}_libretro.so"
    [ -f "$src" ] || { echo "core missing: $src" >&2; exit 1; }
    cp -a "$src" "$RUNTIME/cores/"
    info_src="$ROOT/usr/lib/libretro/${core}_libretro.info"
    [ -f "$info_src" ] && cp -a "$info_src" "$RUNTIME/cores/"
done

# Whitelist-based lib copy: ldd the aarch64 binaries via qemu-user-static
# against the sysroot we just unsquashed, then copy only what is actually
# needed (plus transitive deps and dlopen-loaded plugins).
echo "[build] resolving aarch64 lib deps via qemu-aarch64-static..."
SYSROOT="$ROOT"
LIBDIR="$SYSROOT/usr/lib"

# Always-needed dlopen plugins (ldd won't see these because retroarch dlopens them).
DLOPEN_EXTRA=(
    "$LIBDIR/libvulkan_broadcom.so"
    "$LIBDIR/libvulkan.so.1"
    "$LIBDIR/gbm/dri_gbm.so"
)
# Any other gbm/dri/vulkan plugin files present.
for p in "$LIBDIR"/gbm/*.so "$LIBDIR"/dri/*.so; do
    [ -f "$p" ] && DLOPEN_EXTRA+=("$p")
done

# Build the seed list: retroarch binary + all shipped cores + dlopen plugins.
SEEDS=( "$SYSROOT/usr/bin/retroarch" )
for core_so in "$RUNTIME/cores/"*.so; do
    [ -f "$core_so" ] && SEEDS+=("$core_so")
done
for d in "${DLOPEN_EXTRA[@]}"; do
    [ -e "$d" ] && SEEDS+=("$d")
done

# Resolve transitive deps using qemu-aarch64-static -L for sysroot ldd.
# Note: ld-linux-aarch64 lives at $SYSROOT/usr/lib/ld-linux-aarch64.so.1 (or symlink).
NEEDED_LIST="$WORK_DIR/needed_libs.txt"
: > "$NEEDED_LIST"

resolve_deps() {
    local target="$1"
    # qemu-aarch64 -L sets the sysroot for the dynamic linker. ld --list prints
    # deps. NOTE: ld writes the listing to STDERR, not stdout — so capture 2>&1.
    # Output lines look like:
    #   libfoo.so => /sysroot/usr/lib/libfoo.so (0x...)
    # We want the resolved path inside the sysroot, which is the only absolute
    # path in those lines (excluding vdso & ld-linux self-line which contain
    # `/lib/ld-linux-aarch64.so.1 => /sysroot/usr/lib/...`).
    LD_LIBRARY_PATH="$LIBDIR" \
    "$QEMU_AARCH64" -L "$SYSROOT" \
        "$SYSROOT/usr/lib/ld-linux-aarch64.so.1" --list "$target" 2>&1 \
        | awk -v sysroot="$SYSROOT" '
            {
                # Walk all whitespace-separated fields; emit each absolute path
                # that lives under our sysroot.
                for (i = 1; i <= NF; i++) {
                    if (index($i, sysroot) == 1) print $i
                }
            }' \
        | sort -u
}

# BFS over deps
QUEUE=( "${SEEDS[@]}" )
declare -A SEEN
while [ ${#QUEUE[@]} -gt 0 ]; do
    item="${QUEUE[0]}"
    QUEUE=( "${QUEUE[@]:1}" )
    [ -n "${SEEN[$item]:-}" ] && continue
    SEEN[$item]=1
    # For non-seed items (i.e. inside LIBDIR), record them.
    case "$item" in
        "$LIBDIR"/*) echo "$item" >> "$NEEDED_LIST" ;;
    esac
    # Get deps of this item
    while IFS= read -r dep; do
        [ -z "$dep" ] && continue
        # resolve_deps already emits paths under $SYSROOT.
        if [ -e "$dep" ]; then
            QUEUE+=("$dep")
        fi
    done < <(resolve_deps "$item")
done

sort -u -o "$NEEDED_LIST" "$NEEDED_LIST"
echo "[build] needed libs (resolved targets): $(wc -l <"$NEEDED_LIST")"

# For each needed lib, copy it AND walk its symlink chain.
copy_with_symlinks() {
    local target="$1"
    local rel real
    # Resolve every symlink hop and copy each one (preserving symlink-ness).
    while [ -L "$target" ]; do
        rel="${target#$LIBDIR/}"
        mkdir -p "$RUNTIME/lib/$(dirname "$rel")"
        cp -a "$target" "$RUNTIME/lib/$rel"
        # Follow one hop.
        local linkdst
        linkdst=$(readlink "$target")
        case "$linkdst" in
            /*) target="$SYSROOT$linkdst" ;;
            *)  target="$(dirname "$target")/$linkdst" ;;
        esac
    done
    # Now target is a regular file.
    if [ -f "$target" ]; then
        rel="${target#$LIBDIR/}"
        mkdir -p "$RUNTIME/lib/$(dirname "$rel")"
        cp -a "$target" "$RUNTIME/lib/$rel"
    fi
}

# Also include every symlink in LIBDIR that points at one of our needed files
# (so e.g. libfoo.so -> libfoo.so.1 -> libfoo.so.1.2.3 chains stay intact).
echo "[build] copying needed libs + symlink chains..."
# First pass: copy the resolved real files and their direct chains.
while IFS= read -r lib; do
    copy_with_symlinks "$lib"
done < "$NEEDED_LIST"

# Second pass: any other symlink in LIBDIR pointing at a file we now have.
# (e.g. libfoo.so unversioned alias that ldd never reports.)
while IFS= read -r -d '' link; do
    [ -L "$link" ] || continue
    target=$(readlink -f "$link" 2>/dev/null || true)
    [ -z "$target" ] && continue
    rel_target="${target#$LIBDIR/}"
    if [ -f "$RUNTIME/lib/$rel_target" ]; then
        rel="${link#$LIBDIR/}"
        mkdir -p "$RUNTIME/lib/$(dirname "$rel")"
        cp -a "$link" "$RUNTIME/lib/$rel"
    fi
done < <(find "$LIBDIR" -maxdepth 2 -type l -print0)

# Vulkan ICD json (the broadcom_icd.json from configs is canonical, but copy
# any others present too, in case future cores want them).
mkdir -p "$RUNTIME/etc/vulkan/icd.d"
if [ -d "$SYSROOT/etc/vulkan/icd.d" ]; then
    cp -a "$SYSROOT/etc/vulkan/icd.d/." "$RUNTIME/etc/vulkan/icd.d/" 2>/dev/null || true
fi

echo "[build] runtime/lib size after whitelist:"
du -sh "$RUNTIME/lib"

# Joypad autoconfig
echo "[build] copying joypad autoconfig..."
cp -a "$ROOT/etc/retroarch-joypad-autoconfig" "$RUNTIME/etc/"

# Tuned configs from repo
echo "[build] adding tuned configs..."
cp "$REPO_ROOT/assets/configs/retroarch.cfg"      "$RUNTIME/config/retroarch.cfg"
mkdir -p "$RUNTIME/config/Mupen64Plus-Next"
# RetroArch resolves Mupen64Plus-Next.opt under the literal "~" subtree because
# many absolute paths in the cfg point at "/storage/retroarch/~/.config/...".
# We replicate the layout so the working file lives where retroarch reads it.
mkdir -p "$RUNTIME/~/.config/retroarch/config/Mupen64Plus-Next"
cp "$REPO_ROOT/assets/configs/Mupen64Plus-Next.opt" "$RUNTIME/~/.config/retroarch/config/Mupen64Plus-Next/Mupen64Plus-Next.opt"
cp "$REPO_ROOT/assets/configs/broadcom_icd.json"   "$RUNTIME/etc/vulkan/icd.d/broadcom_icd.json"

# Launcher script
cp "$REPO_ROOT/assets/launcher/launch.sh"          "$WORK_DIR/addon/launch.sh"
# launch.sh actually needs to live at /storage/retroarch/launch.sh on target,
# so we ALSO drop a copy inside runtime/ (service.py copies runtime/* into
# /storage/retroarch/, so the launch.sh sitting at runtime/launch.sh ends up at
# /storage/retroarch/launch.sh). Move it there:
mv "$WORK_DIR/addon/launch.sh" "$RUNTIME/launch.sh"
chmod +x "$RUNTIME/launch.sh"

# Render addon.xml from .in
sed "s/@VERSION@/$VERSION/g" "$REPO_ROOT/addon-src/addon.xml.in" > "$WORK_DIR/addon/addon.xml"

# Copy other addon sources.
cp "$REPO_ROOT/addon-src/default.py" "$WORK_DIR/addon/default.py"
cp "$REPO_ROOT/addon-src/service.py" "$WORK_DIR/addon/service.py"
cp -a "$REPO_ROOT/addon-src/resources" "$WORK_DIR/addon/resources"

# Generate a minimal placeholder icon if not present (Kodi requires icon.png)
if [ ! -f "$WORK_DIR/addon/resources/icon.png" ]; then
    # 1x1 transparent PNG, valid placeholder.
    printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\rIDATx\x9cc\xfc\xcf\xc0\x00\x00\x00\x05\x00\x01\xa5\xf6E@\x00\x00\x00\x00IEND\xaeB`\x82' \
        > "$WORK_DIR/addon/resources/icon.png"
fi

# Layout: zip wants top-level dir = addon id.
STAGE="$WORK_DIR/stage/$ADDON_ID"
mkdir -p "$(dirname "$STAGE")"
mv "$WORK_DIR/addon" "$STAGE"

# Show size summary
echo "[build] runtime tree summary:"
du -sh "$STAGE/runtime"/* 2>/dev/null || true
echo "[build] full addon size:"
du -sh "$STAGE"

# Zip
mkdir -p "$OUT_DIR"
ZIP_NAME="${ADDON_ID}-${VERSION}.zip"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"
rm -f "$ZIP_PATH"  # ensure we don't append to a stale zip
echo "[build] zipping -> $ZIP_PATH"
( cd "$WORK_DIR/stage" && zip -qr "$ZIP_PATH" "$ADDON_ID" )

echo "[build] done. $(ls -lh "$ZIP_PATH" | awk '{print $5}') $ZIP_PATH"
