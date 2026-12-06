#!/bin/sh
# Install cyanrip + dependencies on piCorePlayer
# Usage: sh install-tcz-audioCd.sh   (run as user tc, without sudo)

BASE="https://raw.githubusercontent.com/melomane63/lyrion-cd-plugin/refs/heads/main/pcp-AudioCD-tcz"
TCE="$(readlink -f /etc/sysconfig/tcedir)"
OPT="$TCE/optional"
EXTS="libcdio libcdio-paranoia libmusicbrainz cyanrip"

cd "$OPT" || { echo "Folder $OPT not found"; exit 1; }

# 1. Download the files
for e in $EXTS; do
  for f in "$e.tcz" "$e.tcz.dep" "$e.tcz.md5.txt"; do
    echo "Downloading: $f"
    wget -q -O "$f" "$BASE/$f" || { echo "Failed: $f"; rm -f "$f"; }
  done
done

# 2. Install missing dependencies from the official repository
#    (a newline is added after each .dep file, since some have none)
for e in $EXTS; do
  [ -f "$e.tcz.dep" ] && { cat "$e.tcz.dep"; echo; }
done | tr -d '\r' | sort -u | while read -r dep; do
  [ -z "$dep" ] && continue
  case " $EXTS " in *" ${dep%.tcz} "*) continue ;; esac
  echo "Installing dependency: $dep"
  tce-load -wi "$dep"
done

# 3. Install the extensions
for e in $EXTS; do
  tce-load -i "$e.tcz"
done

# 4. Load at boot (main extension only)
grep -qx "cyanrip.tcz" "$TCE/onboot.lst" || echo "cyanrip.tcz" >> "$TCE/onboot.lst"

# 5. Save changes
pcp bu

# 6. Check
echo "---"
if which cyanrip >/dev/null 2>&1; then
  echo "cyanrip installed: $(which cyanrip)"
else
  echo "cyanrip not found, check the messages above."
fi
