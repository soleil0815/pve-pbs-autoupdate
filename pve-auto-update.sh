#!/bin/sh
# ==============================================================================
# pve-auto-update.sh - scheduled updates for Proxmox VE and Proxmox Backup Server,
#                      restart only if needed and only if it is safe
# ==============================================================================
# Usage:
#   pve-auto-update.sh                  setup menu (in a terminal)
#   pve-auto-update.sh --run            update, then restart if needed (timer)
#   pve-auto-update.sh --check          show the restart checks, changes nothing
#   pve-auto-update.sh --after-restart  clean up after the restart (service)
#   pve-auto-update.sh --news           look for a new version, tell root once (timer)
#   pve-auto-update.sh --test-mail      send a test mail to root
#   pve-auto-update.sh --self-update    install the newest version of this tool
#   pve-auto-update.sh --update-all     the same, then bring the other cluster nodes up to date
#   pve-auto-update.sh --spread         bring the other cluster nodes to the version of this one
#   pve-auto-update.sh --spread all     the same, and install it where it is missing
#   pve-auto-update.sh --push NODE      install this version on another cluster node
#   pve-auto-update.sh --take-over DIR  install the files in DIR (called by --push over SSH)
#   pve-auto-update.sh --install        create the services and the web interface
#   pve-auto-update.sh --uninstall      remove everything
#   pve-auto-update.sh --request        one command from the web interface (socket)
#
# Web interface: https://<host>:8016. In a cluster, one node shows and changes all of them.
# Log: journalctl -u pve-auto-update.service
#
# Exit codes: 0 = ok, 1 = error, 2 = wrong usage, 75 = restart postponed
# ==============================================================================

# SPDX-License-Identifier: AGPL-3.0-only
# https://github.com/soleil0815/pve-pbs-autoupdate

VERSION=0.7.0

set -u
ENV_LANG=${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
LC_ALL=C
DEBIAN_FRONTEND=noninteractive
HOME=/root
export PATH LC_ALL DEBIAN_FRONTEND HOME

# How many minutes to wait until a restart is safe
WAIT_MIN=60

# Seconds between the end of the boot and the report, so that guests can come up
MAIL_DELAY=${MAIL_DELAY:-60}

# Seconds to wait before asking whether the new web interface is running
SETTLE=${SETTLE:-10}

NODE=$(uname -n | cut -d. -f1)
STATE_DIR=/var/lib/pve-auto-update
NOOUT_MARK=$STATE_DIR/noout-set
LOCK=/etc/pve/priv/pve-auto-update.lock    # applies to the whole cluster

REPORT=$STATE_DIR/report
BOOT_ID=/proc/sys/kernel/random/boot_id
CT_RESULT_EN='' CT_RESULT_DE=''

SELF=/usr/local/bin/pve-auto-update.sh
CONF=/etc/pve-auto-update.conf
UNITS=/etc/systemd/system
WEB=/usr/local/lib/pve-auto-update/web.py
WEB_USER=pve-auto-update
WEB_PORT=8016
REPO=soleil0815/pve-pbs-autoupdate
MEMBERS=/etc/pve/.members
NOTIFY=/usr/share/perl5/PVE/Notify.pm       # the notification system of Proxmox VE
TEMPLATES=/usr/share/pve-manager/templates/default
OLD_CRON=/etc/cron.d/pve-auto-update       # from a version before the first release

has() { command -v "$1" >/dev/null 2>&1; }

# --- Settings and language -----------------------------------------------------

conf_raw() { [ -f "$CONF" ] && sed -n "s/^$1=//p" "$CONF" | tail -n 1; }

# conf_get KEY OLD_KEY DEFAULT - version 0.1.0 used German keys and values
conf_get() {
    value=$(conf_raw "$1")
    [ -n "$value" ] || value=$(conf_raw "$2")
    case $value in
        ja) value=yes ;; nein) value=no ;;
        woche) value=weekly ;; zwei) value=twice ;; monat) value=monthly ;;
    esac
    printf '%s\n' "${value:-$3}"
}

conf_load() {
    DAYS=$(conf_get DAYS TAGE Sun)
    TIME=$(conf_get TIME ZEIT 03:00)
    RHYTHM=$(conf_get RHYTHM RHYTHMUS weekly)
    RESTART=$(conf_get RESTART NEUSTART yes)
    NEWS=$(conf_get NEWS NEWS yes)
    MAIL=$(conf_get MAIL MAIL always)
    # Installations from before 0.6.0 keep the mail to root, their matchers are made for it
    if ! can_notify || [ -f "$CONF" ]; then VIA=root; else VIA=proxmox; fi
    VIA=$(conf_get VIA VIA "$VIA")
    TO=$(conf_get TO TO '')
    CT=$(conf_get CT CT no)
    CT_LIST=$(conf_get CT_LIST CT_LISTE '')
    CT_NO_SNAP=$(conf_get CT_NO_SNAP CT_OHNE_SNAP no)
}

# Only Proxmox VE lets others send a notification with a type of their own
can_notify() { [ -f "$NOTIFY" ] && [ -d "$TEMPLATES" ]; }

conf_save() {
    printf '%s=%s\n' LANGUAGE "$L" DAYS "$DAYS" TIME "$TIME" RHYTHM "$RHYTHM" RESTART "$RESTART" \
        NEWS "$NEWS" MAIL "$MAIL" VIA "$VIA" TO "$TO" CT "$CT" CT_LIST "$CT_LIST" CT_NO_SNAP "$CT_NO_SNAP" >"$CONF.new" &&
        mv "$CONF.new" "$CONF"
}

# The language last used to save settings; before that the one of the system
detect_language() {
    L=$(conf_raw LANGUAGE)
    case $L in de|en) return 0 ;; esac
    if [ -n "$(conf_raw TAGE)" ]; then L=de; return 0; fi    # 0.1.0 was German only
    [ -n "$ENV_LANG" ] || ENV_LANG=$(sed -n 's/^LANG="\{0,1\}//p' /etc/default/locale 2>/dev/null | tail -n 1)
    case $ENV_LANG in de*) L=de ;; *) L=en ;; esac
}
detect_language

# m ENGLISH GERMAN - prints the text in the current language
m() { if [ "$L" = de ]; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }

# log LEVEL ENGLISH GERMAN
log() { printf '%s %s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$(m "$2" "$3")"; }

# Remembers why something is not possible, in both languages
REASON_EN='' REASON_DE=''
because() { REASON_EN=$1 REASON_DE=$2; }
reason()  { m "$REASON_EN" "$REASON_DE"; }

# --- Checks: return 0 = fine, otherwise the reason is set ----------------------

is_cluster() { [ -f /etc/pve/corosync.conf ]; }
is_ceph()    { [ -f /etc/pve/ceph.conf ] && has ceph; }
has_osds()   { ls -d /var/lib/ceph/osd/ceph-* >/dev/null 2>&1; }

cluster_ok() {
    is_cluster || return 0
    timeout 30 pvecm status 2>/dev/null | awk '
        /^Expected votes:/ { e = $3 }
        /^Total votes:/    { t = $3 }
        END { exit !(e > 0 && e == t) }' && return 0
    because "The cluster is not complete" "Cluster ist nicht vollständig"
    return 1
}

tasks_ok() {
    # Open consoles do not count, backups, migrations and so on do
    # Only root: a process inside a container must not be able to hold up the restart
    running=$(pgrep -u root -af '^task UPID:' |
        grep -Ev ':(vncproxy|vncshell|termproxy|spiceproxy|spiceshell):')
    if [ -n "$running" ]; then
        because "Proxmox tasks are still running (backup, migration or similar)" \
            "Es laufen noch Proxmox-Tasks (Backup, Migration o. Ä.)"
        return 1
    fi
    # Backup Server: tasks are not separate processes there
    has proxmox-backup-manager || return 0
    if ! list=$(timeout 60 proxmox-backup-manager task list --output-format json-pretty 2>/dev/null); then
        because "The Backup Server does not answer" "Backup Server antwortet nicht"
        return 1
    fi
    if printf '%s\n' "$list" | grep '"upid"' | grep -qv ':termproxy:'; then
        because "Tasks are still running on the Backup Server (backup, verification or similar)" \
            "Auf dem Backup Server laufen noch Tasks (Backup, Prüfung o. Ä.)"
        return 1
    fi
    return 0
}

ceph_ok() {
    is_ceph || return 0
    health=$(timeout 30 ceph health 2>/dev/null | head -n 1)
    case $health in
        HEALTH_OK*) return 0 ;;
    esac
    because "Ceph is not healthy: ${health:-no answer}" "Ceph ist nicht gesund: ${health:-keine Antwort}"
    return 1
}

zfs_ok() {
    has zpool || return 0
    health=$(timeout 60 zpool status -x 2>&1)
    case $health in
        *"all pools are healthy"*|*"no pools available"*) return 0 ;;
    esac
    because "ZFS reports a problem or a running resilver" \
        "ZFS meldet ein Problem oder ein laufendes Resilvering"
    return 1
}

san_ok() {
    # iSCSI/SAN: block storages in use must be reachable
    if has pvesm; then
        gone=$(timeout 120 pvesm status 2>/dev/null |
            awk '$2 ~ /^(iscsi|iscsidirect|lvm|zfs)$/ && $3 == "inactive" { print $1 }' | tr '\n' ' ')
        if [ -n "$gone" ]; then
            because "Storage not reachable: $gone" "Speicher nicht erreichbar: $gone"
            return 1
        fi
    fi
    # Multipath: no path may have failed
    if has multipath && timeout 60 multipath -ll 2>/dev/null |
        grep -Eqw 'failed|faulty'; then
        because "At least one multipath path has failed" "Mindestens ein Multipath-Pfad ist ausgefallen"
        return 1
    fi
    return 0
}

