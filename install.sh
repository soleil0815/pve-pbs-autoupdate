#!/bin/sh
# Installiert pve-auto-update auf Proxmox VE oder Proxmox Backup Server.
#
# Aus einem Ordner mit allen drei Dateien:   sh install.sh
# Direkt von GitHub:                         siehe README
#
# SPDX-License-Identifier: AGPL-3.0-only

set -eu

QUELLE=${QUELLE:-https://raw.githubusercontent.com/soleil0815/pve-pbs-autoupdate/main}

ZIEL=/usr/local/bin/pve-auto-update.sh
WEB_ORDNER=/usr/local/lib/pve-auto-update

fehler() { echo "Fehler: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fehler "Bitte als root ausführen."
command -v pveversion >/dev/null 2>&1 || command -v proxmox-backup-manager >/dev/null 2>&1 ||
    fehler "Weder Proxmox VE noch Backup Server gefunden."

laden() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --proto '=https' -o "$2" "$1"
    else
        wget -q --https-only -O "$2" "$1"
    fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

hier=$(dirname -- "$0")
if [ -f "$hier/pve-auto-update.sh" ] && [ -f "$hier/web.py" ]; then
    cp -- "$hier/pve-auto-update.sh" "$hier/web.py" "$tmp/"
else
    for datei in pve-auto-update.sh web.py; do
        laden "$QUELLE/$datei" "$tmp/$datei" ||
            fehler "Download von $datei fehlgeschlagen."
    done
fi
sh -n "$tmp/pve-auto-update.sh" || fehler "pve-auto-update.sh ist beschädigt."

command -v python3 >/dev/null 2>&1 || apt-get install -y python3 || fehler "python3 fehlt."

install -d -m 755 "$WEB_ORDNER"
install -m 644 "$tmp/web.py" "$WEB_ORDNER/web.py"
install -m 755 "$tmp/pve-auto-update.sh" "$ZIEL"
"$ZIEL" --installieren
