# Changelog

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