# Does this host have it at all? Only then it is shown.
present() {
    case $1 in
        cluster_ok) is_cluster ;;
        ceph_ok)    is_ceph ;;
        zfs_ok)
            has zpool || return 1
            case $(timeout 60 zpool list -H 2>&1) in
                *"no pools available"*) return 1 ;;
            esac ;;
        san_ok)
            has pvesm && timeout 120 pvesm status 2>/dev/null |
                awk '$2 ~ /^(iscsi|iscsidirect|lvm|zfs)$/ && $3 != "disabled" { f = 1 }
                     END { exit !f }' && return 0
            has multipath && [ -n "$(timeout 60 multipath -ll 2>/dev/null)" ] ;;
        *) return 0 ;;
    esac
}

host_type() {
    if has pveversion && has proxmox-backup-manager; then echo both
    elif has pveversion; then echo pve
    else echo pbs; fi
}

ready() { cluster_ok && tasks_ok && ceph_ok && zfs_ok && san_ok; }

# --- Cluster-wide lock: only one node restarts at a time -----------------------

lock_take() {
    is_cluster || return 0
    if mkdir "$LOCK" 2>/dev/null; then
        printf '%s\n' "$NODE" >"$LOCK/node" && return 0
    fi
    owner=$(cat "$LOCK/node" 2>/dev/null)
    [ "$owner" = "$NODE" ] && return 0
    because "Restart lock held by ${owner:-unknown} ($LOCK)" \
        "Neustart-Sperre belegt durch ${owner:-unbekannt} ($LOCK)"
    return 1
}

lock_mine() { is_cluster && [ "$(cat "$LOCK/node" 2>/dev/null)" = "$NODE" ]; }

lock_release() {
    lock_mine || return 0
    rm -f "$LOCK/node" && rmdir "$LOCK"
}

# --- Ceph: noout only for this host --------------------------------------------

noout_set() {
    is_ceph && has_osds || return 0
    mkdir -p "$STATE_DIR" && : >"$NOOUT_MARK" || return 1
    timeout 30 ceph osd set-group noout "$NODE"
}

noout_unset() {
    [ -f "$NOOUT_MARK" ] || return 0
    timeout 30 ceph osd unset-group noout "$NODE" && rm -f "$NOOUT_MARK"
}

# --- Is a restart needed? ------------------------------------------------------

restart_needed() {
    if [ -f /run/reboot-required ]; then
        log "[INFO]" "The system asks for a restart." "System meldet: Neustart erforderlich."
        return 0
    fi
    # A pinned kernel takes precedence over the newest installed one
    if [ -s /etc/kernel/proxmox-boot-pin ]; then
        wanted=$(cat /etc/kernel/proxmox-boot-pin)
    else
        # shellcheck disable=SC2012
        wanted=$(ls -v /boot/vmlinuz-*-pve 2>/dev/null | tail -n 1 | sed 's/.*vmlinuz-//')
    fi
    current=$(uname -r)
    [ -n "$wanted" ] && [ "$wanted" != "$current" ] || return 1
    log "[INFO]" "Kernel running: $current, wanted: $wanted" "Kernel läuft: $current, vorgesehen: $wanted"
    return 0
}

# --- Modes ---------------------------------------------------------------------

check() {
    failed=0
    for c in cluster_ok tasks_ok ceph_ok zfs_ok san_ok; do
        present "$c" || continue
        if "$c"; then
            log "[OK]" "$c" "$c"
        else
            log "[ERROR]" "$c: $REASON_EN" "$c: $REASON_DE"
            failed=1
        fi
    done
    restart_needed || log "[INFO]" "No restart needed." "Kein Neustart nötig."
    return "$failed"
}

after_restart() {
    clean_up
    rc=$?
    report_waiting || return "$rc"
    # Right after the boot the mail can get lost: network, name server or mail
    # target may not be ready, for example because they run in a guest of this host.
    timeout 900 systemctl is-system-running --wait >/dev/null 2>&1
    sleep "$MAIL_DELAY"
    report_after_restart "$rc"
    return "$rc"
}

# Is there a report of a run that restarted this host? Only if it really was a restart.
report_waiting() {
    [ -f "$REPORT.restart" ] && [ "$(cat "$REPORT.restart")" != "$(cat "$BOOT_ID")" ]
}

# Sends it. mv makes sure that only one process does, a new run may be faster.
report_after_restart() {
    report_waiting && mv "$REPORT.restart" "$REPORT.sending" 2>/dev/null || return 0
    rm -f "$REPORT.sending"
    conf_load
    # Keep the part about the containers
    CT_RESULT_EN=$(sed -n '2s/^Successful, restarting//p' "$STATE_DIR/last-run")
    CT_RESULT_DE=$(sed -n '3s/^Erfolgreich, Neustart eingeleitet//p' "$STATE_DIR/last-run")
    since=$(uptime -s)
    kernel=$(uname -r)
    {
        printf '\n'
        m "Back since $since with kernel $kernel" "Wieder da seit $since mit Kernel $kernel"
    } >>"$REPORT"
    if [ "$1" -eq 0 ]; then
        result "Successful, restarted" "Erfolgreich, neu gestartet"
    else
        result "Restarted, but cleaning up failed" "Neu gestartet, aber Aufräumen gescheitert"
        report_problem
    fi
    report_send
}

# Lets go of the lock and Ceph noout once the cluster is complete again
clean_up() {
    [ -f "$NOOUT_MARK" ] || is_cluster || return 0
    i=0
    while [ "$i" -lt "$WAIT_MIN" ]; do
        if cluster_ok; then
            [ -f "$NOOUT_MARK" ] || lock_mine || return 0
            if noout_unset && lock_release; then
                log "[INFO]" "The node is back, lock released." "Knoten ist zurück, Sperre freigegeben."
                return 0
            fi
        fi
        i=$((i + 1))
        sleep 60
    done
    log "[ERROR]" "Cleaning up after the restart failed, please have a look." \
        "Aufräumen nach dem Neustart gescheitert, bitte nachsehen."
    return 1
}

update_host() {
    log "===" "Updating $NODE" "Aktualisiere $NODE"
    cluster_ok || { log "[ERROR]" "$REASON_EN, stopping." "$REASON_DE, Abbruch."; return 1; }

    apt-get update -o APT::Update::Error-Mode=any || {
        log "[ERROR]" "Package lists not updated, stopping." "Paketlisten nicht aktualisiert, Abbruch."
        return 1
    }

    apt-get dist-upgrade -y \
        -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" || {
        log "[ERROR]" "Upgrade failed, no restart." "Upgrade fehlgeschlagen, kein Neustart."
        return 1
    }

    apt-get autoremove -y || log "[WARN]" "autoremove failed." "autoremove fehlgeschlagen."
    apt-get clean
    log "===" "Update finished" "Update abgeschlossen"
}

restart_host() {
    i=0
    while :; do
        # Check once more after taking the lock
        if ready && lock_take; then
            ready && break
            lock_release
        fi
        if [ "$i" -ge "$WAIT_MIN" ]; then
            log "[WARN]" "Restart postponed: $REASON_EN" "Neustart verschoben: $REASON_DE"
            return 75
        fi
        [ "$i" -eq 0 ] && log "[INFO]" "Waiting: $REASON_EN" "Warte: $REASON_DE"
        i=$((i + 1))
        sleep 60
    done

    if ! noout_set; then
        log "[ERROR]" "Ceph noout not set, no restart." "Ceph noout nicht gesetzt, kein Neustart."
        noout_unset
        lock_release
        return 1
    fi

    log "[INFO]" "Restarting now." "Neustart wird eingeleitet."
    shutdown -r now && return 0
    log "[ERROR]" "shutdown failed." "shutdown fehlgeschlagen."
    noout_unset
    lock_release
    return 1
}

# --- Schedule ------------------------------------------------------------------

time_valid() {
    case $1 in
        [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;;
    esac
    return 1
}

days_valid() {
    [ -n "$1" ] || return 1
    rest=$1,
    while [ -n "$rest" ]; do
        case ${rest%%,*} in
            Mon|Tue|Wed|Thu|Fri|Sat|Sun) rest=${rest#*,} ;;
            *) return 1 ;;
        esac
    done
}

rhythm_text() {
    case $1 in
        weekly)  m "every week" "jede Woche" ;;
        twice)   m "1st and 3rd week of the month" "1. und 3. Woche im Monat" ;;
        monthly) m "1st week of the month" "1. Woche im Monat" ;;
        *) return 1 ;;
    esac
}

calendar() {
    case $RHYTHM in
        twice)   echo "$DAYS *-*-01..07,15..21 $TIME:00" ;;
        monthly) echo "$DAYS *-*-01..07 $TIME:00" ;;
        *)       echo "$DAYS *-*-* $TIME:00" ;;
    esac
}

days_text() {
    if [ "$L" = de ]; then
        printf '%s' "$1" | sed 's/Mon/Mo/;s/Tue/Di/;s/Wed/Mi/;s/Thu/Do/;s/Fri/Fr/;s/Sat/Sa/;s/Sun/So/;s/,/, /g'
    else
        printf '%s' "$1" | sed 's/,/, /g'
    fi
}

yes_no() { if [ "$1" = yes ]; then m yes ja; else m no nein; fi; }

# --- Install and uninstall -----------------------------------------------------

# Services needed for the update and for cleaning up
units_core() {
    if ! [ "$0" -ef "$SELF" ]; then
        install -m 755 "$0" "$SELF" || return 1
    fi

    cat >"$UNITS/pve-auto-update.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: update run
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF --run
SuccessExitStatus=75
EOF

    # Type=exec, so that waiting for the cluster does not hold up the boot
    cat >"$UNITS/pve-auto-update-boot.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: clean up after a restart
After=network-online.target pve-cluster.service corosync.service
Wants=network-online.target

[Service]
Type=exec
ExecStart=$SELF --after-restart

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload && systemctl enable pve-auto-update-boot.service
}

