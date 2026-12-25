# PVE PBS Auto-Update

Änderungen: siehe [CHANGELOG.md](CHANGELOG.md). · [English version](README.md)

Geplante Updates für **Proxmox VE** und **Proxmox Backup Server**, mit ein paar Klicks in einer kleinen
Weboberfläche eingestellt. Du wählst Wochentage, Uhrzeit und Rhythmus. Der Host installiert seine Updates und
startet **nur neu, wenn es nötig ist** (meist nach einem neuen Kernel), und **nur, wenn es gerade gefahrlos geht**.

Die Weboberfläche gibt es auf **Deutsch und Englisch**.

> **Hinweis:** Das Tool ist in erster Linie für meinen eigenen Einsatz entstanden. Es installiert Updates und startet
> Hosts unbeaufsichtigt neu. Die Nutzung geschieht auf eigene Verantwortung. Probiere es zuerst auf einem unkritischen Host.
>
> Das ist eine frühe Version, die noch niemand Unabhängiges geprüft hat. Es ist **kein offizielles Proxmox-Projekt** und
> steht in keiner Verbindung zur Proxmox Server Solutions GmbH. Proxmox ist deren eingetragene Marke.

<p align="center">
  <img src=".github/readme/overview-de.png" alt="Zeitplan: Wochentage, Uhrzeit, Rhythmus, automatischer Neustart" width="80%"><br>
  <sub>Zeitplan: Wochentage, Uhrzeit, Rhythmus, automatischer Neustart</sub>
</p>

<table>
  <tr>
    <td width="50%"><img src=".github/readme/containers-de.png" alt="Auf Wunsch: ausgewählte LXC-Container mit aktualisieren"><br><sub>Auf Wunsch: ausgewählte LXC-Container mit aktualisieren</sub></td>
    <td width="50%"><img src=".github/readme/backup-server-de.png" alt="Dasselbe auf dem Backup Server, dunkel"><br><sub>Dasselbe auf dem Backup Server, dunkel</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src=".github/readme/check-de.png" alt="Prüfen, was einem Neustart gerade im Weg steht"><br><sub>Prüfen, was einem Neustart gerade im Weg steht</sub></td>
    <td width="50%"><img src=".github/readme/login-de.png" alt="Anmeldung mit dem Proxmox-Konto"><br><sub>Anmeldung mit dem Proxmox-Konto</sub></td>
  </tr>
</table>

## Installation

Als root auf dem Proxmox-VE-Host oder dem Backup Server:

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/soleil0815/pve-pbs-autoupdate/main/install.sh)"
```

Danach `https://<host>:8016` öffnen und mit dem Proxmox-Konto anmelden. Geplant ist erst etwas, wenn du den Zeitplan
einschaltest. Ist die Proxmox-Firewall aktiv, gib Port 8016 für dein Admin-Netz frei.

