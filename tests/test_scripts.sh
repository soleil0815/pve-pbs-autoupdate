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
trap 'rm -f $stub/pveversion $stub/systemctl $stub/apt-get $stub/shutdown $stub/sendmail $stub/dpkg-query $stub/curl $stub/ssh $stub/systemd-run $stub/proxmox-backup-manager; rm -rf "$tmp"' EXIT

fake() { printf '#!/bin/sh\n%s\n' "$2" >"$stub/$1"; chmod 755 "$stub/$1"; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $2"; failed=1; fi; }
as_nobody() { setpriv --reuid nobody --regid nogroup --clear-groups "$@"; }

fake pveversion :
fake systemctl 'echo inactive'
fake apt-get 'exit 0'
fake shutdown 'exit 0'    # the test machine itself may ask for a restart

fake sendmail "cat >>$tmp/mail"
subjects() { sed -n 's/^Subject: =?UTF-8?B?\(.*\)?=$/\1/p' "$tmp/mail" 2>/dev/null | while read -r x; do echo "$x" | base64 -d; echo; done; }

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

# The report about a run. A changed package and a pretended new kernel.
state=/var/lib/pve-auto-update
node=$(uname -n | cut -d. -f1)
echo LANGUAGE=en >/etc/pve-auto-update.conf
fake dpkg-query "cat $tmp/packages"
fake apt-get "[ \$1 = dist-upgrade ] && echo 'installed foo 2' >$tmp/packages; exit 0"
rm -f /run/reboot-required /run/reboot-required.pkgs
echo "installed foo 1" >"$tmp/packages"; rm -f "$tmp/mail"
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
check "report without a restart" "$(subjects)" "$node: packages updated: 1"
sed '1,/^$/d' "$tmp/mail" | base64 -d | grep -q '    foo 1 -> 2' && r=yes || r=no
check "the report lists the package" "$r" yes

: >/run/reboot-required
echo "installed foo 1" >"$tmp/packages"; rm -f "$tmp/mail"
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
check "no report before the restart" "$(subjects)" ""
"$repo/pve-auto-update.sh" --after-restart
check "no report without a real restart" "$(subjects)" ""
echo other >"$state/report.restart"
MAIL_DELAY=0 "$repo/pve-auto-update.sh" --after-restart
check "report after the restart" "$(subjects)" "$node: packages updated: 1, restarted"
"$repo/pve-auto-update.sh" --after-restart
check "only one report" "$(subjects | wc -l)" 1

# A new run before the report was sent must not swallow it
echo "installed foo 1" >"$tmp/packages"; rm -f "$tmp/mail"
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
echo other >"$state/report.restart"
rm -f /run/reboot-required
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
MAIL_DELAY=0 "$repo/pve-auto-update.sh" --after-restart
check "a new run sends the waiting report first" "$(subjects)" "$node: packages updated: 1, restarted
$node: nothing to update on the host"

fake apt-get 'exit 100'
rm -f "$tmp/mail"; echo MAIL=problems >>/etc/pve-auto-update.conf
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
check "report about a failed update" "$(subjects)" "$node: please check - Update failed, see the log"
rm -f "$tmp/mail"; echo MAIL=never >>/etc/pve-auto-update.conf
"$repo/pve-auto-update.sh" --run >/dev/null 2>&1
check "no report if switched off" "$(subjects)" ""
rm -f /etc/pve-auto-update.conf

# The tool updates itself from the newest release. curl hands out files from a folder.
current=$(sed -n 's/^VERSION=//p' "$repo/pve-auto-update.sh")
rel=$tmp/release
mkdir -p "$rel" /etc/pve/local
: >/etc/pve/local/pve-ssl.pem; : >/etc/pve/local/pve-ssl.key
cat >"$stub/curl" <<EOF
#!/bin/sh
while [ \$# -gt 1 ]; do [ "\$1" = -o ] && out=\$2; shift; done
echo "\$1" >>$tmp/urls
case \$1 in
    *api.github.com*) cp $rel/latest "\$out" ;;
    */v9.9.9/*) cp "$rel/\${1##*/}" "\$out" ;;
    *) exit 22 ;;
