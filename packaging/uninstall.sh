#!/usr/bin/env bash
# Removes the AudioCD plugin. Run as root:
#   sudo bash uninstall.sh
# Restarts Lyrion. Ripped albums (CD-Rips) stay, and the squeezeboxserver user stays in the cdrom group.
set -euo pipefail

STAGE="$(cd "$(dirname "$0")" && pwd)"
PREFS=/var/lib/squeezeboxserver/prefs
PLUGIN=/var/lib/squeezeboxserver/cache/InstalledPlugins/Plugins/AudioCD
OLD_PLUGIN=/var/lib/squeezeboxserver/Plugins/AudioCD
EXT_PREFS="$PREFS/plugin/extensions.prefs"
REPO_URL=https://nas963.github.io/lyrion-cd-plugin/repo.xml
CUSTOM="$PREFS/material-skin/custom.js"

# Removes only the AudioCD block from the file (from "// AudioCD start" to "// AudioCD end"); the rest is not touched.
# The write is atomic (a temp file in the same folder, then rename). A file without the block does not change.
remove_audiocd_block() {
    perl -e '
        my $file = shift;
        open my $in, "<:raw", $file or die "$file: $!\n";
        local $/;
        my $text = <$in>;
        close $in;
        my ($s, $e) = ("// AudioCD start", "// AudioCD end");
        my $new = $text;
        $new =~ s/^\Q$s\E[ \t]*\r?\n.*?^\Q$e\E[ \t]*(?:\r?\n|\z)//ms;
        $new =~ s/^\Q$s\E[ \t]*(?:\r?\n|\z)(?:\(function \(\) \{[^\n]*\n.*?^\}\)\(\);[ \t]*(?:\r?\n|\z))?//ms;
        $new =~ s/^\Q$e\E[ \t]*(?:\r?\n|\z)//m;
        exit 0 if $new eq $text;
        my $mode = (stat $file)[2] & 07777;
        my $tmp = "$file.audiocd.$$";
        open my $out, ">:raw", $tmp or die "$tmp: $!\n";
        print {$out} $new or die "$tmp: $!\n";
        close $out or die "$tmp: $!\n";
        chmod $mode, $tmp;
        rename $tmp, $file or do { unlink $tmp; die "$file: $!\n" };
    ' "$1"
}

main() {
    [ "$(id -u)" -eq 0 ] || { echo "Run as root: sudo bash uninstall.sh"; exit 1; }

    # Lyrion is stopped while the plugin and prefs change (it writes its prefs on shutdown)
    systemctl stop lyrionmusicserver
    rm -rf "$PLUGIN" "$OLD_PLUGIN"
    if [ -f "$EXT_PREFS" ] && [ -f "$STAGE/lms-repo.py" ]; then
        python3 "$STAGE/lms-repo.py" remove "$EXT_PREFS" AudioCD "$REPO_URL"
    fi
    rm -f /etc/udev/rules.d/99-audiocd.rules \
          /etc/systemd/system/audiocd-notify@.service \
          /usr/local/lib/audioos/audiocd-notify \
          /etc/tmpfiles.d/audiocd.conf
    rmdir /usr/local/lib/audioos 2>/dev/null || true
    rm -rf /run/audiocd
    if command -v systemctl >/dev/null; then systemctl daemon-reload; fi
    if command -v udevadm >/dev/null; then udevadm control --reload; fi

    if [ -f "$CUSTOM" ]; then
        remove_audiocd_block "$CUSTOM"
    fi

    echo "Ripped albums (CD-Rips) and the user in the cdrom group are left untouched."
    systemctl start lyrionmusicserver
    systemctl is-active lyrionmusicserver
    echo "REMOVED"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
