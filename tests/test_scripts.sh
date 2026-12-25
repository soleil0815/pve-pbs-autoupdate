#!/bin/sh
# Tests for install.sh and pve-auto-update.sh with stand-ins for the Proxmox
# commands. Changes files below /etc, /run and /usr/local: only run it as root in
# a throwaway container, never on a Proxmox host.
set -u
if command -v pveversion >/dev/null 2>&1 || command -v proxmox-backup-manager >/dev/null 2>&1; then
    echo "Not on a Proxmox host." >&2; exit 2
fi
[ "$(id -u)" -eq 0 ] || { echo "Please run as root in a throwaway container." >&2; exit 2; }
repo=$(cd "$(dirname "$0")/.." && pwd)
stub=/usr/local/sbin
failed=0
tmp=$(mktemp -d)
trap 'rm -f $stub/pveversion $stub/systemctl $stub/apt-get $stub/shutdown; rm -rf "$tmp"' EXIT

fake() { printf '#!/bin/sh\n%s\n' "$2" >"$stub/$1"; chmod 755 "$stub/$1"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $2"; failed=1; fi; }
as_nobody() { setpriv --reuid nobody --regid nogroup --clear-groups "$@"; }

fake pveversion :
fake systemctl 'echo inactive'
fake apt-get 'exit 0'
fake shutdown 'exit 0'    # the test machine itself may ask for a restart

# Files planted in the current folder must not be installed
mkdir "$tmp/planted"
printf '#!/bin/sh\necho PLANTED\n' >"$tmp/planted/pve-auto-update.sh"
: >"$tmp/planted/web.py"
out=$(cd "$tmp/planted" && SOURCE=https://127.0.0.1:9 sh -c "$(cat "$repo/install.sh")" 2>&1)
case $out in *PLANTED*) r=yes ;; *) r=no ;; esac
check "planted files are not installed" "$r" no

# The lock belongs to root alone
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
check "lock file mode" "$(stat -c %a /run/pve-auto-update.lock)" 600
if as_nobody flock -n /run/pve-auto-update.lock true 2>/dev/null; then r=yes; else r=no; fi
check "a normal user cannot take the lock" "$r" no

# Child processes do not inherit the lock
fake apt-get '[ "$1" = update ] && { setsid sleep 3 >/dev/null 2>&1 & }; exit 0'
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
if "$repo/pve-auto-update.sh" --run >/dev/null 2>&1; then r=free; else r=held; fi
check "a left-over process does not keep the lock" "$r" free
flock /run/pve-auto-update.lock sleep 2 &
sleep 1
if "$repo/pve-auto-update.sh" --run >/dev/null 2>&1; then r=free; else r=held; fi
check "a second run is refused" "$r" held
wait

# Only tasks of root count
cat >"$tmp/task" <<'EOF'
import os, sys
os.execv(sys.executable, ["task UPID:x:1:2:3:vzdump:1:r:", "-c", "import time; time.sleep(3)"])
EOF
chmod 755 "$tmp"; chmod 644 "$tmp/task"
as_nobody python3 "$tmp/task" 2>/dev/null &
sleep 1
"$repo/pve-auto-update.sh" --check | grep -q 'OK\] tasks_ok' && r=ok || r=blocked
check "a task of another user does not count" "$r" ok
wait
python3 "$tmp/task" 2>/dev/null &
sleep 1
"$repo/pve-auto-update.sh" --check | grep -q 'OK\] tasks_ok' && r=ok || r=blocked
check "a task of root counts" "$r" blocked
wait

# The request interface only accepts valid commands
for q in 'status' 'en set Sun;id 03:00 weekly yes' 'en set Sun 3:00 weekly yes' 'en set Sun 03:00 * yes' \
    'en containers yes 1/../x no' 'en containers yes 999 no' 'en news $(id)' 'en run' ''; do
    r=$(printf '%s\n' "$q" | "$repo/pve-auto-update.sh" --request | cut -d' ' -f1)
    check "refused: $q" "$r" ERROR
done
exit "$failed"