esac
EOF
chmod 755 "$stub/curl"
self=/usr/local/bin/pve-auto-update.sh
ask() { echo "$1" | "$self" --request 2>/dev/null; }
installed() { sed -n 's/^VERSION=//p' "$self"; }
release() {
    echo '{"tag_name": "v9.9.9"}' >"$rel/latest"
    cp "$repo/install.sh" "$repo/web.py" "$rel/"
    sed 's/^VERSION=.*/VERSION=9.9.9/' "$repo/pve-auto-update.sh" >"$rel/pve-auto-update.sh"
}
sh "$repo/install.sh" >/dev/null 2>&1
check "installed" "$(installed)" "$current"

release
python3 -m http.server 8016 --bind 127.0.0.1 --directory "$rel" >/dev/null 2>&1 &
server=$!
sleep 1
SETTLE=0 "$self" --self-update >/dev/null 2>&1
check "the newest release is installed" "$(installed)" 9.9.9
if grep -v api.github.com "$tmp/urls" | grep -qv '/v9.9.9/'; then r=no; else r=yes; fi
check "all files come from the tag" "$r" yes

sh "$repo/install.sh" >/dev/null 2>&1
release; echo 'VERSION=9.9.8' >"$rel/pve-auto-update.sh"
SETTLE=0 "$self" --self-update >/dev/null 2>&1
check "wrong version inside: nothing changes" "$(installed)" "$current"
release; echo 'def x(:' >"$rel/web.py"
SETTLE=0 "$self" --self-update >/dev/null 2>&1
check "damaged file: nothing changes" "$(installed)" "$current"
release; echo '{"tag_name": "v0.0.1"}' >"$rel/latest"
SETTLE=0 "$self" --self-update >/dev/null 2>&1
check "never back to an older version" "$(installed)" "$current"
release; echo '{"tag_name": "v9.9.9;id"}' >"$rel/latest"; rm -f "$state/newest"
SETTLE=0 "$self" --self-update >/dev/null 2>&1
check "an invalid version number is ignored" "$(installed)" "$current"

kill "$server"; wait "$server" 2>/dev/null
release
SETTLE=0 "$self" --self-update >/dev/null 2>&1
check "web interface does not start: old version is back" "$(installed)" "$current"
if cmp -s "$repo/web.py" /usr/local/lib/pve-auto-update/web.py; then r=yes; else r=no; fi
check "old web interface is back" "$r" yes
check "the failure is remembered" "$(sed -n 1p "$state/self-update")" "Version 9.9.9 does not start, $current is back in place"
sh "$repo/install.sh" >/dev/null 2>&1
if [ -e "$state/self-update" ]; then r=yes; else r=no; fi
check "a new installation clears the failure" "$r" no
"$self" --uninstall >/dev/null 2>&1
rm -rf /etc/pve "$stub/curl"