# Looks for a new version once a day
units_news() {
    cat >"$UNITS/pve-auto-update-news.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: look for a new version
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF --news
EOF
    cat >"$UNITS/pve-auto-update-news.timer" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: look for a new version once a day

[Timer]
OnCalendar=*-*-* 08:00:00
RandomizedDelaySec=4h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable --now pve-auto-update-news.timer
}

# Takes over DAYS, TIME, RHYTHM and RESTART and switches the schedule on
schedule_on() {
    units_core || return 1
    conf_save || return 1
    cat >"$UNITS/pve-auto-update.timer" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: schedule

[Timer]
OnCalendar=$(calendar)
Persistent=false

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload &&
        systemctl enable pve-auto-update.timer &&
        systemctl restart pve-auto-update.timer || return 1
    rm -f "$OLD_CRON"
}

schedule_off() {
    [ -f "$UNITS/pve-auto-update.timer" ] || return 0
    systemctl disable --now pve-auto-update.timer
}

# The web server runs without root rights. Commands go through a socket to
# "--request", which only accepts a fixed list of validated commands.
units_web() {
    if has pveversion; then
        api=8006
        cert=/etc/pve/local/pveproxy-ssl.pem; key=/etc/pve/local/pveproxy-ssl.key
        if ! [ -f "$cert" ] || ! [ -f "$key" ]; then
            cert=/etc/pve/local/pve-ssl.pem; key=/etc/pve/local/pve-ssl.key
        fi
    else
        api=8007
        cert=/etc/proxmox-backup/proxy.pem; key=/etc/proxmox-backup/proxy.key
    fi
    [ -f "$cert" ] && [ -f "$key" ] || { m "Certificate missing: $cert" "Zertifikat fehlt: $cert" >&2; return 1; }
    [ -f "$WEB" ] || { m "Web interface missing: $WEB" "Weboberfläche fehlt: $WEB" >&2; return 1; }

    id "$WEB_USER" >/dev/null 2>&1 ||
        useradd --system --no-create-home --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$WEB_USER" || return 1

    cat >"$UNITS/pve-auto-update-cmd.socket" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: commands of the web interface

[Socket]
ListenStream=/run/pve-auto-update.sock
SocketUser=$WEB_USER
SocketMode=0600
Accept=yes
MaxConnections=8

[Install]
WantedBy=sockets.target
EOF

    cat >"$UNITS/pve-auto-update-cmd@.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: run a command
CollectMode=inactive-or-failed

[Service]
Type=exec
ExecStart=$SELF --request
StandardInput=socket
StandardOutput=socket
StandardError=journal
RuntimeMaxSec=300
EOF

    # RuntimeMaxSec: restarts once a day to pick up a renewed certificate
    cat >"$UNITS/pve-auto-update-web.service" <<EOF || return 1
[Unit]
Description=Proxmox Auto-Update: web interface
After=network-online.target pve-cluster.service pve-auto-update-cmd.socket
Wants=network-online.target
Requires=pve-auto-update-cmd.socket
StartLimitIntervalSec=0

[Service]
User=$WEB_USER
ExecStart=/usr/bin/python3 -I $WEB --port $WEB_PORT --api $api
LoadCredential=cert:$cert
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

install_all() {
    # Settings of version 0.1.0: write them with the new names
    if [ -n "$(conf_raw TAGE)" ]; then conf_load; conf_save || return 1; fi
    if ! units_core || ! units_news || ! units_web; then
        m "Installation failed." "Installation fehlgeschlagen." >&2
        return 1
    fi
    rm -f "$STATE_DIR/self-update"
    m "Done. Web interface: https://$(uname -n):$WEB_PORT" "Fertig. Weboberfläche: https://$(uname -n):$WEB_PORT"
}

update_running() {
    case $(systemctl show -p ActiveState --value pve-auto-update.service) in
        active|activating|reloading) return 0 ;;
    esac
    return 1
}

uninstall() {
    if update_running; then
        because "An update is running" "Es läuft gerade ein Update"
        return 1
    fi
    if ! noout_unset || ! lock_release; then
        because "The lock or Ceph noout could not be removed" "Sperre oder Ceph noout ließ sich nicht aufheben"
        return 1
    fi
    for u in pve-auto-update.timer pve-auto-update-news.timer pve-auto-update-boot.service pve-auto-update-web.service \
        pve-auto-update-cmd.socket; do
        [ -f "$UNITS/$u" ] && systemctl disable --now "$u"
    done
    rm -f "$UNITS/pve-auto-update.service" "$UNITS/pve-auto-update.timer" \
        "$UNITS/pve-auto-update-boot.service" "$UNITS/pve-auto-update-web.service" \
        "$UNITS/pve-auto-update-cmd.socket" "$UNITS/pve-auto-update-cmd@.service" \
        "$UNITS/pve-auto-update-news.service" "$UNITS/pve-auto-update-news.timer" \
        "$CONF" "$OLD_CRON" "$SELF"
    rm -f "$TEMPLATES/pve-auto-update-subject.txt.hbs" "$TEMPLATES/pve-auto-update-body.txt.hbs" \
        "$TEMPLATES/pve-auto-update-body.html.hbs"
    rm -rf "${WEB%/*}" "$STATE_DIR"
    if id "$WEB_USER" >/dev/null 2>&1; then userdel "$WEB_USER"; fi
    systemctl daemon-reload
}

# --- New versions of this tool -------------------------------------------------

# Prints the newer version, if one is known
new_version() {
    known=$(cat "$STATE_DIR/newest" 2>/dev/null)
    [ -n "$known" ] && is_newer "$known" "$VERSION" && printf '%s\n' "$known"
}

# is_newer A B - is version A newer than B?
is_newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]; }

# fetch URL FILE
fetch() {
    if has curl; then
        curl -fsS --proto '=https' --max-time 60 --max-filesize 2000000 -o "$2" "$1" 2>/dev/null
    else
        wget -q --https-only --timeout=60 --tries=1 -O "$2" "$1" 2>/dev/null
    fi
}

# Asks GitHub for the newest release. Only reads the version number.
# A release only exists after the tests on GitHub have passed.
look_for_version() {
    answer=$(mktemp) || return 1
    fetch "https://api.github.com/repos/$REPO/releases/latest" "$answer"
    newest=$(grep -o '"tag_name": *"v[0-9]\{1,4\}\.[0-9]\{1,4\}\.[0-9]\{1,4\}"' "$answer" |
        head -n 1 | sed 's/.*"v\(.*\)"/\1/')
    rm -f "$answer"
    [ -n "$newest" ] && mkdir -p "$STATE_DIR" && printf '%s\n' "$newest" >"$STATE_DIR/newest"
}

# Installs the newest release. Started with the button in the web interface or by
# hand, never by itself. Everything comes from the tag of that version.
self_update() {
    rm -f "$STATE_DIR/self-update"
    look_for_version || { self_update_failed "GitHub cannot be reached" "GitHub ist nicht erreichbar"; return 1; }
    target=$(new_version) || {
        m "Version $VERSION is the newest one." "Version $VERSION ist die neueste."
        return 0
    }
    work=$(mktemp -d) || return 1
    trap 'rm -rf "$work"' EXIT
    mkdir "$work/new" "$work/old"
    for file in install.sh pve-auto-update.sh web.py; do
        fetch "https://raw.githubusercontent.com/$REPO/v$target/$file" "$work/new/$file" || {
            self_update_failed "Download of $file failed" "Download von $file fehlgeschlagen"
            return 1
        }
    done
    if ! grep -Fqx "VERSION=$target" "$work/new/pve-auto-update.sh" ||
        ! sh -n "$work/new/install.sh" || ! sh -n "$work/new/pve-auto-update.sh" ||
        ! python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$work/new/web.py"; then
        self_update_failed "The downloaded files are damaged" "Die geladenen Dateien sind beschädigt"
        return 1
    fi
    cp "$SELF" "$work/old/pve-auto-update.sh" && cp "$WEB" "$work/old/web.py" || return 1

    log "[INFO]" "Updating the tool from $VERSION to $target." "Aktualisiere das Tool von $VERSION auf $target."
    if sh "$work/new/install.sh" && web_answers; then
        log "[INFO]" "Version $target is running." "Version $target läuft."
        return 0
    fi
    put_back "$work/old"
    self_update_failed "Version $target does not start, $VERSION is back in place" \
        "Version $target startet nicht, $VERSION ist wieder drauf"
    return 1
}

# Does the web interface run? The service restarts itself after a crash, so ask the
# port and not systemd. Three times, because a busy host may need longer.
web_answers() {
    for _ in 1 2 3; do
        sleep "$SETTLE"
        python3 -I -c 'import socket, sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 5)' \
            "$WEB_PORT" 2>/dev/null && return 0
    done
    return 1
}

# put_back DIR - goes back to the version saved there
put_back() {
    install -m 644 "$1/web.py" "$WEB"
    install -m 755 "$1/pve-auto-update.sh" "$SELF"
    "$SELF" --install
}

self_update_failed() {
    log "[ERROR]" "$1." "$2."
    mkdir -p "$STATE_DIR" && printf '%s\n' "$1" "$2" >"$STATE_DIR/self-update"
}

# --- Other nodes of the cluster ------------------------------------------------
# Proxmox lets root of every cluster node sign in to the others with SSH. That is
# used here with the same options as Proxmox itself. Nothing else is opened.

node_valid() { case $1 in ''|-*|*[!A-Za-z0-9-]*) return 1 ;; esac; }

