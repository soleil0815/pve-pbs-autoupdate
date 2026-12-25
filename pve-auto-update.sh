#!/bin/sh
# ==============================================================================
# pve-auto-update.sh - automatische Updates für Proxmox VE und Backup Server,
#                      Neustart nur bei Bedarf
# ==============================================================================
# Aufruf:
#   pve-auto-update.sh                  Menü zum Einrichten (im Terminal)
#   pve-auto-update.sh --lauf           Update, danach bei Bedarf Neustart (Timer)
#   pve-auto-update.sh --pruefen        nur prüfen und anzeigen, ändert nichts
#   pve-auto-update.sh --nach-neustart  Aufräumen nach dem Neustart (Dienst)
#   pve-auto-update.sh --installieren   Dienste und Weboberfläche anlegen
#   pve-auto-update.sh --entfernen      alles wieder entfernen
#   pve-auto-update.sh --anfrage        ein Befehl von der Weboberfläche (Socket)
#
# Bedienung: https://<host>:8016 oder dieses Menü. Im Cluster auf jedem Knoten einrichten.
# Protokoll: journalctl -u pve-auto-update.service
#
# Exit-Codes: 0 = ok, 1 = Fehler, 2 = falscher Aufruf, 75 = Neustart verschoben
# ==============================================================================

# SPDX-License-Identifier: AGPL-3.0-only
# https://github.com/soleil0815/pve-pbs-autoupdate

VERSION=0.1.0

set -u
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C
DEBIAN_FRONTEND=noninteractive
HOME=/root
export PATH LC_ALL DEBIAN_FRONTEND HOME

# So viele Minuten wird gewartet, bis ein Neustart gefahrlos möglich ist
WARTEN_MIN=60

KNOTEN=$(uname -n | cut -d. -f1)
STATUS_DIR=/var/lib/pve-auto-update
NOOUT_MERKER=$STATUS_DIR/noout-gesetzt
SPERRE=/etc/pve/priv/pve-auto-update.lock    # gilt clusterweit
GRUND=

ZIEL=/usr/local/bin/pve-auto-update.sh
KONF=/etc/pve-auto-update.conf
UNITS=/etc/systemd/system
WEB=/usr/local/lib/pve-auto-update/web.py
WEB_NUTZER=pve-auto-update
WEB_PORT=8016
ALT_CRON=/etc/cron.d/pve-auto-update         # aus der Fassung ohne Menü

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
hat() { command -v "$1" >/dev/null 2>&1; }

ist_cluster() { [ -f /etc/pve/corosync.conf ]; }
ist_ceph()    { [ -f /etc/pve/ceph.conf ] && hat ceph; }
hat_osds()    { ls -d /var/lib/ceph/osd/ceph-* >/dev/null 2>&1; }

# --- Einzelprüfungen: Rückgabe 0 = in Ordnung, sonst steht der Grund in GRUND --

cluster_ok() {
    ist_cluster || return 0
    timeout 30 pvecm status 2>/dev/null | awk '
        /^Expected votes:/ { e = $3 }
        /^Total votes:/    { t = $3 }
        END { exit !(e > 0 && e == t) }' && return 0
    GRUND="Cluster ist nicht vollständig"
    return 1
}

tasks_ok() {
    # Offene Konsolen zählen nicht, Backups, Migrationen usw. schon
    laufend=$(pgrep -af '^task UPID:' |
        grep -Ev ':(vncproxy|vncshell|termproxy|spiceproxy|spiceshell):')
    if [ -n "$laufend" ]; then
        GRUND="Es laufen noch Proxmox-Tasks (Backup, Migration o. Ä.)"
        return 1
    fi
    # Backup Server: Tasks laufen dort nicht als eigene Prozesse
    hat proxmox-backup-manager || return 0
    if ! liste=$(timeout 60 proxmox-backup-manager task list --output-format json-pretty 2>/dev/null); then
        GRUND="Backup Server antwortet nicht"
        return 1
    fi
    if printf '%s\n' "$liste" | grep '"upid"' | grep -qv ':termproxy:'; then
        GRUND="Auf dem Backup Server laufen noch Tasks (Backup, Prüfung o. Ä.)"
        return 1
    fi
    return 0
}

ceph_ok() {
    ist_ceph || return 0
    zustand=$(timeout 30 ceph health 2>/dev/null)
    case $zustand in
        HEALTH_OK*) return 0 ;;
    esac
    GRUND="Ceph ist nicht gesund: ${zustand:-keine Antwort}"
    return 1
}

zfs_ok() {
    hat zpool || return 0
    zustand=$(timeout 60 zpool status -x 2>&1)
    case $zustand in
        *"all pools are healthy"*|*"no pools available"*) return 0 ;;
    esac
    GRUND="ZFS meldet ein Problem oder ein laufendes Resilvering"
    return 1
}

