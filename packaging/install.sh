#!/usr/bin/env bash
# Installs the AudioCD plugin. Run as root from the unpacked package:
#   sudo bash install.sh
# The plugin goes where Lyrion puts it too (cache/InstalledPlugins) and is registered in Lyrion with its
# repository, so Lyrion then updates it itself, like any other plugin. This script is needed
# only once, for the system part (udev rule, tmpfiles, cdrom group) that Lyrion cannot do itself.
# Lyrion is stopped while the plugin and settings change, which interrupts playback on all players.
# It does not install packages (cyanrip and the rest) itself: it only prints what is missing.
set -euo pipefail

STAGE="$(cd "$(dirname "$0")" && pwd)"
LMS=/var/lib/squeezeboxserver
INSTALLED="$LMS/cache/InstalledPlugins/Plugins"
PLUGIN="$INSTALLED/AudioCD"
OLD_PLUGIN="$LMS/Plugins/AudioCD"    # manual installation up to 1.6.0: Lyrion does not update it
EXT_PREFS="$LMS/prefs/plugin/extensions.prefs"
REPO_URL=https://nas963.github.io/lyrion-cd-plugin/repo.xml
NOTIFY_DIR=/usr/local/lib/audioos

# tool -> Debian package
TOOLS="cyanrip:cyanrip cd-paranoia:cd-paranoia flac:flac cd-info:libcdio-utils eject:eject curl:curl"

[ "$(id -u)" -eq 0 ] || { echo "Run as root: sudo bash install.sh"; exit 1; }
command -v systemctl >/dev/null || { echo "The package is for Debian/Ubuntu with systemd."; exit 1; }
systemctl cat lyrionmusicserver >/dev/null 2>&1 || { echo "The lyrionmusicserver service was not found."; exit 1; }
[ -f "$STAGE/AudioCD/install.xml" ] || { echo "No plugin in $STAGE"; exit 1; }

command -v python3 >/dev/null || { echo "python3 is required."; exit 1; }
echo "Lyrion is stopped during the installation (playback stops)."

# The package is in a temp folder that get.sh deletes on exit: undoing goes through get.sh.
trap 'echo "ERROR: the installation did not finish. To undo: curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash -s uninstall"; systemctl start lyrionmusicserver || true' ERR

# Plugin: as if Lyrion had installed it (owner squeezeboxserver, folders 755, files 644), and the entry
# in extensions.prefs (plugin + repository). Lyrion must be stopped: it writes its prefs on shutdown.
systemctl stop lyrionmusicserver
rm -rf "$OLD_PLUGIN"
mkdir -p "$INSTALLED"
chown squeezeboxserver:nogroup "$LMS/cache/InstalledPlugins" "$INSTALLED"
rm -rf "$PLUGIN"
cp -r "$STAGE/AudioCD" "$PLUGIN"
chown -R squeezeboxserver:nogroup "$PLUGIN"
find "$PLUGIN" -type d -exec chmod 755 {} +
find "$PLUGIN" -type f -exec chmod 644 {} +
install -d -o squeezeboxserver -g nogroup -m 755 "$(dirname "$EXT_PREFS")"
python3 "$STAGE/lms-repo.py" add "$EXT_PREFS" AudioCD "$REPO_URL"
chown squeezeboxserver:nogroup "$EXT_PREFS"
echo "The plugin is in $PLUGIN; Lyrion updates it (repository $REPO_URL)."

# System files: disc detection via udev.
if command -v udevadm >/dev/null && [ -d "$STAGE/system" ]; then
    install -d -m 755 "$NOTIFY_DIR"
    install -m 644 "$STAGE/system/99-audiocd.rules" /etc/udev/rules.d/99-audiocd.rules
    install -m 644 "$STAGE/system/audiocd-notify@.service" /etc/systemd/system/audiocd-notify@.service
    install -m 755 "$STAGE/system/audiocd-notify" "$NOTIFY_DIR/audiocd-notify"
    install -m 644 "$STAGE/system/tmpfiles-audiocd.conf" /etc/tmpfiles.d/audiocd.conf
    systemd-tmpfiles --create /etc/tmpfiles.d/audiocd.conf
    systemctl daemon-reload
    udevadm control --reload
    echo "System files installed (udev rule, service, audiocd-notify, tmpfiles)."
else
    echo "No udevadm: skipping the udev rule (the disc is then found only by the background check)."
fi

# Access to the CD device.
if getent group cdrom >/dev/null && id squeezeboxserver >/dev/null 2>&1; then
    usermod -aG cdrom squeezeboxserver
    echo "The squeezeboxserver user is in the cdrom group."
fi

# Tools: check only.
missing=""
for pair in $TOOLS; do
    tool="${pair%%:*}"
    pkg="${pair#*:}"
    if [ ! -x "/usr/bin/$tool" ] && [ ! -x "/bin/$tool" ] && ! command -v "$tool" >/dev/null; then
        missing="$missing $pkg"
    fi
done
if [ -n "$missing" ]; then
    echo
    echo "Some tools are missing. Install them like this, then restart Lyrion:"
    echo "  sudo apt install$missing"
    echo
fi

systemctl start lyrionmusicserver
systemctl is-active lyrionmusicserver
echo "INSTALLED"