# Notifications with a type of their own. PVE::Notify is a stand-in that writes down
# what it gets.
perl_dir=/usr/share/perl5/PVE
templates=/usr/share/pve-manager/templates/default
mkdir -p "$perl_dir" "$templates" /etc/pve/local; : >/etc/pve/local/pve-ssl.pem; : >/etc/pve/local/pve-ssl.key
echo 'package PVE::Cluster; sub cfs_update {} 1;' >"$perl_dir/Cluster.pm"
echo 'package PVE::INotify; sub nodename { "pve1" } 1;' >"$perl_dir/INotify.pm"
cat >"$perl_dir/Notify.pm" <<EOF
package PVE::Notify;
sub common_template_data { return { hostname => "pve1" } }
sub notify {
    my (\$severity, \$template, \$data, \$fields) = @_;
    die "refused\\n" if -e "$tmp/refuse";
    open(my \$f, ">>:encoding(UTF-8)", "$tmp/notified") or die;
    print \$f "\$severity \$template \$fields->{type} \$fields->{hostname} \$data->{subject}\\n\$data->{message}";
}
1;
EOF
sh "$repo/install.sh" >/dev/null 2>&1
via() { echo 'en status' | "$self" --request | sed -n 's/^VIA=//p'; }
fake apt-get 'exit 0'
rm -f /etc/pve-auto-update.conf "$tmp/mail"
check "new installation: own type" "$(via)" proxmox
printf 'LANGUAGE=de\nMAIL=always\nNEWS=yes\n' >/etc/pve-auto-update.conf
check "existing installation: stays with the mail to root" "$(via)" root
check "older web interface without the choice" "$(echo 'de notify always yes' | "$self" --request)$(via)" OKroot
check "choose the own type" "$(echo 'de notify always yes proxmox' | "$self" --request)$(via)" OKproxmox
check "refused: other way" "$(echo 'en notify always yes x' | "$self" --request)" "ERROR Invalid input"
"$self" --test-mail
check "type, severity and umlauts" "$(sed -n '1p;/Läufe/p' "$tmp/notified" | tr '\n' '|')" "info pve-auto-update pve-auto-update pve1 $(uname -n | cut -d. -f1): Testmail|Wenn du sie liest, kommen auch die Berichte über die Läufe und die|"
if [ -e "$tmp/mail" ]; then r=yes; else r=no; fi
check "no mail to root as well" "$r" no
check "templates" "$(cat "$templates"/pve-auto-update-*.hbs | tr '\n' '|')" "<html><body><pre>{{ message }}</pre></body></html>|{{ message }}|{{ subject }}|"
: >"$tmp/refuse"
if "$self" --test-mail 2>/dev/null; then r=yes; else r=no; fi
check "a refused test is an error" "$r" no
rm -f "$tmp/notified" "$tmp/mail"
"$self" --run >/dev/null 2>&1
check "a refused report goes to root" "$(subjects | grep -c .)" 1
rm -f "$tmp/refuse" "$tmp/mail"
"$self" --run >/dev/null 2>&1
check "report without problems" "$(sed -n 1p "$tmp/notified" | cut -d' ' -f1-3)" "info pve-auto-update pve-auto-update"
rm -f "$tmp/notified"; fake apt-get 'exit 100'
"$self" --run >/dev/null 2>&1
check "failed update" "$(sed -n 1p "$tmp/notified" | cut -d' ' -f1)" error
fake apt-get 'exit 0'
"$self" --uninstall >/dev/null 2>&1
check "templates are removed" "$(ls "$templates")" ""
rm -rf /etc/pve "$perl_dir" /usr/share/pve-manager

