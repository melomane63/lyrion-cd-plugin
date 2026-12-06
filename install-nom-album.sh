#!/bin/sh
# Nom du dossier d'album prérempli : artiste - année - album
# Modifie seulement Ripper.pm (année dans l'historique) et audiocd.js (nom prérempli).
# Peut être lancé deux fois sans risque. Usage : sudo sh install-nom-album.sh [dossier du plugin]

DIR="${1:-/mnt/mmcblk0p2/tce/slimserver/Cache/InstalledPlugins/Plugins/AudioCD}"
RIP="$DIR/Ripper.pm"
AJS="$DIR/HTML/EN/plugins/AudioCD/audiocd.js"

for f in "$RIP" "$AJS"; do
  [ -f "$f" ] || { echo "Fichier absent : $f"; exit 1; }
  [ -w "$f" ] || { echo "Non modifiable : $f (lancer avec sudo ?)"; exit 1; }
done

# 1. année dans l'historique (Ripper.pm)
if grep -q 'year    =>' "$RIP"; then
  echo "Ripper.pm : déjà modifié"
else
  cp "$RIP" "$RIP.avant-year" || exit 1
  sed -i 's#^\([[:space:]]*\)album   => \$d->{album},#&\n\1year    => $d->{year},#' "$RIP"
  if ! grep -q 'year    =>' "$RIP"; then
    echo "Ripper.pm : NON modifié (ligne 'album   => \$d->{album},' introuvable)"; exit 1
  fi
  if perl -I"$DIR/../.." -c "$RIP" >/dev/null 2>&1; then
    echo "Ripper.pm : modifié (syntaxe OK)"
  elif perl -I"$DIR/../.." -c "$RIP.avant-year" >/dev/null 2>&1; then
    cat "$RIP.avant-year" > "$RIP"; echo "Ripper.pm : erreur de syntaxe, restauré"; exit 1
  else
    echo "Ripper.pm : modifié (syntaxe non vérifiable ici)"
  fi
fi

# 2. nom prérempli (audiocd.js)
if grep -q 'name: \[e.artist' "$AJS"; then
  echo "audiocd.js : déjà modifié"
else
  cp "$AJS" "$AJS.avant-nom" || exit 1
  sed -i "s#name: base,#name: [e.artist, String(e.year || '').slice(0, 4), e.album || base].filter(Boolean).join(' - ').replace(/[:/]/g, '-'),#" "$AJS"
  if grep -q 'name: \[e.artist' "$AJS"; then
    echo "audiocd.js : modifié"
  else
    echo "audiocd.js : NON modifié ('name: base,' introuvable)"; exit 1
  fi
fi

echo
echo "Terminé. Redémarrez LMS, puis rechargez la page avec Ctrl+F5."