# Prints "name online address" for each node except this one
other_nodes() {
    is_cluster || return 0
    python3 -I -c '
import ipaddress, json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    d = json.load(f)
for name, n in sorted(d["nodelist"].items()):
    if name != d["nodename"]:
        print(name, 1 if n.get("online") else 0, ipaddress.ip_address(n["ip"]) if n.get("ip") else "-")
' "$MEMBERS"
}

# on_node NAME COMMAND - runs a command as root on another node of this cluster
on_node() {
    there=$(other_nodes | awk -v n="$1" '$1 == n && $2 == 1 && $3 != "-" { print $3 }')
    [ -n "$there" ] || return 255
    # The host key that Proxmox keeps for the node, if there is one
    if [ -f "/etc/pve/nodes/$1/ssh_known_hosts" ]; then
        set -- "$1" "$2" -o "UserKnownHostsFile=/etc/pve/nodes/$1/ssh_known_hosts" -o GlobalKnownHostsFile=none
    fi
    alias_name=$1 remote_command=$2
    shift 2
    timeout "${NODE_TIME:-280}" ssh -e none -o BatchMode=yes -o ConnectTimeout=5 \
        -o "HostKeyAlias=$alias_name" "$@" "root@$there" "$remote_command"
}

# The state of the other nodes, asked all at the same time
overview() {
    nodes=$(mktemp -d) || return 1
    trap 'rm -rf "$nodes"' EXIT
    other_nodes >"$nodes/.list"
    NODE_TIME=20
    while read -r name online _; do
        node_valid "$name" || continue
        {
            echo "HOST=$name"
            if [ "$online" != 1 ]; then
                echo STATE=offline
            else
                answer=$(echo "$L status" | on_node "$name" "$SELF --request" 2>/dev/null); rc=$?
                case $rc,$answer in
                    *,OK*)
                        echo STATE=ok
                        printf '%s\n' "$answer" | grep -E '^(VERSION|ACTIVE|NEXT|RUNNING|LAST|SELFUPDATE)=' ;;
                    127,*) echo STATE=missing ;;
                    *)     echo STATE=unreachable ;;
                esac
            fi
        } >"$nodes/$name" &
    done <"$nodes/.list"
    wait
    cat "$nodes"/* 2>/dev/null
}

# Installs this version on another node, which goes back by itself if it does not work
push() {
    log "[INFO]" "Installing version $VERSION on $1." "Installiere Version $VERSION auf $1."
    # shellcheck disable=SC2016
    tar -cf - -C "${SELF%/*}" "${SELF##*/}" -C "${WEB%/*}" "${WEB##*/}" | on_node "$1" '
        d=$(mktemp -d) || exit 1
        tar -xf - --no-same-owner -C "$d" && sh "$d/pve-auto-update.sh" --take-over "$d"; rc=$?
        rm -rf "$d"; exit "$rc"'
}

push_one() {
    node_valid "$1" || return 2
    rm -f "$STATE_DIR/self-update"
    push "$1" && return 0
    self_update_failed "$1 was not updated" "$1 wurde nicht aktualisiert"
    return 1
}

# Brings the nodes that have an older version to this one, one after the other. Does
# not touch nodes without the tool, unless "all" is given. After a failure the rest
# stays as it is.
spread() {
    rm -f "$STATE_DIR/self-update"
    missed=
    for name in $(other_nodes | awk '$2 == 1 { print $1 }'); do
        node_valid "$name" || continue
        theirs=$(on_node "$name" "[ ! -f $SELF ] || sed -n 's/^VERSION=//p' $SELF" </dev/null) || {
            missed="$missed $name"
            continue
        }
        if [ -z "$theirs" ]; then [ "$1" = all ] || continue
        else is_newer "$VERSION" "$theirs" || continue; fi
        push "$name"; rc=$?
        [ "$rc" -eq 0 ] && continue
        missed="$missed $name"
        [ "$rc" -eq 75 ] || break    # 75: an update is running there
    done
    [ -z "$missed" ] && return 0
    self_update_failed "Not updated:$missed" "Nicht aktualisiert:$missed"
    return 1
}

# The receiving side of push: this file and web.py are in DIR
take_over() {
    [ -f "$1/pve-auto-update.sh" ] && [ -f "$1/web.py" ] && mkdir "$1/old" || return 2
    if update_running; then
        log "[WARN]" "An update is running." "Es läuft gerade ein Update."
        return 75
    fi
    if [ -f "$SELF" ] && [ -f "$WEB" ]; then
        cp "$SELF" "$1/old/pve-auto-update.sh" && cp "$WEB" "$1/old/web.py" || return 1
    fi
    install -d -m 755 "${WEB%/*}" && install -m 644 "$1/web.py" "$WEB" &&
        install -m 755 "$1/pve-auto-update.sh" "$SELF" &&
        "$SELF" --install && web_answers && return 0
    if [ -f "$1/old/web.py" ]; then
        put_back "$1/old"
        self_update_failed "Version $VERSION does not start, the old one is back in place" \
            "Version $VERSION startet nicht, die alte ist wieder drauf"
    else
        "$SELF" --uninstall
    fi
    return 1
}

# --- News and mail -------------------------------------------------------------

# Once a day: looks for a new version and tells root once
news() {
    conf_load
    [ "$NEWS" = yes ] || return 0
    if ! look_for_version; then
        log "[INFO]" "Could not look for a new version." "Suche nach einer neuen Version nicht möglich."
        return 0
    fi
    newest=$(new_version) || return 0
    log "[INFO]" "Version $newest is available." "Version $newest ist verfügbar."
    [ "$(cat "$STATE_DIR/told" 2>/dev/null)" = "$newest" ] && return 0
    tell notice "$(m "Proxmox Auto-Update $newest is available" "Proxmox Auto-Update $newest ist verfügbar")" "$(m \
"A new version of Proxmox Auto-Update is available for $NODE.

Installed: $VERSION
New:       $newest
Changes:   https://github.com/$REPO/blob/main/CHANGELOG.md

To update, open https://$(uname -n):$WEB_PORT and use the button there, or run
as root on $NODE. Your settings are kept:" \
"Für $NODE gibt es eine neue Version von Proxmox Auto-Update.

Installiert: $VERSION
Neu:         $newest
Änderungen:  https://github.com/$REPO/blob/main/CHANGELOG.md

Zum Aktualisieren https://$(uname -n):$WEB_PORT öffnen und dort den Knopf
benutzen, oder als root auf $NODE ausführen. Die Einstellungen bleiben:")

sh -c \"\$(curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh)\"" &&
        printf '%s\n' "$newest" >"$STATE_DIR/told"
}

# tell SEVERITY SUBJECT BODY - the way that is set, and to root if that does not work
tell() {
    tell_as_set "$@" && return 0
    [ "$VIA" = root ] && return 1
    log "[WARN]" "The chosen way of sending failed, sending it to root." \
        "Der eingestellte Versandweg hat nicht geklappt, es geht an root."
    tell_root "$2" "$3"
}

tell_as_set() {
    case $VIA in
        proxmox)  can_notify && tell_proxmox "$@" ;;
        target:*) mail_target "${VIA#target:}" "$2" "$3" ;;
        *)        tell_root "$2" "$3" ;;
    esac
}

# The other way is past the matchers: the tool uses a mail target that is set up in
# Proxmox, with its server and sender, and if wanted with recipients of its own.
target_valid() { case $1 in ''|[!A-Za-z0-9_]*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

# Mail addresses separated by commas
to_valid() {
    case $1 in ''|*[!A-Za-z0-9.,_%+@-]*) return 1 ;; esac
    [ "${#1}" -le 1000 ] || return 1
    rest=$1,
    while [ -n "$rest" ]; do
        case ${rest%%,*} in
            -*|*@*@*) return 1 ;;
            ?*@?*) rest=${rest#*,} ;;
            *) return 1 ;;
        esac
    done
}