san_ok() {
    # iSCSI/SAN: eingebundene Block-Speicher müssen erreichbar sein
    if hat pvesm; then
        weg=$(timeout 120 pvesm status 2>/dev/null |
            awk '$2 ~ /^(iscsi|iscsidirect|lvm|zfs)$/ && $3 == "inactive" { print $1 }')
        if [ -n "$weg" ]; then
            GRUND="Speicher nicht erreichbar: $(printf '%s' "$weg" | tr '\n' ' ')"
            return 1
        fi
    fi
    # Multipath: kein Pfad darf ausgefallen sein
    if hat multipath && timeout 60 multipath -ll 2>/dev/null |
        grep -Eqw 'failed|faulty'; then
        GRUND="Mindestens ein Multipath-Pfad ist ausgefallen"
        return 1
    fi
    return 0
}

# Gibt es das auf diesem Host überhaupt? Nur dann wird es angezeigt.
vorhanden() {
    case $1 in
        cluster_ok) ist_cluster ;;
        ceph_ok)    ist_ceph ;;
        zfs_ok)
            hat zpool || return 1
            case $(timeout 60 zpool list -H 2>&1) in
                *"no pools available"*) return 1 ;;
            esac ;;
        san_ok)
            hat pvesm && timeout 120 pvesm status 2>/dev/null |
                awk '$2 ~ /^(iscsi|iscsidirect|lvm|zfs)$/ && $3 != "disabled" { f = 1 }
                     END { exit !f }' && return 0
            hat multipath && [ -n "$(timeout 60 multipath -ll 2>/dev/null)" ] ;;
        *) return 0 ;;
    esac
}

host_typ() {
    if hat pveversion && hat proxmox-backup-manager; then echo beide
    elif hat pveversion; then echo pve
    else echo pbs; fi
}

bereit() { cluster_ok && tasks_ok && ceph_ok && zfs_ok && san_ok; }

# --- Clusterweite Sperre: immer nur ein Knoten startet neu ---------------------

sperre_holen() {
    ist_cluster || return 0
    if mkdir "$SPERRE" 2>/dev/null; then
        printf '%s\n' "$KNOTEN" >"$SPERRE/knoten" && return 0
    fi
    besitzer=$(cat "$SPERRE/knoten" 2>/dev/null)
    [ "$besitzer" = "$KNOTEN" ] && return 0
    GRUND="Neustart-Sperre belegt durch: ${besitzer:-unbekannt} ($SPERRE)"
    return 1
}

sperre_eigen() {
    ist_cluster && [ "$(cat "$SPERRE/knoten" 2>/dev/null)" = "$KNOTEN" ]
}

sperre_freigeben() {
    sperre_eigen || return 0
    rm -f "$SPERRE/knoten" && rmdir "$SPERRE"
}

# --- Ceph: noout nur für diesen Host -------------------------------------------

noout_setzen() {
    ist_ceph && hat_osds || return 0
    mkdir -p "$STATUS_DIR" && : >"$NOOUT_MERKER" || return 1
    timeout 30 ceph osd set-group noout "$KNOTEN"
}

noout_entfernen() {
    [ -f "$NOOUT_MERKER" ] || return 0
    timeout 30 ceph osd unset-group noout "$KNOTEN" && rm -f "$NOOUT_MERKER"
}

# --- Ist ein Neustart nötig? ---------------------------------------------------

neustart_noetig() {
    if [ -f /run/reboot-required ]; then
        log "[INFO] System meldet: Neustart erforderlich."
        return 0
    fi
    # Ein gepinnter Kernel hat Vorrang vor dem neuesten installierten
    if [ -s /etc/kernel/proxmox-boot-pin ]; then
        soll=$(cat /etc/kernel/proxmox-boot-pin)
    else
        soll=$(ls -v /boot/vmlinuz-*-pve 2>/dev/null | tail -n 1 | sed 's/.*vmlinuz-//')
    fi
    ist=$(uname -r)
    [ -n "$soll" ] && [ "$soll" != "$ist" ] || return 1
    log "[INFO] Kernel läuft: $ist, vorgesehen: $soll"
    return 0
}

# --- Betriebsarten -------------------------------------------------------------

pruefen() {
    fehler=0
    for p in cluster_ok tasks_ok ceph_ok zfs_ok san_ok; do
        vorhanden "$p" || continue
        if "$p"; then log "[OK]     $p"; else log "[FEHLER] $p: $GRUND"; fehler=1; fi
    done
    neustart_noetig || log "[INFO] Kein Neustart nötig."
    return "$fehler"
}

nach_neustart() {
    [ -f "$NOOUT_MERKER" ] || ist_cluster || return 0
    i=0
    while [ "$i" -lt "$WARTEN_MIN" ]; do
        if cluster_ok; then
            [ -f "$NOOUT_MERKER" ] || sperre_eigen || return 0
            if noout_entfernen && sperre_freigeben; then
                log "[INFO] Knoten ist zurück, Sperre freigegeben."
                return 0
            fi
        fi
        i=$((i + 1))
        sleep 60
    done
    log "[FEHLER] Aufräumen nach dem Neustart gescheitert, bitte nachsehen."
    return 1
}

