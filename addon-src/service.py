# -*- coding: utf-8 -*-
# script.retroarch.libreelec - service.py
#
# Runs at Kodi login. Bootstraps the bundled runtime into /storage/retroarch/
# the first time the addon is installed/upgraded, then exits. The bundle ships
# under <addon>/runtime/ and is copied (rsync-style) into the persistent
# location used by all the absolute paths inside retroarch.cfg.
#
# Re-runs whenever VERSION marker file differs from the addon's version,
# making upgrades a no-op for the user.
import os
import shutil
import stat
import sys

import xbmc
import xbmcaddon

ADDON = xbmcaddon.Addon()
ADDON_ID = ADDON.getAddonInfo('id')
ADDON_VERSION = ADDON.getAddonInfo('version')
ADDON_PATH = ADDON.getAddonInfo('path')
RUNTIME_SRC = os.path.join(ADDON_PATH, 'runtime')
RUNTIME_DST = '/storage/retroarch'
VERSION_MARKER = os.path.join(RUNTIME_DST, '.installed_version')


def log(msg, level=xbmc.LOGINFO):
    xbmc.log('%s service: %s' % (ADDON_ID, msg), level)


def needs_install():
    if not os.path.isdir(RUNTIME_SRC):
        log('no runtime in addon at %s; nothing to install' % RUNTIME_SRC, xbmc.LOGWARNING)
        return False
    if not os.path.isfile(VERSION_MARKER):
        return True
    try:
        with open(VERSION_MARKER, 'r') as f:
            installed = f.read().strip()
        return installed != ADDON_VERSION
    except Exception as e:
        log('version marker read failed: %s' % e, xbmc.LOGWARNING)
        return True


def copy_tree(src, dst):
    """Copy src into dst, overwriting existing files. Preserves exec bits."""
    for root, dirs, files in os.walk(src):
        rel = os.path.relpath(root, src)
        target_root = dst if rel == '.' else os.path.join(dst, rel)
        os.makedirs(target_root, exist_ok=True)
        for d in dirs:
            os.makedirs(os.path.join(target_root, d), exist_ok=True)
        for f in files:
            sp = os.path.join(root, f)
            dp = os.path.join(target_root, f)
            shutil.copy2(sp, dp)


def make_executable(path):
    """chmod +x for known executables."""
    for p in [
        os.path.join(RUNTIME_DST, 'bin', 'retroarch'),
        os.path.join(RUNTIME_DST, 'launch.sh'),
    ]:
        if os.path.isfile(p):
            st = os.stat(p)
            os.chmod(p, st.st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def install():
    log('installing runtime %s -> %s (version %s)' % (RUNTIME_SRC, RUNTIME_DST, ADDON_VERSION))
    os.makedirs(RUNTIME_DST, exist_ok=True)
    copy_tree(RUNTIME_SRC, RUNTIME_DST)
    make_executable(RUNTIME_DST)
    with open(VERSION_MARKER, 'w') as f:
        f.write(ADDON_VERSION)
    log('install complete')


def main():
    try:
        if needs_install():
            install()
        else:
            log('runtime up to date (%s)' % ADDON_VERSION)
    except Exception as e:
        log('bootstrap failed: %s' % e, xbmc.LOGERROR)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
