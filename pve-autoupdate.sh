#!/bin/bash

# ==============================================================================
# PROXMOX AUTOMATIC UPDATE & SMART REBOOT SKRIPT
# ==============================================================================
# Beschreibung: Aktualisiert das System und startet den Node nur bei Bedarf neu.
# ==============================================================================

export DEBIAN_FRONTEND=noninteractive

echo "=== [%s] Starte Proxmox System-Update ===\n" "$(date '+%Y-%m-%d %H:%M:%S')"

# 1. Paketlisten aktualisieren
apt-get update -y

# 2. System-Upgrade durchführen (dist-upgrade ist wichtig für Proxmox-Kernel)
apt-get dist-upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"

# 3. Nicht mehr benötigte Pakete aufräumen
apt-get autoremove -y
apt-get clean

echo "=== Update-Vorgang abgeschlossen ==="

# 4. Prüfen, ob ein Reboot erforderlich ist
REBOOT_REQUIRED=false

# Prüfung A: Standard Debian/Ubuntu Reboot-Flag vorhanden?
if [ -f /var/run/reboot-required ]; then
    echo "[INFO] Reboot-Flag von APT gefunden."
    REBOOT_REQUIRED=true
fi

# Prüfung B: Läuft aktuell der neueste installierte Kernel?
# Ermittelt den neuesten installierten Proxmox-Kernel in /boot
LATEST_KERNEL=$(ls -v /boot/vmlinuz-* 2>/dev/null | grep -E 'pve|proxmox' | tail -n 1 | sed -r 's/.*vmlinuz-(.*)/\1/')
# Ermittelt den aktuell geladenen Kernel im RAM
CURRENT_KERNEL=$(uname -r)

if [ -n "$LATEST_KERNEL" ] && [ "$CURRENT_KERNEL" != "$LATEST_KERNEL" ]; then
    echo "[INFO] Kernel-Abweichung erkannt!"
    echo "       Geladener Kernel:  $CURRENT_KERNEL"
    echo "       Neuester Kernel:   $LATEST_KERNEL"
    REBOOT_REQUIRED=true
fi

# 5. Reboot-Logik ausführen
if [ "$REBOOT_REQUIRED" = true ]; then
    echo "[ACHTUNG] Ein Neustart des Proxmox-Nodes ist erforderlich."
    
    # HINWEIS FÜR CLUSTER: Falls Sie ein Cluster nutzen, sollten Sie hier 
    # stattdessen 'ha-manager migrate' Befehle einbauen!
    
    echo "[INFO] Leite Neustart ein..."
    sleep 5
    /sbin/shutdown -r now
else
    echo "[INFO] Kein Neustart notwendig. System ist auf dem neuesten Stand."
fi
