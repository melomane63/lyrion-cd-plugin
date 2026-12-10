#!/bin/sh
# Install cyanrip + dependencies on piCorePlayer
# Usage: sh install-tcz-audioCd.sh   (run as user tc, without sudo)
# cd /tmp && wget -O install-tcz-audioCd.sh https://raw.githubusercontent.com/melomane63/lyrion-cd-plugin/refs/heads/main/pcp-AudioCD-tcz/install-tcz-audioCd.sh && sh install-tcz-audioCd.sh

BASE="https://raw.githubusercontent.com/melomane63/lyrion-cd-plugin/refs/heads/main/pcp-AudioCD-tcz"
TCE="$(readlink -f /etc/sysconfig/tcedir)"
OPT="$TCE/optional"
EXTS="libcdio libcdio-paranoia libmusicbrainz cyanrip"
OFFICIAL="util-linux"
KMOD="cdrom-$(uname -r)"

cd "$OPT" || { echo "Folder $OPT not found"; exit 1; }

# 0. Install extensions from the official repository
for o in $OFFICIAL; do
  echo "Installing official extension: $o"
  tce-load -wi "$o"
done

# 0b. Install the kernel module extension matching the running kernel
echo "Installing kernel module extension: $KMOD"
tce-load -wi "$KMOD.tcz"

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

# 4. Load at boot
for e in cyanrip $OFFICIAL $KMOD; do
  grep -qx "$e.tcz" "$TCE/onboot.lst" || echo "$e.tcz" >> "$TCE/onboot.lst"
done

# 5. Save changes
pcp bu

# 6. Check
echo "---"
for bin in cyanrip flac eject; do
  if which "$bin" >/dev/null 2>&1; then
    echo "$bin installed: $(which $bin)"
  else
    echo "$bin not found, check the messages above."
  fi
done
if lsmod | grep -q "^cdrom"; then
  echo "cdrom module loaded"
else
  echo "cdrom module not loaded, check the messages above."
fi
