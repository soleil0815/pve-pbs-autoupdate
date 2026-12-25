#!/bin/sh
# Installs pve-auto-update on Proxmox VE or Proxmox Backup Server.
#
# From a folder with all three files:  sh install.sh
# Straight from GitHub:                see README
#
# SPDX-License-Identifier: AGPL-3.0-only

set -eu

SOURCE=${SOURCE:-https://raw.githubusercontent.com/soleil0815/pve-pbs-autoupdate/main}

SELF=/usr/local/bin/pve-auto-update.sh
WEB_DIR=/usr/local/lib/pve-auto-update

# die ENGLISH GERMAN
die() {
    case ${LC_ALL:-${LANG:-}} in
        de*) echo "Fehler: $2" >&2 ;;
        *)   echo "Error: $1" >&2 ;;
    esac
    exit 1
}

[ "$(id -u)" -eq 0 ] || die "Please run as root." "Bitte als root ausführen."
command -v pveversion >/dev/null 2>&1 || command -v proxmox-backup-manager >/dev/null 2>&1 ||
    die "Neither Proxmox VE nor Backup Server found." "Weder Proxmox VE noch Backup Server gefunden."

download() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --proto '=https' -o "$2" "$1"
    else
        wget -q --https-only -O "$2" "$1"
    fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Only take files from the folder when install.sh itself was started from there.
# With sh -c "$(curl …)" the current folder could belong to somebody else.
here=
case $0 in
    install.sh|*/install.sh) here=$(dirname -- "$0") ;;
esac
if [ -n "$here" ] && [ -f "$here/pve-auto-update.sh" ] && [ -f "$here/web.py" ]; then
    cp -- "$here/pve-auto-update.sh" "$here/web.py" "$tmp/"
else
    for file in pve-auto-update.sh web.py; do
        download "$SOURCE/$file" "$tmp/$file" ||
            die "Download of $file failed." "Download von $file fehlgeschlagen."
    done
fi
sh -n "$tmp/pve-auto-update.sh" || die "pve-auto-update.sh is damaged." "pve-auto-update.sh ist beschädigt."

command -v python3 >/dev/null 2>&1 || apt-get install -y python3 || die "python3 is missing." "python3 fehlt."

install -d -m 755 "$WEB_DIR"
install -m 644 "$tmp/web.py" "$WEB_DIR/web.py"
install -m 755 "$tmp/pve-auto-update.sh" "$SELF"
"$SELF" --install