aktualisieren() {
    log "=== Starte Proxmox-Update auf $KNOTEN ==="
    cluster_ok || { log "[FEHLER] $GRUND, Abbruch."; return 1; }

    apt-get update -o APT::Update::Error-Mode=any ||
        { log "[FEHLER] Paketlisten nicht aktualisiert, Abbruch."; return 1; }

    apt-get dist-upgrade -y \
        -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" ||
        { log "[FEHLER] Upgrade fehlgeschlagen, kein Neustart."; return 1; }

    apt-get autoremove -y || log "[WARNUNG] autoremove fehlgeschlagen."
    apt-get clean
    log "=== Update abgeschlossen ==="
}

neu_starten() {
    i=0
    while :; do
        # Nach dem Holen der Sperre noch einmal prüfen
        if bereit && sperre_holen; then
            bereit && break
            sperre_freigeben
        fi
        if [ "$i" -ge "$WARTEN_MIN" ]; then
            log "[WARNUNG] Neustart verschoben: $GRUND"
            return 75
        fi
        [ "$i" -eq 0 ] && log "[INFO] Warte: $GRUND"
        i=$((i + 1))
        sleep 60
    done

    if ! noout_setzen; then
        log "[FEHLER] Ceph noout nicht gesetzt, kein Neustart."
        noout_entfernen
        sperre_freigeben
        return 1
    fi

    log "[INFO] Neustart wird eingeleitet."
    shutdown -r now && return 0
    log "[FEHLER] shutdown fehlgeschlagen."
    noout_entfernen
    sperre_freigeben
    return 1
}

# --- Einstellungen -------------------------------------------------------------

konf_wert() { [ -f "$KONF" ] && sed -n "s/^$1=//p" "$KONF" | tail -n 1; }

konf_laden() {
    TAGE=$(konf_wert TAGE);         [ -n "$TAGE" ] || TAGE=Sun
    ZEIT=$(konf_wert ZEIT);         [ -n "$ZEIT" ] || ZEIT=03:00
    NEUSTART=$(konf_wert NEUSTART); [ -n "$NEUSTART" ] || NEUSTART=ja
    RHYTHMUS=$(konf_wert RHYTHMUS); [ -n "$RHYTHMUS" ] || RHYTHMUS=woche
    CT=$(konf_wert CT);             [ -n "$CT" ] || CT=nein
    CT_LISTE=$(konf_wert CT_LISTE)
    CT_OHNE_SNAP=$(konf_wert CT_OHNE_SNAP); [ -n "$CT_OHNE_SNAP" ] || CT_OHNE_SNAP=nein
}

konf_schreiben() {
    printf '%s=%s\n' TAGE "$TAGE" ZEIT "$ZEIT" RHYTHMUS "$RHYTHMUS" NEUSTART "$NEUSTART" \
        CT "$CT" CT_LISTE "$CT_LISTE" CT_OHNE_SNAP "$CT_OHNE_SNAP" >"$KONF.neu" &&
        mv "$KONF.neu" "$KONF"
}

zeit_gueltig() {
    case $1 in
        [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;;
    esac
    return 1
}

tage_gueltig() {
    [ -n "$1" ] || return 1
    rest=$1,
    while [ -n "$rest" ]; do
        case ${rest%%,*} in
            Mon|Tue|Wed|Thu|Fri|Sat|Sun) rest=${rest#*,} ;;
            *) return 1 ;;
        esac
    done
}

rhythmus_text() {
    case $1 in
        woche) echo "jede Woche" ;;
        zwei)  echo "1. und 3. Woche im Monat" ;;
        monat) echo "1. Woche im Monat" ;;
        *) return 1 ;;
    esac
}

kalender() {
    case $RHYTHMUS in
        zwei)  echo "$TAGE *-*-01..07,15..21 $ZEIT:00" ;;
        monat) echo "$TAGE *-*-01..07 $ZEIT:00" ;;
        *)     echo "$TAGE *-*-* $ZEIT:00" ;;
    esac
}

tage_deutsch() {
    printf '%s' "$1" | sed 's/Mon/Mo/;s/Tue/Di/;s/Wed/Mi/;s/Thu/Do/;s/Fri/Fr/;s/Sat/Sa/;s/Sun/So/;s/,/, /g'
}

# --- Einrichten und Entfernen --------------------------------------------------

# Dienste, die Update und Aufräumen brauchen
dienste_anlegen() {
    if ! [ "$0" -ef "$ZIEL" ]; then
        install -m 755 "$0" "$ZIEL" || return 1
    fi

    cat >"$UNITS/pve-auto-update.service" <<EOF || return 1
[Unit]
Description=Proxmox: automatische Updates
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$ZIEL --lauf
SuccessExitStatus=75
EOF

    # Type=exec, damit das Warten auf den Cluster den Systemstart nicht aufhält
    cat >"$UNITS/pve-auto-update-boot.service" <<EOF || return 1
[Unit]
Description=Proxmox: Aufräumen nach automatischem Neustart
After=network-online.target pve-cluster.service corosync.service
Wants=network-online.target

[Service]
Type=exec
ExecStart=$ZIEL --nach-neustart

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload && systemctl enable pve-auto-update-boot.service
}

