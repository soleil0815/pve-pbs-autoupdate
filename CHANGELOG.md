# Changelog

## 0.1.0 – 2026-12-25

First version.

- Web interface on port 8016 for Proxmox VE and Proxmox Backup Server, sign-in with the Proxmox account
- Schedule by weekday, time and week of the month
- Restart only if needed, after checking cluster, running tasks, Ceph, ZFS, iSCSI and SAN
- Cluster-wide lock: one node restarts at a time
- Optional updates of selected LXC containers with a snapshot before
- Finds old cron entries of root that run an upgrade and disables them on request
- Can be switched off or removed completely in the web interface