# mail_target NAME SUBJECT BODY - sends a mail through this target. Without a name it
# lists the targets: "name|recipients".
mail_target() {
    if has pveversion; then
        set -- /etc/pve/notifications.cfg /etc/pve/priv/notifications.cfg /etc/pve/user.cfg "$@"
    else
        set -- /etc/proxmox-backup/notifications.cfg /etc/proxmox-backup/notifications-priv.cfg \
            /etc/proxmox-backup/user.cfg "$@"
    fi
    config=$1 secrets=$2 users=$3
    shift 3
    printf '%s\n' "$@" | timeout 120 python3 -I -c '
import base64, smtplib, ssl, subprocess, sys
from email.message import EmailMessage
from email.utils import formataddr, formatdate, make_msgid

sys.excepthook = lambda kind, value, _: print(f"{kind.__name__}: {value}", file=sys.stderr)

def sections(path):
    """Configuration of Proxmox: "type: name", then indented "key value" lines."""
    found = {}
    try:
        with open(path, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return found
    now = {}
    for line in lines:
        if line[:1].isspace() and line.strip():
            key, _, value = line.strip().partition(" ")
            now.setdefault(key, []).append(value.strip())
        elif ":" in line and not line.startswith("#"):
            kind, _, name = line.partition(":")
            now = found.setdefault((kind.strip(), name.strip()), {})
    return found

def addresses(path):
    mails = {}
    for (kind, name), values in sections(path).items():
        if kind == "user" and ":" in name:              # Proxmox VE: user:id:enabled:expire:first:last:mail:
            parts = name.split(":")
            mails[parts[0]] = parts[5] if len(parts) > 5 else ""
        elif kind == "user":
            mails[name] = values.get("email", [""])[0]
    return mails

config, secrets, users, own = sys.argv[1:]
wanted, _, rest = sys.stdin.read().partition("\n")
subject, _, body = rest.partition("\n")
targets = {("sendmail", "mail-to-root"): {"mailto-user": ["root@pam"]}}     # built in, not in the file
targets.update((k, v) for k, v in sections(config).items() if k[0] in ("smtp", "sendmail"))
targets = {k: v for k, v in targets.items() if v.get("disable", ["0"])[0] not in ("1", "true", "yes", "on")}
mails = addresses(users)

def recipients(t):
    found = t.get("mailto", []) + [mails.get(u) for u in t.get("mailto-user", [])]
    return list(dict.fromkeys(x for x in found if x))

if not wanted:
    for (_, name), t in targets.items():
        print(name + "|" + ", ".join(recipients(t)))
    raise SystemExit(0)

for (kind, name), t in targets.items():
    if name == wanted:
        break
else:
    raise SystemExit("no such target: " + wanted)
t_all, t = t, {k: v[0] for k, v in t.items()}
to = own.split(",") if own else recipients(t_all)
if not to:
    raise SystemExit("no recipient in target " + wanted)
sender = t.get("from-address") or "root"
m = EmailMessage()
m["Subject"] = subject
m["From"] = formataddr((t.get("author") or "Proxmox Auto-Update", sender))
m["To"] = ", ".join(to)
m["Date"] = formatdate(localtime=True)
m["Message-ID"] = make_msgid()
m["Auto-Submitted"] = "auto-generated"
m.set_content(body)
if kind == "sendmail":
    subprocess.run(["sendmail", "-i", "-f", sender, "--", *to], input=m.as_bytes(), timeout=60, check=True)
    raise SystemExit(0)
mode = t.get("mode") or "tls"
port = int(t.get("port") or {"tls": 465, "starttls": 587, "insecure": 25}[mode])
tls = ssl.create_default_context()
if mode == "tls":
    s = smtplib.SMTP_SSL(t["server"], port, timeout=30, context=tls)
else:
    s = smtplib.SMTP(t["server"], port, timeout=30)
with s:
    if mode == "starttls":
        s.starttls(context=tls)
    if t.get("username"):
        password = sections(secrets).get(("smtp", wanted), {}).get("password")
        if not password:
            raise SystemExit("no password for target " + wanted)
        if (t["username"] + password[0]).isascii():
            s.login(t["username"], password[0])
        else:
            # smtplib only takes ASCII here
            s.ehlo_or_helo_if_needed()
            plain = base64.b64encode(("\0" + t["username"] + "\0" + password[0]).encode()).decode()
            code, answer = s.docmd("AUTH", "PLAIN " + plain)
            if code != 235:
                raise smtplib.SMTPAuthenticationError(code, answer)
    refused = s.send_message(m, sender, to)
if refused:
    raise SystemExit("refused: " + ", ".join(refused))
' "$config" "$secrets" "$users" "${TO:-}"
}

# Notification with the type pve-auto-update, so that a matcher can pick it out
tell_proxmox() {
    # shellcheck disable=SC1083
    printf '%s\n' '{{ subject }}' >"$TEMPLATES/pve-auto-update-subject.txt.hbs" &&
        printf '%s\n' '{{ message }}' >"$TEMPLATES/pve-auto-update-body.txt.hbs" &&
        printf '%s\n' '<html><body><pre>{{ message }}</pre></body></html>' \
            >"$TEMPLATES/pve-auto-update-body.html.hbs" || return 1
    # shellcheck disable=SC2016
    printf '%s\n' "$1" "$2" "$3" | timeout 120 perl -e '
        use strict; use warnings;
        use PVE::Cluster; use PVE::INotify; use PVE::Notify;
        binmode STDIN, ":encoding(UTF-8)";
        chomp(my $severity = <STDIN>);
        chomp(my $subject = <STDIN>);
        my $message = do { local $/; <STDIN> };
        PVE::Cluster::cfs_update();
        my $data = { %{ PVE::Notify::common_template_data() }, subject => $subject, message => $message };
        my $fields = { type => "pve-auto-update", hostname => PVE::INotify::nodename() };
        PVE::Notify::notify($severity, "pve-auto-update", $data, $fields);'
}

# Mail to root. Proxmox passes it on to the notification targets set up there.
tell_root() {
    has sendmail || return 1
    {
        printf 'To: root\nSubject: =?UTF-8?B?%s?=\n' "$(printf '%s' "$1" | base64 -w 0)"
        printf 'MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n'
        printf 'Content-Transfer-Encoding: base64\n\n'
        printf '%s\n' "$2" | base64
    } | sendmail -i root
}

# Without the way out over root: the test is meant to show whether the chosen way works
test_mail() {
    conf_load
    tell_as_set info "$(m "$NODE: test mail" "$NODE: Testmail")" "$(m \
"This is a test mail from Proxmox Auto-Update on $NODE.

If you can read it, reports about the runs and hints about new versions
will arrive as well." \
"Das ist eine Testmail von Proxmox Auto-Update auf $NODE.

Wenn du sie liest, kommen auch die Berichte über die Läufe und die
Hinweise auf neue Versionen an.")"
}

# --- Report about a run --------------------------------------------------------
# $REPORT collects what was done. $REPORT.head holds start, number of packages and
# whether there was a problem. Both survive the restart, the mail is sent afterwards.

report_begin() {
    CT_RESULT_EN='' CT_RESULT_DE=''
    mkdir -p "$STATE_DIR" && : >"$REPORT" && printf '%s 0 ok\n' "$(date +%s)" >"$REPORT.head"
    rm -f "$REPORT.restart"
}

# note ENGLISH GERMAN - one line in the report
note() { m "$1" "$2" >>"$REPORT"; }

report_problem() {
    read -r started packages _ <"$REPORT.head" &&
        printf '%s %s problem\n' "$started" "$packages" >"$REPORT.head"
}

# Installed packages, one per line: "name version"
host_packages() {
    dpkg-query -W -f '${db:Status-Status} ${binary:Package} ${Version}\n' 2>/dev/null |
        sed -n 's/^installed //p'
}

# note_changes BEFORE AFTER - sets CHANGED to the number of updated and new packages
note_changes() {
    changes=$(awk '
        FILENAME == ARGV[1] { old[$1] = $2; next }
        { new[$1] = $2 }
        END {
            for (p in new) {
                if (!(p in old)) print "N " p " " new[p]
                else if (old[p] != new[p]) print "U " p " " old[p] " -> " new[p]
            }
            for (p in old) if (!(p in new)) print "R " p " " old[p]
        }' "$1" "$2" | sort)
    CHANGED=$(printf '%s\n' "$changes" | grep -c '^[UN]')
    if [ -z "$changes" ]; then
        note "  No packages changed" "  Keine Pakete geändert"
        return 0
    fi
    for kind in U N R; do
        count=$(printf '%s\n' "$changes" | grep -c "^$kind")
        [ "$count" -gt 0 ] || continue
        case $kind in
            U) note "  Updated ($count):" "  Aktualisiert ($count):" ;;
            N) note "  New ($count):" "  Neu ($count):" ;;
            R) note "  Removed ($count):" "  Entfernt ($count):" ;;
        esac
        printf '%s\n' "$changes" | sed -n "s/^$kind /    /p" | head -n 200 >>"$REPORT"
        [ "$count" -le 200 ] || note "    … and $((count - 200)) more" "    … und $((count - 200)) weitere"
    done
}

# Sends the report, if the settings ask for it
report_send() {
    read -r started packages state <"$REPORT.head" || return 1
    case $MAIL,$state in
        never,*|problems,ok) return 0 ;;
    esac
    last=$(sed -n "$(m 2 3)p" "$STATE_DIR/last-run")
    if [ "$state" = problem ]; then
        subject=$(m "$NODE: please check - $last" "$NODE: bitte prüfen - $last")
    elif [ "$packages" -eq 0 ]; then
        subject=$(m "$NODE: nothing to update on the host" "$NODE: Host war schon aktuell")
    else
        subject=$(m "$NODE: packages updated: $packages" "$NODE: Pakete aktualisiert: $packages")
    fi
    case $state,$last in
        ok,*restarted*) subject="$subject, restarted" ;;
        ok,*"neu gestartet"*) subject="$subject, neu gestartet" ;;
    esac
    begin=$(date -d "@$started" '+%Y-%m-%d %H:%M')
    minutes=$((($(date +%s) - started + 59) / 60))
    # Names and versions from containers are not trusted: no control characters
    body=$(tr -d '\000-\010\013-\037\177' <"$REPORT")
    tail_lines=
    if [ "$state" = problem ] && [ -n "${INVOCATION_ID:-}" ]; then
        tail_lines=$(journalctl "_SYSTEMD_INVOCATION_ID=$INVOCATION_ID" -n 40 -o cat --no-pager 2>/dev/null |
            tr -d '\000-\010\013-\037\177')
        tail_lines=$(printf '\n%s\n%s' "$(m "Last lines of the log:" "Letzte Zeilen des Protokolls:")" "$tail_lines")
        tail_lines="$tail_lines
"
    fi
    case $state,$(sed -n 2p "$STATE_DIR/last-run") in
        ok,*)       severity=info ;;
        *,Success*) severity=warning ;;
        *)          severity=error ;;
    esac
    if ! tell "$severity" "$subject" "$(m \
"Result:   $last
Host:     $NODE
Started:  $begin, took $minutes min" \
"Ergebnis: $last
Host:     $NODE
Beginn:   $begin, Dauer $minutes min")

$body
$tail_lines
$(m "Full log:" "Ganzes Protokoll:") journalctl -u pve-auto-update
$(m "Settings:" "Einstellungen:") https://$(uname -n):$WEB_PORT"; then
        log "[WARN]" "The report could not be sent." "Der Bericht konnte nicht verschickt werden."
    fi
}

# Remembers the result for the web interface: time, English, German
result() {
    mkdir -p "$STATE_DIR" &&
        printf '%s\n' "$(date +%s)" "$1$CT_RESULT_EN" "$2$CT_RESULT_DE" >"$STATE_DIR/last-run"
}

# --- Old cron entries that start an upgrade as well ----------------------------