# Übernimmt TAGE, ZEIT, RHYTHMUS und NEUSTART und schaltet den Zeitplan ein
zeitplan_setzen() {
    dienste_anlegen || return 1
    konf_schreiben || return 1
    cat >"$UNITS/pve-auto-update.timer" <<EOF || return 1
[Unit]
Description=Zeitplan für automatische Proxmox-Updates

[Timer]
OnCalendar=$(kalender)
Persistent=false

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload &&
        systemctl enable pve-auto-update.timer &&
        systemctl restart pve-auto-update.timer || return 1
    rm -f "$ALT_CRON"
}

zeitplan_aus() {
    [ -f "$UNITS/pve-auto-update.timer" ] || return 0
    systemctl disable --now pve-auto-update.timer
}

# Die Webseite läuft ohne root-Rechte. Befehle gehen über einen Socket an
# "--anfrage", das nur eine feste Liste geprüfter Befehle annimmt.
web_anlegen() {
    if hat pveversion; then
        api=8006
        zert=/etc/pve/local/pveproxy-ssl.pem; key=/etc/pve/local/pveproxy-ssl.key
        if ! [ -f "$zert" ] || ! [ -f "$key" ]; then
            zert=/etc/pve/local/pve-ssl.pem; key=/etc/pve/local/pve-ssl.key
        fi
    else
        api=8007
        zert=/etc/proxmox-backup/proxy.pem; key=/etc/proxmox-backup/proxy.key
    fi
    [ -f "$zert" ] && [ -f "$key" ] || { echo "Zertifikat fehlt: $zert" >&2; return 1; }
    [ -f "$WEB" ] || { echo "Weboberfläche fehlt: $WEB" >&2; return 1; }

    id "$WEB_NUTZER" >/dev/null 2>&1 ||
        useradd --system --no-create-home --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$WEB_NUTZER" || return 1

    cat >"$UNITS/pve-auto-update-cmd.socket" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: Befehle der Weboberfläche

[Socket]
ListenStream=/run/pve-auto-update.sock
SocketUser=$WEB_NUTZER
SocketMode=0600
Accept=yes
MaxConnections=8

[Install]
WantedBy=sockets.target
EOF

    cat >"$UNITS/pve-auto-update-cmd@.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: Befehl ausführen
CollectMode=inactive-or-failed

[Service]
Type=exec
ExecStart=$ZIEL --anfrage
StandardInput=socket
StandardOutput=socket
StandardError=journal
RuntimeMaxSec=300
EOF

    # RuntimeMaxSec: einmal täglich neu, damit ein erneuertes Zertifikat ankommt
    cat >"$UNITS/pve-auto-update-web.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: Weboberfläche
After=network-online.target pve-cluster.service pve-auto-update-cmd.socket
Wants=network-online.target
Requires=pve-auto-update-cmd.socket
StartLimitIntervalSec=0

[Service]
User=$WEB_NUTZER
ExecStart=/usr/bin/python3 -I $WEB --port $WEB_PORT --api $api
LoadCredential=zert:$zert
LoadCredential=key:$key
Restart=always
RestartSec=5
RuntimeMaxSec=1d
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
SystemCallArchitectures=native
MemoryMax=256M
TasksMax=64

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload &&
        systemctl enable --now pve-auto-update-cmd.socket &&
        systemctl enable pve-auto-update-web.service &&
        systemctl restart pve-auto-update-web.service
}

installieren() {
    if ! dienste_anlegen || ! web_anlegen; then
        echo "Installation fehlgeschlagen." >&2
        return 1
    fi
    echo "Fertig. Weboberfläche: https://$(uname -n):$WEB_PORT"
}

update_laeuft() {
    case $(systemctl show -p ActiveState --value pve-auto-update.service) in
        active|activating|reloading) return 0 ;;
    esac
    return 1
}

entfernen() {
    if update_laeuft; then
        GRUND="Es läuft gerade ein Update"
        return 1
    fi
    if ! noout_entfernen || ! sperre_freigeben; then
        GRUND="Sperre oder Ceph noout ließ sich nicht aufheben"
        return 1
    fi
    for u in pve-auto-update.timer pve-auto-update-boot.service pve-auto-update-web.service \
        pve-auto-update-cmd.socket; do
        [ -f "$UNITS/$u" ] && systemctl disable --now "$u"
    done
    rm -f "$UNITS/pve-auto-update.service" "$UNITS/pve-auto-update.timer" \
        "$UNITS/pve-auto-update-boot.service" "$UNITS/pve-auto-update-web.service" \
        "$UNITS/pve-auto-update-cmd.socket" "$UNITS/pve-auto-update-cmd@.service" \
        "$KONF" "$ALT_CRON" "$ZIEL"
    rm -rf "${WEB%/*}" "$STATUS_DIR"
    if id "$WEB_NUTZER" >/dev/null 2>&1; then userdel "$WEB_NUTZER"; fi
    systemctl daemon-reload
}

# --- Alte Cron-Einträge finden, die ebenfalls ein Upgrade starten --------------

