# pve-autoupdate

# 1. Erstellen Sie eine neue Datei, zum Beispiel unter /usr/local/bin/pve-autoupdate.sh
     nano /usr/local/bin/pve-autoupdate.sh
# 2. Die Datei ausführbar machen
     chmod +x /usr/local/bin/pve-autoupdate.sh
# 3. Cronjob einrichten mit crontab -e
     0 3 * * 0 /usr/local/bin/pve-autoupdate.sh >> /var/log/pve-autoupdate.log 2>&1
  Zeiten ggf. anpassen