is_upgrade_line() (
    set -f
    case $1 in
        \#*|'') exit 1 ;;
        *dist-upgrade*|*full-upgrade*|*"$SELF"*) exit 0 ;;
    esac
    for word in $1; do
        case $word in
            /*) [ -f "$word" ] && grep -IEq '(dist|full)-upgrade' "$word" && exit 0 ;;
        esac
    done
    exit 1
)

upgrade_lines() {
    while IFS= read -r line; do
        is_upgrade_line "$line" && printf '%s\n' "$line"
    done
    return 0
}

crontab_disable() {
    backup=/root/crontab-backup-$(date +%Y%m%d-%H%M%S)
    (umask 077 && crontab -l >"$backup") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        if is_upgrade_line "$line"; then
            printf '#%s\n' "$line"
        else
            printf '%s\n' "$line"
        fi
    done <"$backup" | crontab -
}

crontab_old() { crontab -l 2>/dev/null | upgrade_lines; }

old_entries() {
    old=$(crontab_old)
    if [ -n "$old" ] && ask "$(m "Old cron entry" "Alter Cron-Eintrag")" "$(m \
"The crontab of root already starts an update:

$old

Comment it out, so that not both run?
The old crontab is saved in /root before." \
"In der crontab von root steht schon ein Update:

$old

Soll ich ihn auskommentieren, damit nicht beides läuft?
Die alte crontab wird vorher in /root gesichert.")"; then
        crontab_disable || say "$(m Error Fehler)" \
            "$(m "The crontab could not be changed." "Die crontab ließ sich nicht ändern.")"
    fi
    others=$(for f in /etc/crontab /etc/cron.d/* /etc/cron.daily/* /etc/cron.weekly/* /etc/cron.monthly/*; do
        [ -f "$f" ] || continue
        # Belongs to Debian and does not upgrade anything by itself
        [ "$f" = /etc/cron.daily/apt-compat ] && continue
        [ -n "$(upgrade_lines <"$f")" ] && printf '%s\n' "$f"
    done)
    [ -z "$others" ] || say "$(m "Please check" "Bitte prüfen")" "$(m \
"An upgrade seems to be started here too:

$others

This was not changed." \
"Auch hier scheint ein Upgrade gestartet zu werden:

$others

Das habe ich nicht angefasst.")"
}

# --- LXC containers ------------------------------------------------------------

ct_value() { sed -n "/^\\[/q;s/^$2: *//p" "/etc/pve/lxc/$1.conf" 2>/dev/null | head -n 1; }

# Runs inside the container. What counts is the package manager found there, not
# the name of the system. So it also works for AlmaLinux, Rocky and others.
# shellcheck disable=SC2016
CT_COMMAND='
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
    # 102 and 103 mean: successful, restart or second run recommended
    case $rc in 102|103) exit 0 ;; *) exit $rc ;; esac
elif command -v pacman >/dev/null 2>&1; then
    pacman -Syu --noconfirm
else
    exit 90
fi'

# Lists the installed packages of a container as "name version"
# shellcheck disable=SC2016
CT_PACKAGES='
if command -v dpkg-query >/dev/null 2>&1; then
    dpkg-query -W -f "\${db:Status-Status} \${binary:Package} \${Version}\n" | sed -n "s/^installed //p"
elif command -v apk >/dev/null 2>&1; then
    apk info -v 2>/dev/null | sed "s/-\([0-9][^-]*-r[0-9]*\)\$/ \1/"
elif command -v rpm >/dev/null 2>&1; then
    rpm -qa --qf "%{NAME} %{VERSION}-%{RELEASE}\n"
elif command -v pacman >/dev/null 2>&1; then
    pacman -Q
fi'

ct_packages() { timeout 120 pct exec "$1" -- sh -c "$CT_PACKAGES" </dev/null 2>/dev/null | head -c 2000000; }

# Take a new snapshot, then delete the older ones of this tool
ct_snapshot() {
    new=autoupdate_$(date +%Y%m%d_%H%M%S)
    pct snapshot "$1" "$new" --description "Before automatic update" || return 1
    pct listsnapshot "$1" | grep -o 'autoupdate_[0-9]\{8\}_[0-9]\{6\}' | grep -vx "$new" |
        while IFS= read -r oldsnap; do
            pct delsnapshot "$1" "$oldsnap" </dev/null ||
                log "[WARN]" "Container $1: old snapshot $oldsnap not deleted." \
                    "Container $1: alter Snapshot $oldsnap nicht gelöscht."
        done
}

# Returns 0 = updated, 1 = error, 2 = skipped
ct_update() {
    if [ "$(pct status "$1" 2>/dev/null)" != "status: running" ]; then
        because "not running here" "läuft hier nicht"
        log "[INFO]" "Container $1 is not running here, skipped." "Container $1 läuft hier nicht, übersprungen."
        return 2
    fi
    ct_lock=$(ct_value "$1" lock)
    if [ -n "$ct_lock" ]; then
        because "locked ($ct_lock)" "gesperrt ($ct_lock)"
        log "[WARN]" "Container $1 is locked ($ct_lock), skipped." "Container $1 ist gesperrt ($ct_lock), übersprungen."
        return 2
    fi
    name=$(ct_value "$1" hostname)
    log "---" "Container $1 ($name)" "Container $1 ($name)"
    if ! ct_snapshot "$1"; then
        if [ "$CT_NO_SNAP" != yes ]; then
            because "snapshot not possible" "kein Snapshot möglich"
            log "[WARN]" "Container $1: snapshot not possible, skipped." \
                "Container $1: kein Snapshot möglich, übersprungen."
            return 2
        fi
        log "[WARN]" "Container $1: snapshot not possible, updating anyway." \
            "Container $1: kein Snapshot möglich, Update läuft trotzdem."
    fi
    ct_packages "$1" >"$tmp/ct-before"
    timeout 1800 pct exec "$1" -- sh -c "$CT_COMMAND" </dev/null
    rc=$?
    ct_packages "$1" >"$tmp/ct-after"
    case $rc in
        0)  ;;
        90) because "no known package manager" "keine bekannte Paketverwaltung"
            log "[WARN]" "Container $1: no known package manager, skipped." \
                "Container $1: keine bekannte Paketverwaltung, übersprungen."
            return 2 ;;
        *)  because "update failed (code $rc)" "Update fehlgeschlagen (Code $rc)"
            log "[ERROR]" "Container $1: update failed (code $rc)." \
                "Container $1: Update fehlgeschlagen (Code $rc)."
            return 1 ;;
    esac
    if [ "$(pct status "$1" 2>/dev/null)" != "status: running" ]; then
        because "no longer runs after the update" "läuft nach dem Update nicht mehr"
        log "[ERROR]" "Container $1 no longer runs after the update." "Container $1 läuft nach dem Update nicht mehr."
        return 1
    fi
    log "[INFO]" "Container $1 updated." "Container $1 aktualisiert."
}

# Sets CT_RESULT_EN and CT_RESULT_DE. An error here does not stop the host update.
ct_update_all() {
    [ "$CT" = yes ] && [ -n "$CT_LIST" ] && has pct || return 0
    good=0 skipped=0 bad=
    for id in $(printf '%s' "$CT_LIST" | tr , ' '); do
        ct_update "$id"
        rc=$?
        name=$(ct_value "$id" hostname)
        case $rc in
            0)  good=$((good + 1))
                note "Container $id ($name)" "Container $id ($name)"
                note_changes "$tmp/ct-before" "$tmp/ct-after" ;;
            2)  skipped=$((skipped + 1))
                note "Container $id ($name): skipped, $REASON_EN" "Container $id ($name): übersprungen, $REASON_DE" ;;
            *)  bad="$bad $id"
                report_problem
                note "Container $id ($name): ERROR, $REASON_EN" "Container $id ($name): FEHLER, $REASON_DE" ;;
        esac
        printf '\n' >>"$REPORT"
    done
    CT_RESULT_EN=". Containers: $good updated, $skipped skipped${bad:+, error in$bad}"
    CT_RESULT_DE=". Container: $good aktualisiert, $skipped übersprungen${bad:+, Fehler bei$bad}"
    log "[INFO]" "${CT_RESULT_EN#. }" "${CT_RESULT_DE#. }"
}

# One line per container: CTDATA=ID|status|system|name
ct_data() {
    pct list 2>/dev/null | awk 'NR > 1 { print $1, $2 }' | while read -r id status; do
        [ "$(ct_value "$id" template)" = 1 ] && continue
        printf 'CTDATA=%s|%s|%s|%s\n' "$id" "$status" "$(ct_value "$id" ostype)" "$(ct_value "$id" hostname)"
    done
}

ct_list_valid() {
    [ "$1" = - ] && return 0
    case $1 in
        *[!0-9,]*|,*|*,|*,,*) return 1 ;;
    esac
    for id in $(printf '%s' "$1" | tr , ' '); do
        [ -f "/etc/pve/lxc/$id.conf" ] || return 1
    done
}

show_log() {
    journalctl -u pve-auto-update.service -u pve-auto-update-boot.service \
        -n 200 --no-pager -o cat 2>&1
}

# --- Commands of the web interface ---------------------------------------------
# One line in: "<language> <command> ...". First line out: "OK" or "ERROR <reason>".