Im Cluster reicht für den Anfang ein Knoten, siehe [Cluster](#cluster).

### Das Tool aktualisieren

Es aktualisiert sich nie von selbst, sagt aber Bescheid: Einmal am Tag schaut es bei GitHub nach einem neuen Release. Gibt
es eins, bekommst du **eine** Mail, und die Weboberfläche zeigt einen Knopf zum Aktualisieren. Du kannst auch sofort nach
einer neuen Version suchen. Die Einstellungen bleiben, und startet die neue Weboberfläche nicht, kommt die alte Version
zurück. Den Installationsbefehl noch einmal auszuführen geht genauso. Im Cluster aktualisiert der Knopf alle Knoten.

Die tägliche Suche lässt sich in der Weboberfläche abschalten.

## Cluster

<img src=".github/readme/cluster-de.png" width="560" alt="Alle Knoten eines Clusters mit nächstem Update und Version">

Installiere das Tool auf einem Knoten und melde dich dort an. Die Seite zeigt alle Knoten des Clusters und installiert das
Tool mit einem Klick auf den anderen. Kommt später ein Knoten zum Cluster dazu, taucht er dort ebenfalls auf. Jeder Knoten
zeigt diese Seite, es ist also egal, welchen du öffnest.

Jeder Knoten hat seinen eigenen Zeitplan. Zum Ändern wählst du den Knoten in der Liste aus.

> [!TIP]
> **Stell für jeden Knoten eine andere Zeit ein**, zum Beispiel 3:00, 4:30 und 6:00 Uhr, oder verschiedene Tage. Neu
> startet zwar ohnehin immer nur ein Knoten, aber so trifft ein fehlerhaftes Paket nicht alle zugleich, und kein Knoten
> muss auf einen anderen warten.

Beim Aktualisieren des Tools kommt zuerst der Knoten dran, auf dem du bist, dann nacheinander die anderen. Klappt es bei
einem nicht, kehrt er zu seiner alten Version zurück, und die übrigen bleiben, wie sie sind.

Die Knoten nutzen den SSH-Zugang für root, den Proxmox selbst zwischen ihnen einrichtet. Backup Server kennen keinen
Cluster, dort hat jeder seine eigene Seite.

## Was bei einem Lauf passiert

1. Im Cluster müssen alle Knoten da sein. Sonst passiert nichts.
2. Ausgewählte LXC-Container werden aktualisiert, wenn du das eingeschaltet hast.
3. `apt-get update` und `apt-get dist-upgrade` auf dem Host. Vorhandene Konfigurationsdateien bleiben.
4. Ist ein Neustart nötig, müssen diese Prüfungen passen. Was es auf dem Host nicht gibt, entfällt:

| Prüfung | Neustart nur, wenn |
|---|---|
| Cluster | alle Stimmen da sind |
| Laufende Aufgaben | kein Backup, keine Migration, keine Prüfung und keine Garbage Collection läuft (offene Konsolen zählen nicht) |
| Ceph | `HEALTH_OK`; für den Neustart wird `noout` für diesen Host gesetzt |
| ZFS | alle Pools gesund sind und kein Resilvering läuft |
| iSCSI und SAN | die Speicher erreichbar sind und kein Multipath-Pfad ausgefallen ist |

Passt etwas nicht, wartet das Tool bis zu einer Stunde und verschiebt den Neustart dann auf den nächsten Lauf. Im
Cluster sorgt eine Sperre dafür, dass immer nur **ein Knoten zugleich** neu startet. Kommt ein Knoten nicht zurück,
bleiben die anderen oben.

Nach einem fehlgeschlagenen Update gibt es nie einen Neustart. Ein gepinnter Kernel (`proxmox-boot-tool kernel pin`)
wird beachtet.

Gäste, die nicht per HA umziehen, fahren mit dem Host herunter. Im Cluster hilft die HA-Shutdown-Policy `migrate`.

## Berichte

Nach jedem Lauf bekommst du einen Bericht: das Ergebnis, welche Pakete auf dem Host und in jedem Container aktualisiert
wurden, was übersprungen wurde und was schiefging. Startet der Host neu, kommt der Bericht etwa eine Minute, nachdem er
wieder da ist. **Kommt der Host nicht zurück, kommt auch kein Bericht.** Eine Überwachung ersetzt das also nicht.

Die Berichte gehen an die Benachrichtigungsziele, die du in Proxmox eingerichtet hast. In der Weboberfläche kannst du sie
auf Läufe beschränken, bei denen etwas zu tun ist, sie abschalten und eine Testmail schicken. Es gibt drei Versandwege:

| | Direkt über ein Ziel | Mit eigenem Typ | Als Mail an root |
|---|---|---|---|
| Verfügbar auf | Proxmox VE und Backup Server | Proxmox VE | Proxmox VE und Backup Server |
| Matcher | werden umgangen | Typ `pve-auto-update`, Schweregrad `info`, `warning` oder `error` | Typ `system-mail`, Schweregrad `unknown` |
| Voreinstellung | nein | neue Installationen | Installationen von vor 0.6.0, Backup Server |

**Direkt über ein Ziel** ist am einfachsten: Das Tool benutzt ein SMTP- oder Sendmail-Ziel, das in Proxmox eingerichtet
ist, mit dessen Server, Anmeldung und Absender. Du kannst einen oder mehrere Empfänger eintragen oder das Feld leer lassen,
dann gelten die Adressen aus dem Ziel. Mit Gotify- und Webhook-Zielen geht das nicht.

<img src=".github/readme/notifications-de.png" width="560" alt="Einstellungen der Benachrichtigungen mit Auswahl des Versandwegs">

### Die Testmail kommt nicht an?

**Direkt über ein Ziel:** Teste das Ziel in Proxmox. Klappt das, schau in den Spamordner und ins Protokoll des Tools.

**Bei den anderen beiden Wegen** hält sie vermutlich ein Benachrichtigungs-Matcher in Proxmox zurück. Ein Matcher, der nur `warning` und `error`
durchlässt, verwirft Berichte ohne Probleme. Stell oben im Filter *Mindestens eine Unterregel trifft zu* ein und nimm eine
Regel vom Typ *Feldwert* dazu. Bleibt oben eingestellt, dass alle Regeln zutreffen müssen, kommt nichts durch, denn dann
müsste ein Bericht beides erfüllen.

- **Mit eigenem Typ:** Vergleichsart *Regex*, Feld `type`, Wert `^pve-auto-update$`. Unter *Exakt* steht der Typ nicht in
  der Liste, weil Proxmox dort nur seine eigenen Typen anbietet. Andere Systemmails bleiben draußen.
- **Als Mail an root:** Vergleichsart *Exakt*, Feld `type`, Wert `system-mail`. Damit kommen alle Mails durch, die auf dem
  Host an root gehen, zum Beispiel auch Ausgaben von Cronjobs.

<img src=".github/readme/matcher-de.png" alt="Benachrichtigungs-Matcher in Proxmox: Mindestens eine Unterregel trifft zu, Schweregrad warning oder error, Feld type ist system-mail" width="80%"><br>
<sub>Beispiel für die Mail an root</sub>

Prüfe außerdem, ob bei root eine Mailadresse hinterlegt ist (*Berechtigungen → Benutzer* oder *Zugriffskontrolle*), falls
dein Ziel an `root@pam` schickt. Proxmox VE und Backup Server haben jeweils eigene Einstellungen. Mehr dazu in der
[Proxmox-Dokumentation](https://pve.proxmox.com/wiki/Notifications).

Der eigene Typ nutzt das Perl-Modul `PVE::Notify`. Offiziell unterstützt Proxmox das für andere Programme nicht. Geht es
nach einem Proxmox-Update nicht mehr, landen die Berichte stattdessen bei root, und das Protokoll sagt es dir.

## LXC-Container

Standardmäßig aus. Du wählst die Container einzeln aus.

- Geht mit apt, apk, dnf, yum, zypper und pacman, also mit Debian, Devuan, Ubuntu, Alpine, Fedora, CentOS, AlmaLinux,
  Rocky Linux, openSUSE und Arch Linux. Nicht mit Gentoo und NixOS.
- Vor jedem Update entsteht ein Snapshot, der letzte bleibt liegen. Zurückspielen musst du ihn selbst. Kann der
  Speicher keine Snapshots, wird der Container übersprungen, außer du erlaubst es.
- Gestoppte und gesperrte Container werden übersprungen.
- Aktualisiert werden nur Systempakete, nicht Docker-Images oder an der Paketverwaltung vorbei installierte Programme.

## Sicherheit

- **Keine eigenen Konten.** Die Anmeldung prüft die Proxmox-API auf demselben Host, auch mit TOTP und
  Wiederherstellungsschlüsseln. WebAuthn geht nicht. Rein kommt nur, wer das System ändern und neu starten darf
  (`Sys.Modify` und `Sys.PowerMgmt` bei Proxmox VE, `Sys.PowerManagement` beim Backup Server). Das wird bei jeder Anfrage neu geprüft. Für die
  Container-Auswahl braucht es außerdem `VM.Audit`, `VM.Console` und `VM.Snapshot` auf `/vms`.
- Der Webserver läuft **ohne Root-Rechte**. Er kann über einen lokalen Socket nur eine feste Liste geprüfter Befehle
  an den Root-Teil schicken.
- Im Cluster reicht der Root-Teil diese Befehle über den SSH-Zugang von Proxmox an die anderen Knoten weiter, und jeder
  Knoten prüft sie noch einmal. Das Konto braucht für jeden Knoten die Rechte auf diesem Knoten. Das heißt aber auch: Wer
  den Webserver auf einem Knoten übernimmt, kann diese Befehle an alle Knoten schicken.
- Nach außen geht nur GitHub: für die neueste Versionsnummer (abschaltbar) und zum Installieren oder Aktualisieren des
  Tools. Ein Update muss ein angemeldeter Administrator starten, und installieren lässt sich nur das neueste Release.
- Er nutzt das Zertifikat der Proxmox-Oberfläche und braucht außer Python aus Debian nichts weiter.
- Für Berichte direkt über ein Mailziel liest der Root-Teil Server, Benutzername und Passwort dieses Ziels aus der
  Proxmox-Konfiguration. Das Passwort wird nicht kopiert, angezeigt oder protokolliert, und der Webserver bekommt es nie.
- **Port 8016 nie aus dem Internet erreichbar machen.**

Sicherheitslücken bitte wie in [SECURITY.md](SECURITY.md) beschrieben melden.

## Kommandozeile

Der Zeitplan ist ein **systemd-Timer, kein Cronjob**. In `crontab -l` taucht er deshalb nicht auf.

```sh
systemctl list-timers 'pve-auto-update*'   # der Zeitplan und der nächste Lauf
pve-auto-update.sh                # Textmenü
pve-auto-update.sh --self-update  # dieses Tool auf das neueste Release bringen
pve-auto-update.sh --update-all   # dasselbe, danach die anderen Knoten im Cluster
pve-auto-update.sh --test-mail    # Testmail an root schicken
pve-auto-update.sh --check        # Neustart-Bedingungen anzeigen, ändert nichts
journalctl -u pve-auto-update     # Protokoll der Läufe
```

## Entfernen

In der Weboberfläche unter *Komplett entfernen* oder:

```sh
pve-auto-update.sh --uninstall
```

Installierte Updates und Container-Snapshots bleiben.

## Lizenz

[AGPL-3.0](LICENSE)
