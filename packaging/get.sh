#!/usr/bin/env bash
# Preuzima poslednje izdanje AudioCD, proverava ga i pokrece instalaciju ili uklanjanje.
#   curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash
#   curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash -s uninstall
set -euo pipefail

BASE_URL="${AUDIOCD_BASE_URL:-https://github.com/nas963/lyrion-cd-plugin/releases/latest/download}"
ACTION="${1:-install}"
case "$ACTION" in
    install|uninstall) ;;
    *) echo "Usage: get.sh [install|uninstall]"; exit 2 ;;
esac

command -v curl >/dev/null || { echo "curl is required."; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required."; exit 1; }
command -v sha256sum >/dev/null || { echo "sha256sum is required."; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

download() {
    if ! curl -fsSL "$BASE_URL/$1" -o "$WORK/$1"; then
        echo "Cannot download $1 from $BASE_URL."
        echo "Check the internet connection and that the repository is public."
        exit 1
    fi
}

download audiocd.zip
download audiocd.zip.sha256

if ! (cd "$WORK" && sha256sum -c --status audiocd.zip.sha256); then
    echo "Package check failed: the downloaded file is not valid. Nothing was installed."
    exit 1
fi

python3 -m zipfile -e "$WORK/audiocd.zip" "$WORK/package" >/dev/null
SCRIPT="$(find "$WORK/package" -maxdepth 2 -type f -name "$ACTION.sh" | head -n 1)"
[ -n "$SCRIPT" ] || { echo "The package has no $ACTION.sh script."; exit 1; }

bash "$SCRIPT"