show_status() {
    conf_load
    active=no
    next=
    if systemctl is-active --quiet pve-auto-update.timer; then
        active=yes
        next=$(systemctl show -p NextElapseUSecRealtime --value pve-auto-update.timer)
        next=$(date -d "$next" +%s 2>/dev/null)
    fi
    busy=no; update_running && busy=yes
    cluster=no; is_cluster && cluster=yes
    updating=no; systemctl is-active --quiet pve-auto-update-self.service && updating=yes
    last="$(sed -n 1p "$STATE_DIR/last-run" 2>/dev/null) $(sed -n "$(m 2 3)p" "$STATE_DIR/last-run" 2>/dev/null)"
    printf '%s=%s\n' VERSION "$VERSION" NODE "$NODE" TYPE "$(host_type)" ACTIVE "$active" NEXT "$next" \
        DAYS "$DAYS" TIME "$TIME" RHYTHM "$RHYTHM" RESTART "$RESTART" \
        RUNNING "$busy" CLUSTER "$cluster" LAST "$last" \
        NEWS "$NEWS" MAIL "$MAIL" NEWVERSION "$(new_version)" \
        UPDATING "$updating" SELFUPDATE "$(sed -n "$(m 1 2)p" "$STATE_DIR/self-update" 2>/dev/null)"
    can_notify && echo OWNTYPE=yes
    printf '%s=%s\n' VIA "$VIA" TO "$TO"
    mail_target '' 2>/dev/null | sed 's/^/TARGET=/'
    crontab_old | sed 's/^/OLDCRON=/'
    if has pct; then
        printf '%s=%s\n' CT "$CT" CT_LIST "$CT_LIST" CT_NO_SNAP "$CT_NO_SNAP"
        ct_data
    fi
}

fail() { printf 'ERROR %s\n' "$(m "$1" "$2")"; }
invalid() { fail "Invalid input" "Ungültige Eingabe"; }

# As a unit of its own, because the web interface is restarted. The fixed name keeps
# a second one from starting.
self_unit() {
    if systemd-run --quiet --collect --unit=pve-auto-update-self "$SELF" "$@" >&2; then echo OK
    else fail "Update not started" "Update nicht gestartet"; fi
}

request() {
    IFS= read -r line || return 1
    set -f
    # shellcheck disable=SC2086
    set -- $line
    set +f
    case ${1:-} in
        de|en) L=$1; shift ;;
        *) invalid; return 0 ;;
    esac
    case ${1:-} in
        status) echo OK; show_status ;;
        check)  echo OK; check || : ;;
        log)    echo OK; show_log ;;
        set)
            if [ $# -ne 5 ] || ! days_valid "$2" || ! time_valid "$3" || ! rhythm_text "$4" >/dev/null; then
                invalid; return 0
            fi
            case $5 in yes|no) ;; *) invalid; return 0 ;; esac
            conf_load
            DAYS=$2 TIME=$3 RHYTHM=$4 RESTART=$5
            if schedule_on >&2; then echo OK; else fail "Schedule not saved" "Zeitplan nicht gespeichert"; fi ;;
        containers)
            if [ $# -ne 4 ] || ! ct_list_valid "$3"; then invalid; return 0; fi
            case $2,$4 in yes,yes|yes,no|no,yes|no,no) ;; *) invalid; return 0 ;; esac
            conf_load
            CT=$2 CT_LIST=${3#-} CT_NO_SNAP=$4
            if conf_save >&2; then echo OK; else fail "Selection not saved" "Auswahl nicht gespeichert"; fi ;;
        notify)
            # The recipients are the fifth, "-" for those of the target
            to=
            if [ $# -eq 5 ]; then
                if [ "$5" != - ]; then
                    to_valid "$5" || { invalid; return 0; }
                    to=$5
                fi
                set -- "$1" "$2" "$3" "$4"
            fi
            case $#,${2:-},${3:-} in
                3,always,yes|3,always,no|3,problems,yes|3,problems,no|3,never,yes|3,never,no) ;;
                4,always,yes|4,always,no|4,problems,yes|4,problems,no|4,never,yes|4,never,no)
                    case $4 in
                        root) ;;
                        proxmox) can_notify || { invalid; return 0; } ;;
                        target:*)
                            target_valid "${4#target:}" || { invalid; return 0; } ;;
                        *) invalid; return 0 ;;
                    esac ;;
                *) invalid; return 0 ;;
            esac
            conf_load
            MAIL=$2 NEWS=$3 VIA=${4:-$VIA}
            [ $# -eq 4 ] && TO=$to
            if conf_save >&2; then echo OK; else fail "Setting not saved" "Einstellung nicht gespeichert"; fi ;;
        testmail)
            if test_mail >&2; then echo OK; else fail "Mail not sent" "Mail nicht verschickt"; fi ;;
        off)
            if schedule_off >&2; then echo OK
            else fail "Schedule not switched off" "Zeitplan nicht abgeschaltet"; fi ;;
        start)
            if update_running; then fail "An update is already running" "Es läuft bereits ein Update"
            elif systemctl start --no-block pve-auto-update.service >&2; then echo OK
            else fail "Update not started" "Update nicht gestartet"; fi ;;
        oldcron)
            if crontab_disable >&2; then echo OK; else fail "crontab not changed" "crontab nicht geändert"; fi ;;
        checkversion)
            if ! look_for_version; then fail "GitHub cannot be reached" "GitHub ist nicht erreichbar"
            else echo OK; new_version; fi ;;
        selfupdate)
            if update_running; then fail "An update is running" "Es läuft gerade ein Update"
            else self_unit --update-all; fi ;;
        overview) echo OK; overview ;;
        spread)   self_unit --spread ;;
        rollout)  self_unit --spread all ;;
        push)
            if [ $# -ne 2 ] || ! node_valid "$2"; then invalid; else self_unit --push "$2"; fi ;;
        on)
            # The other node gets the same line and checks it again itself
            if [ $# -lt 3 ] || ! node_valid "$2"; then invalid; return 0; fi
            case $3 in
                status|check|log|set|containers|notify|testmail|off|start|oldcron|uninstall) ;;
                *) invalid; return 0 ;;
            esac
            other=$2; shift 2
            answer=$(printf '%s %s\n' "$L" "$*" | on_node "$other" "$SELF --request"); rc=$?
            case $answer in
                OK*|ERROR\ *) printf '%s\n' "$answer" ;;
                *)
                    if [ "$rc" -eq 127 ]; then fail "The tool is not installed on $other" "Auf $other ist das Tool nicht installiert"
                    else fail "$other cannot be reached" "$other ist nicht erreichbar"; fi ;;
            esac ;;
        uninstall)
            # As a unit of its own, because the web interface is stopped as well
            if update_running; then fail "An update is running" "Es läuft gerade ein Update"
            elif systemd-run --quiet --collect --on-active=3 "$SELF" --uninstall >&2; then echo OK
            else fail "Removal not started" "Entfernen nicht gestartet"; fi ;;
        *) invalid ;;
    esac
}

# --- Menu ----------------------------------------------------------------------

TITLE="Proxmox Auto-Update"

# LC_ALL=C would break the umlauts in the menu
wt()      { LC_ALL=C.UTF-8 whiptail --backtitle "$TITLE - $NODE" "$@"; }
wt_next() {
    wt --ok-button "$(m Next Weiter)" --cancel-button "$(m Cancel Abbrechen)" "$@" 3>&1 1>&2 2>&3
}
ask()     { wt --title "$1" --yes-button "$(m Yes Ja)" --no-button "$(m No Nein)" --yesno "$2" 18 76; }

on() { case ",$DAYS," in *",$1,"*) echo ON ;; *) echo OFF ;; esac; }

say() {
    # With scrolling the focus is on the text, Enter only works after Tab
    if [ "$(printf '%s\n' "$2" | fold -w 70 | wc -l)" -gt 13 ]; then
        wt --title "$1 ($(m "arrow keys: scroll, Tab + Enter: close" "Pfeiltasten: blättern, Tab + Enter: schließen"))" \
            --scrolltext --msgbox "$2" 20 76
    else
        wt --title "$1" --msgbox "$2" 20 76
    fi
}

menu_schedule() {
    new=$(wt_next --title "$(m Weekdays Wochentage)" --separate-output --checklist \
        "$(m "On which days? (space selects)" "An welchen Tagen? (Leertaste wählt aus)")" 16 60 7 \
        Mon "$(m Monday Montag)" "$(on Mon)" Tue "$(m Tuesday Dienstag)" "$(on Tue)" \
        Wed "$(m Wednesday Mittwoch)" "$(on Wed)" Thu "$(m Thursday Donnerstag)" "$(on Thu)" \
        Fri "$(m Friday Freitag)" "$(on Fri)" Sat "$(m Saturday Samstag)" "$(on Sat)" \
        Sun "$(m Sunday Sonntag)" "$(on Sun)") || return 0
    if [ -z "$new" ]; then
        say "$(m "No day selected" "Kein Tag gewählt")" \
            "$(m "Please select at least one weekday." "Bitte mindestens einen Wochentag auswählen.")"
        return 0
    fi
    new=$(printf '%s\n' "$new" | paste -sd, -)

    at=$TIME
    while :; do
        at=$(wt_next --title "$(m Time Uhrzeit)" --inputbox \
            "$(m "At what time? (HH:MM, for example 03:00)" "Um wie viel Uhr? (HH:MM, zum Beispiel 03:00)")" \
            10 60 "$at") || return 0
        time_valid "$at" && break
        say "$(m "Invalid time" "Ungültige Uhrzeit")" \
            "$(m "Please enter it as HH:MM, for example 03:00." "Bitte im Format HH:MM eingeben, zum Beispiel 03:00.")"
    done

    rhythm=$(wt_next --title "$(m "How often?" "Wie oft?")" --default-item "$RHYTHM" \
        --menu "$(m "In which weeks?" "In welchen Wochen?")" 12 60 3 \
        weekly "$(rhythm_text weekly)" \
        twice "$(rhythm_text twice)" \
        monthly "$(rhythm_text monthly)") || return 0

    if has pveversion; then
        note=$(m \
"Before that, cluster and storage are checked, and that no backup is
running. Guests that are not moved by HA are off for a short time." \
"Vorher wird geprüft, ob Cluster und Speicher in Ordnung sind und kein
Backup läuft. Gäste, die nicht per HA umziehen, gehen dabei kurz aus.")
    else
        note=$(m \
"Before that, the storage is checked, and that no backup, verification
or garbage collection is running." \
"Vorher wird geprüft, ob der Speicher in Ordnung ist und kein Backup,
keine Prüfung und keine Garbage Collection läuft.")
    fi
    ask "$(m Restart Neustart)" "$(m "Restart the host automatically after the update if needed?" \
        "Soll der Host nach dem Update automatisch neu starten, wenn es nötig ist?")

$note"
    case $? in
        0) restart=yes ;;
        1) restart=no ;;
        *) return 0 ;;
    esac

    ask "$(m "Apply?" "Übernehmen?")" "$(m \
"Days:      $(days_text "$new")
Time:      $at
How often: $(rhythm_text "$rhythm")
Restart:   $(yes_no "$restart") (only if needed)" \
"Tage:      $(days_text "$new")
Uhrzeit:   $at
Rhythmus:  $(rhythm_text "$rhythm")
Neustart:  $(yes_no "$restart") (nur bei Bedarf)")" || return 0

    DAYS=$new TIME=$at RESTART=$restart RHYTHM=$rhythm
    if ! output=$(schedule_on 2>&1); then
        say "$(m Error Fehler)" "$(m "Setup failed:" "Einrichten fehlgeschlagen:")