ist_upgrade_zeile() (
    set -f
    case $1 in
        \#*|'') exit 1 ;;
        *dist-upgrade*|*full-upgrade*|*"$ZIEL"*) exit 0 ;;
    esac
    for wort in $1; do
        case $wort in
            /*) [ -f "$wort" ] && grep -IEq '(dist|full)-upgrade' "$wort" && exit 0 ;;
        esac
    done
    exit 1
)

upgrade_zeilen() {
    while IFS= read -r zeile; do
        ist_upgrade_zeile "$zeile" && printf '%s\n' "$zeile"
    done
    return 0
}

crontab_stilllegen() {
    sicherung=/root/crontab-sicherung-$(date +%Y%m%d-%H%M%S)
    crontab -l >"$sicherung" || return 1
    while IFS= read -r zeile || [ -n "$zeile" ]; do
        if ist_upgrade_zeile "$zeile"; then
            printf '#%s\n' "$zeile"
        else
            printf '%s\n' "$zeile"
        fi
    done <"$sicherung" | crontab -
}

crontab_alt() { crontab -l 2>/dev/null | upgrade_zeilen; }

alte_eintraege() {
    alt=$(crontab_alt)
    if [ -n "$alt" ] && frage "Alter Cron-Eintrag" \
"In der crontab von root steht schon ein Update:

$alt

Soll ich ihn auskommentieren, damit nicht beides läuft?
Die alte crontab wird vorher in /root gesichert."; then
        crontab_stilllegen || meldung "Fehler" "Die crontab ließ sich nicht ändern."
    fi
    andere=$(for f in /etc/crontab /etc/cron.d/* /etc/cron.daily/* /etc/cron.weekly/* /etc/cron.monthly/*; do
        [ -f "$f" ] || continue
        # Gehört zu Debian und upgradet von sich aus nichts
        [ "$f" = /etc/cron.daily/apt-compat ] && continue
        [ -n "$(upgrade_zeilen <"$f")" ] && printf '%s\n' "$f"
    done)
    [ -z "$andere" ] || meldung "Bitte prüfen" \
"Auch hier scheint ein Upgrade gestartet zu werden:

$andere

Das habe ich nicht angefasst."
}

# --- LXC-Container ----------------------------------------------------------------

ct_wert() { sed -n "/^\\[/q;s/^$2: *//p" "/etc/pve/lxc/$1.conf" 2>/dev/null | head -n 1; }

# Läuft im Container. Es zählt, welche Paketverwaltung da ist, nicht der Name
# des Systems. So klappt es auch bei AlmaLinux, Rocky und anderen Ablegern.
# shellcheck disable=SC2016
CT_BEFEHL='
if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -o APT::Update::Error-Mode=any &&
    apt-get upgrade --with-new-pkgs -y -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" &&
    apt-get clean
elif command -v apk >/dev/null 2>&1; then
    apk update && apk upgrade
elif command -v dnf >/dev/null 2>&1; then
    dnf -y upgrade
elif command -v yum >/dev/null 2>&1; then
    yum -y update
elif command -v zypper >/dev/null 2>&1; then
    if grep -q tumbleweed /etc/os-release; then
        zypper --non-interactive dup
    else
        zypper --non-interactive update
    fi
    rc=$?
    # 102 und 103 heißen: erfolgreich, Neustart oder zweiter Lauf empfohlen
    case $rc in 102|103) exit 0 ;; *) exit $rc ;; esac
elif command -v pacman >/dev/null 2>&1; then
    pacman -Syu --noconfirm
else
    exit 90
fi'

# Neuen Snapshot anlegen, danach die älteren eigenen löschen
ct_snapshot() {
    neu=autoupdate_$(date +%Y%m%d_%H%M%S)
    pct snapshot "$1" "$neu" --description "Vor automatischem Update" || return 1
    pct listsnapshot "$1" | grep -o 'autoupdate_[0-9]\{8\}_[0-9]\{6\}' | grep -vx "$neu" |
        while IFS= read -r altsnap; do
            pct delsnapshot "$1" "$altsnap" </dev/null ||
                log "[WARNUNG] Container $1: alter Snapshot $altsnap nicht gelöscht."
        done
}

# Rückgabe: 0 = aktualisiert, 1 = Fehler, 2 = übersprungen
ct_aktualisieren() {
    if [ "$(pct status "$1" 2>/dev/null)" != "status: running" ]; then
        log "[INFO] Container $1 läuft hier nicht, übersprungen."
        return 2
    fi
    sperrgrund=$(ct_wert "$1" lock)
    if [ -n "$sperrgrund" ]; then
        log "[WARNUNG] Container $1 ist gesperrt ($sperrgrund), übersprungen."
        return 2
    fi
    log "--- Container $1 ($(ct_wert "$1" hostname)) ---"
    if ! ct_snapshot "$1"; then
        if [ "$CT_OHNE_SNAP" != ja ]; then
            log "[WARNUNG] Container $1: kein Snapshot möglich, übersprungen."
            return 2
        fi
        log "[WARNUNG] Container $1: kein Snapshot möglich, Update läuft trotzdem."
    fi
    timeout 1800 pct exec "$1" -- sh -c "$CT_BEFEHL" </dev/null
    rc=$?
    case $rc in
        0)  ;;
        90) log "[WARNUNG] Container $1: keine bekannte Paketverwaltung, übersprungen."
            return 2 ;;
        *)  log "[FEHLER] Container $1: Update fehlgeschlagen (Code $rc)."
            return 1 ;;
    esac
    if [ "$(pct status "$1" 2>/dev/null)" != "status: running" ]; then
        log "[FEHLER] Container $1 läuft nach dem Update nicht mehr."
        return 1
    fi
    log "[INFO] Container $1 aktualisiert."
}

