# PVE PBS Auto-Update

Changes: see [CHANGELOG.md](CHANGELOG.md). · [Deutsche Version](README.de.md)

Scheduled updates for **Proxmox VE** and **Proxmox Backup Server**, set up with a few clicks in a small web
interface. Pick the weekdays, the time and how often. The host installs its updates and restarts **only if it has
to** (usually after a new kernel) and **only if it is safe** at that moment.

> **Note:** This tool was built primarily for my own use. It installs updates and restarts hosts unattended. If you
> use it, you do so at your own risk. Try it on a host that is not critical first.
>
> This is an early version. It has not been audited by a third party. It is **not an official Proxmox project** and
> not affiliated with Proxmox Server Solutions GmbH. Proxmox is their registered trademark.

The web interface is available in **English and German**.

<p align="center">
  <img src=".github/readme/overview-en.png" alt="Schedule: weekdays, time, how often, automatic restart" width="80%"><br>
  <sub>Schedule: weekdays, time, how often, automatic restart</sub>
</p>

<table>
  <tr>
    <td width="50%"><img src=".github/readme/containers-en.png" alt="Optional: update selected LXC containers too"><br><sub>Optional: update selected LXC containers too</sub></td>
    <td width="50%"><img src=".github/readme/backup-server-en.png" alt="The same on Proxmox Backup Server, dark mode"><br><sub>The same on Proxmox Backup Server, dark mode</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src=".github/readme/check-en.png" alt="Check what would prevent a restart right now"><br><sub>Check what would prevent a restart right now</sub></td>
    <td width="50%"><img src=".github/readme/login-en.png" alt="Sign in with your Proxmox account"><br><sub>Sign in with your Proxmox account</sub></td>
  </tr>
</table>

## Installation

As root on the Proxmox VE or Proxmox Backup Server host:

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/soleil0815/pve-pbs-autoupdate/main/install.sh)"
```

Then open `https://<host>:8016` and sign in with your Proxmox account. Nothing is scheduled until you switch the
schedule on. If the Proxmox firewall is active, allow port 8016 from your admin network.