$output"
        return 0
    fi
    old_entries
    done_text=$(m "The schedule is active." "Der Zeitplan ist aktiv.")
    if is_cluster; then
        done_text="$done_text

$(m "This only applies to this node. Please set up the other nodes too." \
    "Das gilt nur für diesen Knoten. Bitte auf den anderen Knoten auch einrichten.")"
    fi
    say "$(m Done Fertig)" "$done_text"
}

menu_status() {
    if ! systemctl is-active --quiet pve-auto-update.timer; then
        say Status "$(m "No schedule is active." "Es ist kein Zeitplan aktiv.")"
        return 0
    fi
    next=$(systemctl show -p NextElapseUSecRealtime --value pve-auto-update.timer)
    say Status "$(m \
"Schedule:  active
Days:      $(days_text "$DAYS")
Time:      $TIME
How often: $(rhythm_text "$RHYTHM")
Restart:   $(yes_no "$RESTART") (only if needed)
Next:      $next

This is a systemd timer, not a cron job. To see it:
systemctl list-timers 'pve-auto-update*'" \
"Zeitplan:  aktiv
Tage:      $(days_text "$DAYS")
Uhrzeit:   $TIME
Rhythmus:  $(rhythm_text "$RHYTHM")
Neustart:  $(yes_no "$RESTART") (nur bei Bedarf)
Nächster:  $next

Das ist ein systemd-Timer, kein Cronjob. Anzeigen mit:
systemctl list-timers 'pve-auto-update*'")"
}

menu_now() {
    if ! [ -f "$UNITS/pve-auto-update.service" ]; then
        say "$(m "Not set up yet" "Noch nicht eingerichtet")" \
            "$(m "Please set up the schedule first." "Bitte zuerst den Zeitplan einrichten.")"
        return 0
    fi
    ask "$(m "Update now?" "Jetzt aktualisieren?")" "$(m \
"The update starts right away in the background.

Restart if needed: $(yes_no "$RESTART")" \
"Das Update startet sofort im Hintergrund.

Neustart bei Bedarf: $(yes_no "$RESTART")")" || return 0
    if systemctl start --no-block pve-auto-update.service; then
        say "$(m Started Gestartet)" \
            "$(m "You can follow it in the menu under Log." "Den Verlauf siehst du im Menü unter Protokoll.")"
    else
        say "$(m Error Fehler)" "$(m "The update could not be started." "Das Update ließ sich nicht starten.")"
    fi
}

menu() {
    has whiptail || { m "whiptail is missing: apt install whiptail" "whiptail fehlt: apt install whiptail" >&2; return 1; }
    has pveversion || has proxmox-backup-manager || {
        m "Neither Proxmox VE nor Backup Server found." "Weder Proxmox VE noch Backup Server gefunden." >&2
        return 1
    }
    while :; do
        conf_load
        choice=$(wt --title "$TITLE" --ok-button "$(m Select Auswählen)" --cancel-button "$(m Quit Beenden)" \
            --menu "$(m "What do you want to do?" "Was möchtest du tun?")" 17 66 6 \
            1 "$(m "Set up or change the schedule" "Zeitplan einrichten oder ändern")" \
            2 "$(m "Show the status" "Status anzeigen")" \
            3 "$(m "Check whether a restart would be possible" "Prüfen, ob ein Neustart möglich wäre")" \
            4 "$(m "Update now" "Jetzt aktualisieren")" \
            5 "$(m "Show the log" "Protokoll anzeigen")" \
            6 "$(m "Remove everything" "Automatik entfernen")" 3>&1 1>&2 2>&3) || return 0
        case $choice in
            1) menu_schedule ;;
            2) menu_status ;;
            3) say "$(m Check Prüfung)" "$(check)" ;;
            4) menu_now ;;
            5) say "$(m Log Protokoll)" "$(show_log)" ;;
            6) ask "$(m "Remove?" "Entfernen?")" "$(m "Delete schedule, web interface, services and settings?" \
                   "Zeitplan, Weboberfläche, Dienste und Einstellungen löschen?")" || continue
               if uninstall >/dev/null 2>&1; then
                   say "$(m Removed Entfernt)" "$(m "Everything has been removed." "Die Automatik ist vollständig entfernt.")"
                   return 0
               fi
               say "$(m "Not removed" "Nicht entfernt")" "$(reason)." ;;
        esac
    done
}

# --- Start ---------------------------------------------------------------------

# Without an option: the menu in a terminal, otherwise (old cron entry) a run
mode=${1:-}
if [ -z "$mode" ]; then
    if [ -t 0 ] && [ -t 1 ]; then mode=--menu; else mode=--run; fi
fi

# The German options are those of version 0.1.0
case $mode in
    --menu|--run|--check|--after-restart|--news|--test-mail|--self-update|--update-all|--spread|--push|--take-over|--install|--uninstall|--request) ;;
    --lauf)          mode=--run ;;
    --pruefen)       mode=--check ;;
    --nach-neustart) mode=--after-restart ;;
    --installieren)  mode=--install ;;
    --entfernen)     mode=--uninstall ;;
    *) echo "Usage: $0 [--run|--check|--after-restart|--install|--uninstall]" >&2; exit 2 ;;
esac

[ "$(id -u)" -eq 0 ] || { m "Please run as root." "Bitte als root ausführen." >&2; exit 1; }

case $mode in
    --menu)          menu; exit ;;
    --check)         check; exit ;;
    --after-restart) after_restart; exit ;;
    --news)          news; exit ;;
    --test-mail)     test_mail; exit ;;
    --self-update)   self_update; exit ;;
    --update-all)    "$SELF" --self-update || exit; exec "$SELF" --spread ;;
    --spread)        spread "${2:-}"; exit ;;
    --push)          push_one "${2:-}"; exit ;;
    --take-over)     take_over "${2:-}"; exit ;;
    --install)       install_all; exit ;;
    --request)       request; exit ;;
    --uninstall)     uninstall || { echo "$(reason)." >&2; exit 1; }
                     m "Completely removed." "Vollständig entfernt."; exit ;;
esac

# Never run twice at the same time. Only root may open the file, otherwise any
# local user could hold the lock. 9>&- below: child processes must not inherit
# it, a daemon restarted by an update would keep it for good.
old_umask=$(umask)
umask 077
exec 9>/run/pve-auto-update.lock
umask "$old_umask"
chmod 600 /run/pve-auto-update.lock
flock -n 9 || { log "[ERROR]" "Already running." "Läuft bereits."; exit 1; }

tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

conf_load
# A report that is still waiting after a restart goes first, otherwise it would be lost
report_after_restart 0 9>&-
report_begin
# Containers first: if the host restarts afterwards, they run with their new
# libraries right away. Without a complete cluster nothing happens at all.
if cluster_ok; then ct_update_all 9>&-; fi

host_packages >"$tmp/before"
update_host 9>&-
rc=$?
host_packages >"$tmp/after"
note "Host $NODE" "Host $NODE"
note_changes "$tmp/before" "$tmp/after"
read -r started _ state <"$REPORT.head"
printf '%s %s %s\n' "$started" "$CHANGED" "$state" >"$REPORT.head"

if [ "$rc" -ne 0 ]; then
    result "Update failed, see the log" "Fehler beim Update, siehe Protokoll"
    report_problem
    report_send 9>&-
    exit 1
fi
if ! restart_needed; then
    log "[INFO]" "No restart needed." "Kein Neustart nötig."
    result "Successful, no restart needed" "Erfolgreich, kein Neustart nötig"
    report_send 9>&-
elif [ "$RESTART" = no ]; then
    log "[WARN]" "Restart needed, but the automatic restart is switched off." \
        "Neustart nötig, automatischer Neustart ist aber abgeschaltet."
    result "Successful, restart still pending" "Erfolgreich, Neustart steht noch aus"
    report_problem
    report_send 9>&-
else
    result "Successful, restarting" "Erfolgreich, Neustart eingeleitet"
    # From now on the report is sent after the restart
    cat "$BOOT_ID" >"$REPORT.restart"
    restart_host 9>&-
    rc=$?
    [ "$rc" -eq 0 ] && exit 0
    rm -f "$REPORT.restart"
    if [ "$rc" -eq 75 ]; then
        result "Successful, restart postponed: $REASON_EN" "Erfolgreich, Neustart verschoben: $REASON_DE"
    else
        result "Restart failed, see the log" "Neustart fehlgeschlagen, siehe Protokoll"
    fi
    report_problem
    report_send 9>&-
    exit "$rc"
fi