# Straight through a mail target that is set up in Proxmox. A small SMTP server writes
# down what it gets, and refuses recipients that start with "no".
cat >"$tmp/smtp.py" <<'EOF'
import socketserver, sys
class H(socketserver.StreamRequestHandler):
    def handle(self):
        def say(x): self.wfile.write(x + b"\r\n")
        say(b"220 x")
        with open(sys.argv[1], "ab") as f:
            for line in self.rfile:
                word = line[:4].upper()
                if word == b"EHLO": say(b"250-x"); say(b"250 AUTH PLAIN")
                elif word == b"AUTH": f.write(line); say(b"235 ok")
                elif word == b"RCPT" and b"<no" in line: say(b"550 no")
                elif word == b"RCPT": f.write(line); say(b"250 ok")
                elif word == b"QUIT": say(b"221 x"); return
                elif word == b"DATA":
                    say(b"354 x")
                    for line in self.rfile:
                        if line == b".\r\n": break
                    say(b"250 ok")
                else: say(b"250 ok")
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", 8025), H).serve_forever()
EOF
python3 "$tmp/smtp.py" "$tmp/smtp" &
server=$!
sleep 1
rm -f "$stub/pveversion"; fake proxmox-backup-manager 'exit 0'
mkdir -p /etc/proxmox-backup
: >/etc/proxmox-backup/proxy.pem; : >/etc/proxmox-backup/proxy.key
printf 'user: root@pam\n\temail root@example.com\n' >/etc/proxmox-backup/user.cfg
printf 'smtp: other\n\tpassword wrong\n\nsmtp: mine\n\tpassword geh eim#ü\n' >/etc/proxmox-backup/notifications-priv.cfg
printf 'smtp: mine\n\tserver 127.0.0.1\n\tport 8025\n\tmode insecure\n\tusername me\n\tfrom-address pbs@example.com\n\tmailto a@example.com\n\tmailto-user root@pam\n\nsmtp: off\n\tserver x\n\tdisable true\n' >/etc/proxmox-backup/notifications.cfg
rm -f /etc/pve-auto-update.conf "$tmp/mail"
sh "$repo/install.sh" >/dev/null 2>&1
check "targets of the Backup Server" "$(ask 'en status' | grep '^TARGET\|^VIA\|^OWN' | tr '\n' ' ')" "VIA=root TARGET=mail-to-root|root@example.com TARGET=mine|a@example.com, root@example.com "
check "choose a target" "$(ask 'en notify always yes target:mine -')" OK
"$self" --test-mail
check "password and recipients of the target" "$(tr -d '\r' <"$tmp/smtp" | tr '\n' ' ')" "AUTH PLAIN $(printf '\0me\0geh eim#ü' | base64) rcpt to:<a@example.com> rcpt to:<root@example.com> "
rm -f "$tmp/smtp"
check "recipients of its own" "$(ask 'en notify always yes target:mine x@example.com,y@example.org')" OK
"$self" --test-mail
check "sent to these" "$(tr -d '\r' <"$tmp/smtp" | grep rcpt | tr '\n' ' ')" "rcpt to:<x@example.com> rcpt to:<y@example.org> "
for bad in 'target:mine a' 'target:mine -x@y' 'target:mine a@b,' 'target:mine a@b@c' 'target:mine a@b;id' 'target:-x -' 'target:a/b -' 'proxmox -'; do
    check "refused: $bad" "$(ask "en notify always yes $bad")" "ERROR Invalid input"
done
ask 'en notify always yes target:mine x@example.com,no@example.org' >/dev/null
if "$self" --test-mail 2>/dev/null; then r=yes; else r=no; fi
check "a refused recipient is an error in the test" "$r" no
ask 'en notify always yes target:gone -' >/dev/null
rm -f "$tmp/mail"
"$self" --run >/dev/null 2>&1
check "target is gone: the report goes to root" "$(subjects | grep -c .)" 1
kill "$server"; wait "$server" 2>/dev/null
"$self" --uninstall >/dev/null 2>&1
rm -rf /etc/proxmox-backup "$stub/proxmox-backup-manager"; fake pveversion :

# Other nodes of a cluster. ssh is a stand-in that answers for each address.
sh "$repo/install.sh" >/dev/null 2>&1 || { mkdir -p /etc/pve/local; : >/etc/pve/local/pve-ssl.pem; : >/etc/pve/local/pve-ssl.key; sh "$repo/install.sh" >/dev/null 2>&1; }
mkdir -p /etc/pve/nodes/old; : >/etc/pve/corosync.conf; : >/etc/pve/nodes/old/ssh_known_hosts
cat >/etc/pve/.members <<EOF
{"nodename": "$(uname -n | cut -d. -f1)", "nodelist": {
 "$(uname -n | cut -d. -f1)": {"id": 1, "online": 1, "ip": "10.0.0.1"},
 "busy": {"id": 2, "online": 1, "ip": "10.0.0.2"}, "gone": {"id": 3, "online": 0, "ip": "10.0.0.3"},
 "new": {"id": 4, "online": 1, "ip": "10.0.0.4"}, "newer": {"id": 5, "online": 1, "ip": "10.0.0.5"},
 "old": {"id": 6, "online": 1, "ip": "10.0.0.6"}, "xbad": {"id": 7, "online": 1, "ip": "10.0.0.7"},
 "zlast": {"id": 8, "online": 1, "ip": "10.0.0.8"}}}