In a cluster, one node is enough to start with, see [Cluster](#cluster).

### Updating the tool

It never updates itself, but it tells you: once a day it looks on GitHub for a new release. If there is one, root gets
**one** mail, and the web interface shows a button to update to it. You can also look for a new version right away. Your
settings are kept, and if the new web interface does not start, the old version is put back. Running the installation
command again works as well. In a cluster, the button updates all nodes.

The daily check can be switched off in the web interface.

## Cluster

<img src=".github/readme/cluster-en.png" width="560" alt="All nodes of a cluster with their next update and version">

Install the tool on one node and sign in there. The page lists all nodes of the cluster and installs the tool on the
others with one click. If you add a node to the cluster later, it shows up there as well. Every node shows this page, so
it does not matter which one you open.

Every node has its own schedule. Choose a node in the list to change it.

> [!TIP]
> **Give each node a different time**, for example 3:00, 4:30 and 6:00, or different days. Only one node restarts at a
> time anyway, but this way a bad package does not hit all nodes at once, and no node has to wait for another one.

When you update the tool, the node you are on goes first, then the others one after the other. If one of them fails, it
goes back to its old version and the rest stay as they are.

The nodes use the SSH access for root that Proxmox itself sets up between them. Backup Servers have no cluster, so each of
them has its own page.

## What happens in a run

1. In a cluster, all nodes must be online. Otherwise nothing happens.
2. Selected LXC containers are updated, if you switched that on.
3. `apt-get update` and `apt-get dist-upgrade` on the host. Existing configuration files are kept.
4. If a restart is needed, these checks must pass. What does not exist on the host is skipped:

| Check | Restart only if |
|---|---|
| Cluster | all votes are present |
| Running tasks | no backup, migration, verification or garbage collection is running (open consoles do not count) |
| Ceph | `HEALTH_OK`; `noout` is set for this host during the restart |
| ZFS | all pools are healthy, no resilvering |
| iSCSI and SAN | the storages are reachable and no multipath path has failed |

If a check fails, the tool waits for up to an hour and then postpones the restart to the next run. In a cluster, a
lock makes sure that only **one node restarts at a time**. If a node does not come back, the others stay up.

A failed update never leads to a restart. A pinned kernel (`proxmox-boot-tool kernel pin`) is respected.

Guests that are not moved by HA are shut down with the host. In a cluster, set the HA shutdown policy to `migrate`.

## Reports

After every run, root gets a mail: the result, which packages were updated on the host and in each container, what was
skipped and what went wrong. If the host restarts, the mail is sent about a minute after it is back up. **If it does not come back, there is
no mail**, so this does not replace monitoring.

Proxmox passes mails to root on to the notification targets you have set up. In the web interface you can choose to get
reports only if there is something to do, or never, and send a test mail.

**The test mail does not arrive?** Look at the notification matchers. Proxmox gives forwarded mails to root the type
`system-mail` and the severity `unknown`. A matcher that only lets `warning` and `error` through therefore drops them.

There are two ways to let them through:

- **Add a rule:** set the top of the filter to *at least one rule matches*, then add a rule of the type *match field* with
  the field `type` and the value `system-mail`. If the top stays at *all rules match*, nothing gets through, because
  then a mail would need both.
- **Add the severity `unknown`** to the existing severity rule.

Either way, all mails to root on this host get through, for example output of cron jobs as well, but no more `info`
messages than before.

<img src=".github/readme/matcher-de.png" alt="Notification matcher in Proxmox: at least one rule matches, severity warning or error, field type is system-mail" width="80%"><br>
<sub>Example of such a matcher (German interface)</sub>

Also check that root has a mail address (*Permissions → Users* or *Access Control*), if your target sends to `root@pam`.
Proxmox VE and Backup Server each have their own notification settings. See the
[Proxmox documentation](https://pve.proxmox.com/wiki/Notifications).

## LXC containers

Off by default. You choose the containers one by one.

- Works with apt, apk, dnf, yum, zypper and pacman, so with Debian, Devuan, Ubuntu, Alpine, Fedora, CentOS,
  AlmaLinux, Rocky Linux, openSUSE and Arch Linux. Not with Gentoo and NixOS.
- A snapshot is taken before each update, and the latest one is kept. Rolling back is up to you. If the storage has
  no snapshots, the container is skipped unless you allow it.
- Stopped and locked containers are skipped.
- Only system packages are updated, not Docker images or software installed outside the package manager.

## Security

- **No separate accounts.** Sign-in is checked by the Proxmox API on the same host, including TOTP and recovery
  keys. WebAuthn is not supported. Only accounts that may modify and restart the system get in (`Sys.Modify` plus
  `Sys.PowerMgmt` on Proxmox VE or `Sys.PowerManagement` on Backup Server). This is checked again on every request. Selecting
  containers also needs `VM.Audit`, `VM.Console` and `VM.Snapshot` on `/vms`.
- The web server runs **without root rights**. It can only send a fixed list of validated commands to the root part
  through a local socket.
- In a cluster, the root part passes these commands on to the other nodes over the SSH access of Proxmox, and each node
  checks them again. For every node, the account needs the rights on that node. It also means: whoever takes over the web
  server on one node can send these commands to all nodes.
- The only outside contact is GitHub, to read the newest version number (can be switched off) and to install
  or update the tool. An update has to be started by a signed-in administrator, and only the newest release can be installed.
- It uses the certificate of the Proxmox web interface and has no dependencies besides Python from Debian.
- **Never expose port 8016 to the internet.**

Please report vulnerabilities as described in [SECURITY.md](SECURITY.md).

## Command line

The schedule is a **systemd timer, not a cron job**, so `crontab -l` does not show it.

```sh
systemctl list-timers 'pve-auto-update*'   # the schedule and the next run
pve-auto-update.sh                # text menu
pve-auto-update.sh --self-update  # update this tool to the newest release
pve-auto-update.sh --update-all   # the same, and then the other nodes of the cluster
pve-auto-update.sh --test-mail    # send a test mail to root
pve-auto-update.sh --check        # show the restart checks, changes nothing
journalctl -u pve-auto-update     # log of the runs
```

## Removing it

In the web interface under *Remove completely*, or:

```sh
pve-auto-update.sh --uninstall
```

Installed updates and container snapshots stay.

## License

[AGPL-3.0](LICENSE)