# Setzt CT_ERGEBNIS. Ein Fehler hier hält das Host-Update nicht auf.
container_aktualisieren() {
    CT_ERGEBNIS=
    [ "$CT" = ja ] && [ -n "$CT_LISTE" ] && hat pct || return 0
    ct_gut=0 ct_weg=0 ct_schlecht=
    for id in $(printf '%s' "$CT_LISTE" | tr , ' '); do
        ct_aktualisieren "$id"
        case $? in
            0) ct_gut=$((ct_gut + 1)) ;;
            2) ct_weg=$((ct_weg + 1)) ;;
            *) ct_schlecht="$ct_schlecht $id" ;;
        esac
    done
    CT_ERGEBNIS=". Container: $ct_gut aktualisiert, $ct_weg übersprungen"
    [ -z "$ct_schlecht" ] || CT_ERGEBNIS="$CT_ERGEBNIS, Fehler bei$ct_schlecht"
    log "[INFO] ${CT_ERGEBNIS#. }"
}

# Je Container eine Zeile: CTDA=ID|Status|System|Name
container_liste() {
    hat pct || return 0
    pct list 2>/dev/null | awk 'NR > 1 { print $1, $2 }' | while read -r id zustand; do
        [ "$(ct_wert "$id" template)" = 1 ] && continue
        printf 'CTDA=%s|%s|%s|%s\n' "$id" "$zustand" "$(ct_wert "$id" ostype)" "$(ct_wert "$id" hostname)"
    done
}

ct_liste_gueltig() {
    [ "$1" = - ] && return 0
    case $1 in
        *[!0-9,]*|,*|*,|*,,*) return 1 ;;
    esac
    for id in $(printf '%s' "$1" | tr , ' '); do
        [ -f "/etc/pve/lxc/$id.conf" ] || return 1
    done
}

protokoll() {
    journalctl -u pve-auto-update.service -u pve-auto-update-boot.service \
        -n 200 --no-pager -o cat 2>&1
}

# --- Befehle der Weboberfläche -------------------------------------------------
# Eine Zeile hinein, Antwort heraus. Erste Zeile: "OK" oder "FEHLER <Grund>".

status_ausgeben() {
    konf_laden
    aktiv=nein
    naechster=
    if systemctl is-active --quiet pve-auto-update.timer; then
        aktiv=ja
        naechster=$(systemctl show -p NextElapseUSecRealtime --value pve-auto-update.timer)
        naechster=$(date -d "$naechster" +%s 2>/dev/null)
    fi
    laeuft=nein; update_laeuft && laeuft=ja
    cluster=nein; ist_cluster && cluster=ja
    printf '%s=%s\n' VERSION "$VERSION" KNOTEN "$KNOTEN" TYP "$(host_typ)" AKTIV "$aktiv" NAECHSTER "$naechster" \
        TAGE "$TAGE" ZEIT "$ZEIT" RHYTHMUS "$RHYTHMUS" NEUSTART "$NEUSTART" \
        LAEUFT "$laeuft" CLUSTER "$cluster" \
        LETZTER "$(cat "$STATUS_DIR/letzter-lauf" 2>/dev/null)"
    crontab_alt | sed 's/^/ALTCRON=/'
    if hat pct; then
        printf '%s=%s\n' CT "$CT" CT_LISTE "$CT_LISTE" CT_OHNE_SNAP "$CT_OHNE_SNAP"
        container_liste
    fi
}

anfrage() {
    IFS= read -r zeile || return 1
    set -f
    # shellcheck disable=SC2086
    set -- $zeile
    set +f
    befehl=${1:-}
    case $befehl in
        status)    echo OK; status_ausgeben ;;
        pruefen)   echo OK; pruefen || : ;;
        protokoll) echo OK; protokoll ;;
        setzen)
            if [ $# -ne 5 ] || ! tage_gueltig "$2" || ! zeit_gueltig "$3" ||
                ! rhythmus_text "$4" >/dev/null; then
                echo "FEHLER Ungültige Eingabe"; return 0
            fi
            case $5 in ja|nein) ;; *) echo "FEHLER Ungültige Eingabe"; return 0 ;; esac
            konf_laden
            TAGE=$2 ZEIT=$3 RHYTHMUS=$4 NEUSTART=$5
            if zeitplan_setzen >&2; then echo OK; else echo "FEHLER Zeitplan nicht gespeichert"; fi ;;
        container)
            if [ $# -ne 4 ] || ! ct_liste_gueltig "$3"; then
                echo "FEHLER Ungültige Eingabe"; return 0
            fi
            case $2,$4 in ja,ja|ja,nein|nein,ja|nein,nein) ;;
                *) echo "FEHLER Ungültige Eingabe"; return 0 ;; esac
            konf_laden
            CT=$2 CT_LISTE=${3#-} CT_OHNE_SNAP=$4
            if konf_schreiben >&2; then echo OK; else echo "FEHLER Auswahl nicht gespeichert"; fi ;;
        aus)
            if zeitplan_aus >&2; then echo OK; else echo "FEHLER Zeitplan nicht abgeschaltet"; fi ;;
        starten)
            if update_laeuft; then echo "FEHLER Es läuft bereits ein Update"
            elif systemctl start --no-block pve-auto-update.service >&2; then echo OK
            else echo "FEHLER Update nicht gestartet"; fi ;;
        altcron)
            if crontab_stilllegen >&2; then echo OK; else echo "FEHLER crontab nicht geändert"; fi ;;
        entfernen)
            # Eigener Dienst, weil dabei auch die Weboberfläche gestoppt wird
            if update_laeuft; then echo "FEHLER Es läuft gerade ein Update"
            elif systemd-run --quiet --collect --on-active=3 "$ZIEL" --entfernen >&2; then echo OK
            else echo "FEHLER Entfernen nicht gestartet"; fi ;;
        *) echo "FEHLER Unbekannter Befehl" ;;
    esac
}