EOF
cat >"$stub/ssh" <<EOF
#!/bin/sh
echo "\$*" >>$tmp/ssh
case \$* in
    *take-over*)
        cat >/dev/null
        case \$* in *10.0.0.2*) echo busy; r=75 ;; *10.0.0.7*) echo xbad; r=1 ;; *10.0.0.4*) echo new; r=0 ;; *) echo other; r=0 ;; esac >>$tmp/pushed
        case \$* in *10.0.0.2*) exit 75 ;; *10.0.0.7*) exit 1 ;; esac; exit 0 ;;
    *sed*) case \$* in *10.0.0.4*) ;; *10.0.0.5*) echo 99.0.0 ;; *) echo 0.4.0 ;; esac ;;
    *--request*)
        cat >>$tmp/lines
        case \$* in *10.0.0.4*) exit 127 ;; *10.0.0.7*) exit 255 ;; *) printf 'OK\nVERSION=0.4.0\nDAYS=Sun\n' ;; esac ;;
esac
EOF
fake systemd-run "echo \"\$*\" >>$tmp/run"
chmod 755 "$stub/ssh"
check "overview" "$(ask 'en overview' | tr '\n' ' ')" "OK HOST=busy STATE=ok VERSION=0.4.0 HOST=gone STATE=offline HOST=new STATE=missing HOST=newer STATE=ok VERSION=0.4.0 HOST=old STATE=ok VERSION=0.4.0 HOST=xbad STATE=unreachable HOST=zlast STATE=ok VERSION=0.4.0 "
if grep -q 10.0.0.3 "$tmp/ssh"; then r=yes; else r=no; fi
check "an offline node is not contacted" "$r" no
check "the host key of the node is checked" "$(grep 10.0.0.6 "$tmp/ssh" | head -n 1)" "-e none -o BatchMode=yes -o ConnectTimeout=5 -o HostKeyAlias=old -o UserKnownHostsFile=/etc/pve/nodes/old/ssh_known_hosts -o GlobalKnownHostsFile=none root@10.0.0.6 $self --request"
rm -f "$tmp/lines"
ask 'de on old set Mon 04:00 weekly yes' >/dev/null
check "a command reaches the other node unchanged" "$(cat "$tmp/lines")" "de set Mon 04:00 weekly yes"
rm -f "$tmp/lines"
for bad in 'on old on zlast off' 'on old selfupdate' 'on old push new' 'on -oProxyCommand=x status' 'on ../x status' 'on old;id status' 'on old' 'push -x' 'push a/b' 'push'; do
    check "refused: $bad" "$(ask "en $bad")" "ERROR Invalid input"
done
if [ -e "$tmp/lines" ]; then r=yes; else r=no; fi
check "nothing refused was passed on" "$r" no
check "unknown node" "$(ask 'en on nobody status')" "ERROR nobody cannot be reached"
"$self" --spread >/dev/null 2>&1
check "older nodes only, a busy one is skipped, stop after a failure" "$(tr '\n' ' ' <"$tmp/pushed")" "busy other xbad "
check "the nodes left out are named" "$(sed -n 1p "$state/self-update")" "Not updated: busy xbad"
rm -f "$tmp/pushed"
"$self" --spread all >/dev/null 2>&1
check "with all, missing nodes too" "$(tr '\n' ' ' <"$tmp/pushed")" "busy new other xbad "
ask 'en rollout' >/dev/null
check "rollout runs as a unit of its own" "$(tail -n 1 "$tmp/run")" "--quiet --collect --unit=pve-auto-update-self $self --spread all"
rm -f /etc/pve/corosync.conf
"$self" --uninstall >/dev/null 2>&1
rm -rf /etc/pve "$stub/ssh" "$stub/systemd-run"

# The request interface only accepts valid commands
for q in 'status' 'en set Sun;id 03:00 weekly yes' 'en set Sun 3:00 weekly yes' 'en set Sun 03:00 * yes' \
    'en containers yes 1/../x no' 'en containers yes 999 no' 'en notify always' 'en notify $(id) yes' 'en run' ''; do
    r=$(printf '%s\n' "$q" | "$repo/pve-auto-update.sh" --request | cut -d' ' -f1)
    check "refused: $q" "$r" ERROR
done
exit "$failed"
