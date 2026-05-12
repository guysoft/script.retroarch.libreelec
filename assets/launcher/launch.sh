#!/bin/sh
# /storage/retroarch/launch.sh - Sideloaded RetroArch launcher for LibreELEC
# Working recipe verified 2026-05-10: NO --log-file, NO ld-linux wrapper,
# paren-free rom path, plain sleep after kodi stop.
CORE_NAME="${1:?core name required}"
ROM_IN="${2:?rom path required}"
CORE="/storage/retroarch/cores/${CORE_NAME}_libretro.so"
[ -f "$CORE" ]   || { echo "core not found: $CORE" >&2; exit 1; }
[ -f "$ROM_IN" ] || { echo "rom not found: $ROM_IN" >&2; exit 1; }

# Copy rom to paren-free path (avoids shell-expansion/quoting issues that
# previously caused segfaults during init).
ROM_BASENAME=$(basename "$ROM_IN" | tr -d "()" | tr " " _)
ROM=/tmp/$ROM_BASENAME
cp -f "$ROM_IN" "$ROM"

LOG=/storage/retroarch/launch.log
{
    echo "==== $(date) ===="
    echo "core: $CORE"
    echo "rom:  $ROM_IN -> $ROM"
} >> "$LOG"

systemctl stop kodi 2>/dev/null
sleep 3

cd /storage/retroarch
export GBM_BACKENDS_PATH=/storage/retroarch/lib/gbm
export LIBGL_DRIVERS_PATH=/storage/retroarch/lib/gbm
export LD_LIBRARY_PATH=/storage/retroarch/lib
export VK_ICD_FILENAMES=/storage/retroarch/etc/vulkan/icd.d/broadcom_icd.json

/storage/retroarch/bin/retroarch \
    --verbose \
    --config /storage/retroarch/config/retroarch.cfg \
    --libretro "$CORE" \
    "$ROM" >> "$LOG" 2>&1
RC=$?

echo "ra exit: $RC" >> "$LOG"

systemctl reset-failed kodi 2>/dev/null
systemctl start kodi
exit $RC