# --- Menü ----------------------------------------------------------------------

TITEL="Proxmox Auto-Update"

# LC_ALL=C würde die Umlaute im Menü zerstören
wt()      { LC_ALL=C.UTF-8 whiptail --backtitle "$TITEL - $KNOTEN" "$@"; }
wt_wahl() { wt "$@" 3>&1 1>&2 2>&3; }
frage()   { wt --title "$1" --yes-button Ja --no-button Nein --yesno "$2" 18 76; }

an() { case ",$TAGE," in *",$1,"*) echo ON ;; *) echo OFF ;; esac; }

meldung() {
    # Mit Bildlauf liegt der Fokus auf dem Text, Enter greift dann erst nach Tab
    if [ "$(printf '%s\n' "$2" | fold -w 70 | wc -l)" -gt 13 ]; then
        wt --title "$1 (Pfeiltasten: blättern, Tab + Enter: schließen)" \
            --scrolltext --msgbox "$2" 20 76
    else
        wt --title "$1" --msgbox "$2" 20 76
    fi
}

menue_zeitplan() {
    neu=$(wt_wahl --title "Wochentage" --ok-button Weiter --cancel-button Abbrechen \
        --separate-output --checklist \
        "An welchen Tagen? (Leertaste wählt aus)" 16 60 7 \
        Mon Montag "$(an Mon)" Tue Dienstag "$(an Tue)" Wed Mittwoch "$(an Wed)" \
        Thu Donnerstag "$(an Thu)" Fri Freitag "$(an Fri)" Sat Samstag "$(an Sat)" \
        Sun Sonntag "$(an Sun)") || return 0
    if [ -z "$neu" ]; then
        meldung "Kein Tag gewählt" "Bitte mindestens einen Wochentag auswählen."
        return 0
    fi
    neu=$(printf '%s\n' "$neu" | paste -sd, -)

    zeit=$ZEIT
    while :; do
        zeit=$(wt_wahl --title "Uhrzeit" --ok-button Weiter --cancel-button Abbrechen \
            --inputbox "Um wie viel Uhr? (HH:MM, zum Beispiel 03:00)" 10 60 "$zeit") || return 0
        zeit_gueltig "$zeit" && break
        meldung "Ungültige Uhrzeit" "Bitte im Format HH:MM eingeben, zum Beispiel 03:00."
    done

    rhythmus=$(wt_wahl --title "Wie oft?" --ok-button Weiter --cancel-button Abbrechen \
        --default-item "$RHYTHMUS" --menu "In welchen Wochen?" 12 60 3 \
        woche "$(rhythmus_text woche)" \
        zwei "$(rhythmus_text zwei)" \
        monat "$(rhythmus_text monat)") || return 0

    if frage "Neustart" \
"Soll der Host nach dem Update automatisch neu starten, wenn es nötig ist?

$(if hat pveversion; then
    echo "Vorher wird geprüft, ob Cluster und Speicher in Ordnung sind und kein
Backup läuft. Gäste, die nicht per HA umziehen, gehen dabei kurz aus."
else
    echo "Vorher wird geprüft, ob der Speicher in Ordnung ist und kein Backup,
keine Prüfung und keine Garbage Collection läuft."
fi)"; then
        reboot=ja
    elif [ $? -eq 1 ]; then
        reboot=nein
    else
        return 0
    fi

    frage "Übernehmen?" \
"Tage:      $(tage_deutsch "$neu")
Uhrzeit:   $zeit
Rhythmus:  $(rhythmus_text "$rhythmus")
Neustart:  $reboot (nur bei Bedarf)" || return 0

    TAGE=$neu ZEIT=$zeit NEUSTART=$reboot RHYTHMUS=$rhythmus
    if ! ausgabe=$(zeitplan_setzen 2>&1); then
        meldung "Fehler" "Einrichten fehlgeschlagen:

$ausgabe"
        return 0
    fi
    alte_eintraege
    hinweis=
    ist_cluster && hinweis="

Das gilt nur für diesen Knoten. Bitte auf den anderen Knoten auch einrichten."
    meldung "Fertig" "Der Zeitplan ist aktiv.$hinweis"
}

