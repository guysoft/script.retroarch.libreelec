# -*- coding: utf-8 -*-
# script.retroarch.libreelec - launcher
#
# Usage from a Kodi favourite or shortcut:
#   RunScript(script.retroarch.libreelec, <core>, <rom_path>)
# Example:
#   RunScript(script.retroarch.libreelec, mupen64plus_next, /storage/roms/n64/Super Mario 64 (USA).z64)
#
# If invoked with no args, opens a settings/help dialog.
import os
import sys
import subprocess

import xbmc
import xbmcaddon
import xbmcgui

ADDON = xbmcaddon.Addon()
ADDON_ID = ADDON.getAddonInfo('id')
RUNTIME_DIR = '/storage/retroarch'
LAUNCH_SH = os.path.join(RUNTIME_DIR, 'launch.sh')


def log(msg, level=xbmc.LOGINFO):
    xbmc.log('%s: %s' % (ADDON_ID, msg), level)


def show_help():
    addon_name = ADDON.getAddonInfo('name')
    msg = (
        "Wire this to a Kodi favourite using:\n"
        "RunScript(%s, <core>, <rom_path>)\n\n"
        "Example: RunScript(%s, mupen64plus_next, "
        "/storage/roms/n64/Super Mario 64 (USA).z64)\n\n"
        "Bundled cores: mupen64plus_next"
    ) % (ADDON_ID, ADDON_ID)
    xbmcgui.Dialog().textviewer(addon_name, msg)


def main(argv):
    if len(argv) < 3:
        show_help()
        return 0

    core = argv[1]
    rom = argv[2]

    if not os.path.isfile(LAUNCH_SH):
        xbmcgui.Dialog().notification(
            ADDON_ID,
            'Runtime not installed yet (%s missing). Wait for first-run setup or restart Kodi.' % LAUNCH_SH,
            xbmcgui.NOTIFICATION_ERROR, 8000)
        log('runtime missing: %s' % LAUNCH_SH, xbmc.LOGERROR)
        return 1

    if not os.path.isfile(rom):
        xbmcgui.Dialog().notification(
            ADDON_ID, 'ROM not found: %s' % rom,
            xbmcgui.NOTIFICATION_ERROR, 6000)
        log('rom not found: %s' % rom, xbmc.LOGERROR)
        return 1

    cmd = [
        'systemd-run', '--no-block', '--collect',
        '--unit=retroarch-launcher',
        '--working-directory=' + RUNTIME_DIR,
        LAUNCH_SH, core, rom,
    ]
    log('systemd-run: %s' % ' '.join(cmd))
    subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        close_fds=True, start_new_session=True,
    )
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
