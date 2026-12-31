# Changelog

## 0.8.1 – 2026-12-31

- The browser tab shows the name of the program on every page, for example "Proxmox Auto-Update – Sign in".

## 0.8.0 – 2026-12-31

- **Tidier web interface.** The version of the tool is at the top: up to date and when it was last checked, or a new version
  with the button to update. In a cluster this is there on every node you choose.
- "Update host now", the log and the check of the restart conditions are next to the next and the last run.
- Schedule, containers and notifications are folded up and show what is set. Click one to change it.
- The nodes of a cluster take up less space, and the chosen one is marked.

## 0.7.2 – 2026-12-30

- **Fixed: no report although updates were installed.** The setting "Only if there is something to do" only reported
  problems. It is now called "Only if something was updated or went wrong" and does just that, for the host and for
  containers. Your setting is kept.
- After a restart, the report is sent five minutes after the host has finished booting instead of one, so that network and
  mail server are ready.
- The log says whether the report was sent, failed, or was left out because of the setting.

## 0.7.1 – 2026-12-26

- **Mails only go straight through a mail target** that is set up in Proxmox. The mail to root through the matchers is gone.
  Until you choose a target, the first one set up is used. Please send a test mail once.
- You can remove matcher rules made for this tool.
- If a mail cannot be sent, the tool tries three times and then shows it on the page. The test mail says why it failed.

## 0.7.0 – 2026-12-26

- **Reports straight through a mail target**, past the matchers, on Proxmox VE and Backup Server. The tool uses an SMTP or
  sendmail target that is already set up in Proxmox, with its server, sign-in and sender. No matcher has to be changed.
- **Recipients of your own:** enter one or more addresses, or leave the field empty for those of the target.
- If the target is gone or the mail server refuses the mail, the report goes to root as before.
- **Removed:** the notification type of its own from 0.6.0. The direct way is simpler and also works on Backup Server. If
  you had chosen it, the update switches to the first mail target you set up, or to the mail to root if there is none. You can remove
  a matcher rule for `pve-auto-update`.

## 0.6.0 – 2026-12-26

- **Notifications with a type of their own** on Proxmox VE: reports, hints about new versions and the test have the type
  `pve-auto-update`. A matcher can let exactly these through and leave out other system mails, such as those of cron jobs.
  They also have a real severity: `info` if all is well, `warning` if there is something to do, `error` if a run failed.
- New installations use this. **Existing ones keep the mail to root** until you change it under Notifications, because
  their matchers are made for it.
- Backup Server stays with the mail to root. It has no way to send a notification with another type.
- The test mail now saves the notification settings first, so that it tests what is selected.

## 0.5.0 – 2026-12-25

- **The whole cluster on one page:** every node shows all nodes with their next update, last run and version. Choose one
  to change its schedule, containers and notifications without signing in there.
- **Install once:** the page shows which nodes do not have the tool yet and installs it there with one click. The same
  goes for nodes added to the cluster later.
- **Update once:** "Update to …" updates this node first and then the others one after the other. A node that does not
  come up goes back to its old version, and the rest stay as they are.
- Each node still has its own schedule. The account needs the rights on every node it changes.
- The nodes talk over the SSH access that Proxmox sets up between them. Backup Servers have no cluster and stay separate.

## 0.4.0 – 2026-12-25

- **Update the tool with a button:** if there is a new version, the web interface offers "Update to …". It still never
  updates itself. All files come from the tag of the release, are checked before they are installed, and if the web
  interface does not start afterwards, the old version is put back.
- Button to look for a new version right away, on the command line `pve-auto-update.sh --self-update`.
- Only published releases are reported as new. They exist only after the tests on GitHub have passed.

## 0.3.1 – 2026-12-25

- **Report after a restart:** it got lost if a new run was started before it had been sent. A waiting report is now sent
  first.
- It is now sent about a minute after the boot has finished. Right after the boot, network, name server or mail target
  may not be ready yet, for example if they run in a guest of the same host.

## 0.3.0 – 2026-12-25

- **Report about every run** as a mail to root: result, updated, new and removed packages of the host and of each
  container, skipped containers and errors with the last lines of the log. If the host restarts, the report is sent once
  it is back, with the running kernel. Proxmox passes the mail on to its notification targets.
- To choose in the web interface: after every run, only if there is something to do, or never.
- Button for a test mail, also `pve-auto-update.sh --test-mail`. The web interface and the README explain which
  notification matcher setting in Proxmox can hold the mails back.

## 0.2.1 – 2026-12-25

Changes from a first security review by Claude, the AI that also wrote the code. It is not an independent audit.

- **Installer:** the command from the README could take the program files from the current folder instead of GitHub. In a
  folder that others can write to, foreign code could have been installed as root. Files next to `install.sh` are now
  only used when `install.sh` itself is started from there.
- **Rights are checked on every request.** A disabled account or withdrawn rights used to take effect only when the
  session ended, after an hour at the latest.
- **Containers** can only be seen and selected by accounts that also have rights on the guests (`VM.Audit`, `VM.Console`
  and `VM.Snapshot` on `/vms`).
- **Runs could be blocked** by any local user, or by a left-over process that had inherited the lock. A process with a
  made-up name could hold up the restart.
- **Sign-in limit:** all addresses of an IPv6 network (/64) now count as one.
- **Connections:** a request has to arrive within 30 seconds, and one address can hold at most 10 connections.
- The backup of the crontab is only readable by root.
- Tests for most of this in `tests/`, run with stand-ins for the Proxmox commands.

## 0.2.0 – 2026-12-25

- **English and German:** web interface, text menu, log and installer. The web interface follows the browser and can be
  switched at the bottom of the page. The log uses the language in which the settings were last saved.
- **New versions:** once a day the tool looks on GitHub for a new version, shows it in the web interface and sends root
  one mail per version. Can be switched off. Nothing is installed by itself.
- The web interface, the menu and the README say where the schedule is found on the host: it is a systemd timer, not a
  cron job.
- Command line options in English (`--check`, `--uninstall` …). The German ones of 0.1.0 still work.
- Settings of 0.1.0 are taken over when updating.

## 0.1.0 – 2026-12-25

First version.

- Web interface on port 8016 for Proxmox VE and Proxmox Backup Server, sign-in with the Proxmox account
- Schedule by weekday, time and week of the month
- Restart only if needed, after checking cluster, running tasks, Ceph, ZFS, iSCSI and SAN
- Cluster-wide lock: one node restarts at a time
- Optional updates of selected LXC containers with a snapshot before
- Finds old cron entries of root that run an upgrade and disables them on request
- Can be switched off or removed completely in the web interface