menue_status() {
    if systemctl is-active --quiet pve-auto-update.timer; then
        meldung "Status" \
"Zeitplan:  aktiv
Tage:      $(tage_deutsch "$TAGE")
Uhrzeit:   $ZEIT
Rhythmus:  $(rhythmus_text "$RHYTHMUS")
Neustart:  $NEUSTART (nur bei Bedarf)
Nächster:  $(systemctl show -p NextElapseUSecRealtime --value pve-auto-update.timer)"
    else
        meldung "Status" "Es ist kein Zeitplan aktiv."
    fi
}

menue_jetzt() {
    if ! [ -f "$UNITS/pve-auto-update.service" ]; then
        meldung "Noch nicht eingerichtet" "Bitte zuerst den Zeitplan einrichten."
        return 0
    fi
    frage "Jetzt aktualisieren?" \
"Das Update startet sofort im Hintergrund.

Neustart bei Bedarf: $NEUSTART" || return 0
    if systemctl start --no-block pve-auto-update.service; then
        meldung "Gestartet" "Den Verlauf siehst du im Menü unter Protokoll."
    else
        meldung "Fehler" "Das Update ließ sich nicht starten."
    fi
}

menue() {
    hat whiptail || { echo "whiptail fehlt: apt install whiptail" >&2; return 1; }
    hat pveversion || hat proxmox-backup-manager ||
        { echo "Weder Proxmox VE noch Backup Server gefunden." >&2; return 1; }
    while :; do
        konf_laden
        wahl=$(wt_wahl --title "$TITEL" --ok-button Auswählen --cancel-button Beenden \
            --menu "Was möchtest du tun?" 17 66 6 \
            1 "Zeitplan einrichten oder ändern" \
            2 "Status anzeigen" \
            3 "Prüfen, ob ein Neustart möglich wäre" \
            4 "Jetzt aktualisieren" \
            5 "Protokoll anzeigen" \
            6 "Automatik entfernen") || return 0
        case $wahl in
            1) menue_zeitplan ;;
            2) menue_status ;;
            3) meldung "Prüfung" "$(pruefen)" ;;
            4) menue_jetzt ;;
            5) meldung "Protokoll" "$(protokoll)" ;;
            6) frage "Entfernen?" "Zeitplan, Weboberfläche, Dienste und Einstellungen löschen?" || continue
               if entfernen >/dev/null 2>&1; then
                   meldung "Entfernt" "Die Automatik ist vollständig entfernt."
                   return 0
               else
                   meldung "Nicht entfernt" "$GRUND."
               fi ;;
        esac
    done
}

# --- Start ---------------------------------------------------------------------

# Ohne Angabe: im Terminal das Menü, sonst (alter Cron-Eintrag) der Update-Lauf
art=${1:-}
if [ -z "$art" ]; then
    if [ -t 0 ] && [ -t 1 ]; then art=--menue; else art=--lauf; fi
fi

case $art in
    --menue|--lauf|--pruefen|--nach-neustart|--installieren|--entfernen|--anfrage) ;;
    *) echo "Aufruf: $0 [--lauf|--pruefen|--nach-neustart|--installieren|--entfernen]" >&2; exit 2 ;;
esac

[ "$(id -u)" -eq 0 ] || { echo "Bitte als root ausführen." >&2; exit 1; }

case $art in
    --menue)         menue; exit ;;
    --pruefen)       pruefen; exit ;;
    --nach-neustart) nach_neustart; exit ;;
    --installieren)  installieren; exit ;;
    --anfrage)       anfrage; exit ;;
    --entfernen)     entfernen || { echo "$GRUND." >&2; exit 1; }
                     echo "Vollständig entfernt."; exit ;;
esac

# Nicht doppelt laufen lassen
exec 9>/run/pve-auto-update.lock
flock -n 9 || { log "[FEHLER] Läuft bereits."; exit 1; }

# Merkt sich das Ergebnis für die Anzeige
ergebnis() {
    mkdir -p "$STATUS_DIR" && printf '%s %s\n' "$(date +%s)" "$1$CT_ERGEBNIS" >"$STATUS_DIR/letzter-lauf"
}

konf_laden
CT_ERGEBNIS=
# Container zuerst: Startet der Host danach neu, laufen sie gleich mit den
# neuen Bibliotheken. Ohne vollständigen Cluster passiert gar nichts.
if cluster_ok; then container_aktualisieren; fi
if ! aktualisieren; then
    ergebnis "Fehler beim Update, siehe Protokoll"
    exit 1
fi
if ! neustart_noetig; then
    log "[INFO] Kein Neustart nötig."
    ergebnis "Erfolgreich, kein Neustart nötig"
elif [ "$NEUSTART" = nein ]; then
    log "[WARNUNG] Neustart nötig, automatischer Neustart ist aber abgeschaltet."
    ergebnis "Erfolgreich, Neustart steht noch aus"
else
    ergebnis "Erfolgreich, Neustart eingeleitet"
    neu_starten
    rc=$?
    [ "$rc" -eq 75 ] && ergebnis "Erfolgreich, Neustart verschoben: $GRUND"
    [ "$rc" -eq 1 ] && ergebnis "Neustart fehlgeschlagen, siehe Protokoll"
    exit "$rc"
fi
