#!/usr/bin/env python3
"""Weboberfläche für pve-auto-update.

Läuft ohne root-Rechte. Die Anmeldung prüft die Proxmox-API auf diesem Host
(Proxmox VE oder Backup Server), eigene Benutzer gibt es nicht. Befehle gehen
über einen Unix-Socket an "pve-auto-update.sh --anfrage".

Nur Python-Standardbibliothek.

SPDX-License-Identifier: AGPL-3.0-only
https://github.com/soleil0815/pve-pbs-autoupdate
"""
import argparse
import hmac
import html
import http.client
import http.cookies
import json
import os
import re
import secrets
import socket
import ssl
import sys
import threading
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlencode, urlsplit

SOCKET = "/run/pve-auto-update.sock"
COOKIE = "__Host-pve-auto-update"
LEERLAUF = 15 * 60        # Abmeldung nach Untätigkeit
MAX_DAUER = 60 * 60       # spätestens dann neu anmelden
MAX_BODY = 32768
MAX_FEHLVERSUCHE = 5      # je Adresse in SPERRZEIT
SPERRZEIT = 5 * 60

TAGE = [("Mon", "Mo"), ("Tue", "Di"), ("Wed", "Mi"), ("Thu", "Do"),
        ("Fri", "Fr"), ("Sat", "Sa"), ("Sun", "So")]
RHYTHMEN = [("woche", "Jede Woche"), ("zwei", "1. und 3. Woche im Monat"),
            ("monat", "1. Woche im Monat")]
TYPEN = {"pve": "Proxmox VE", "pbs": "Proxmox Backup Server", "beide": "Proxmox VE und Backup Server"}
HINWEIS_PVE = ("Vorher wird geprüft, ob Cluster und Speicher in Ordnung sind und nichts mehr läuft. "
               "Gäste, die nicht per HA umziehen, gehen dabei kurz aus.")
HINWEIS_PBS = ("Vorher wird geprüft, ob der Speicher in Ordnung ist und kein Backup, "
               "keine Prüfung und keine Garbage Collection läuft.")
WOCHENTAG = ["Mo", "Di", "Mi", "Do", "Fr", "Sa", "So"]

e = html.escape


def log(text):
    # Zeilenumbrüche entfernen, damit niemand Protokollzeilen fälschen kann
    print(re.sub(r"[^\x20-\x7e\u00a0-\uffff]", "?", text), file=sys.stderr, flush=True)


class Fehler(Exception):
    """Meldung, die dem Benutzer angezeigt werden darf."""


class ZweiterFaktor(Exception):
    def __init__(self, ticket):
        super().__init__()
        self.ticket = ticket


# --- Proxmox-API --------------------------------------------------------------

class Api:
    def __init__(self, port):
        self.port = port
        self.pve = port == 8006
        # Nur Loopback und meist selbst signiert, daher keine Zertifikatsprüfung
        self.ctx = ssl.create_default_context()
        self.ctx.check_hostname = False
        self.ctx.verify_mode = ssl.CERT_NONE

    def ruf(self, methode, pfad, daten=None, ticket=None):
        kopf = {}
        body = None
        if daten is not None:
            body = urlencode(daten)
            kopf["Content-Type"] = "application/x-www-form-urlencoded"
        if ticket:
            wert = quote(ticket, safe="")
            namen = ["PVEAuthCookie"] if self.pve else ["PBSAuthCookie", "__Host-PBSAuthCookie"]
            kopf["Cookie"] = "; ".join(f"{n}={wert}" for n in namen)
        verb = http.client.HTTPSConnection("127.0.0.1", self.port, timeout=20, context=self.ctx)
        try:
            verb.request(methode, "/api2/json" + pfad, body, kopf)
            antwort = verb.getresponse()
            inhalt = antwort.read(1 << 20)
            if antwort.status in (401, 403):
                raise Fehler("Anmeldung fehlgeschlagen.")
            if antwort.status != 200:
                raise Fehler(f"Proxmox antwortet mit Fehler {antwort.status}.")
            data = json.loads(inhalt).get("data")
            return data, antwort.headers.get_all("Set-Cookie") or []
        except (OSError, http.client.HTTPException, ValueError, AttributeError) as ex:
            log(f"API {pfad}: {ex}")
            raise Fehler("Die Proxmox-Anmeldung ist gerade nicht erreichbar.") from None
        finally:
            verb.close()

    def realms(self):
        try:
            data, _ = self.ruf("GET", "/access/domains")
            liste = [(d["realm"], d.get("comment") or d["realm"]) for d in data]
            if liste:
                return sorted(liste, key=lambda x: x[0] != "pam")
        except (Fehler, KeyError, TypeError):
            pass
        return [("pam", "Linux PAM"), ("pve", "Proxmox VE") if self.pve else ("pbs", "Backup Server")]

    def ticket(self, benutzer, passwort, challenge=None):
        daten = {"username": benutzer, "password": passwort}
        if challenge:
            daten["tfa-challenge"] = challenge
        data, cookies = self.ruf("POST", "/access/ticket", daten)
        data = data or {}
        ticket = data.get("ticket")
        if not ticket:
            for c in cookies:
                name, _, wert = c.split(";")[0].partition("=")
                if name.endswith("AuthCookie") and wert:
                    ticket = unquote(wert)
        if not ticket:
            raise Fehler("Anmeldung fehlgeschlagen.")
        if data.get("NeedTFA") or ":!tfa!" in ticket:
            if challenge:
                raise Fehler("Anmeldung fehlgeschlagen.")
            raise ZweiterFaktor(ticket)
        # Der Benutzername aus der Antwort zählt, nicht der eingegebene
        return ticket, data.get("username") or benutzer

    def darf(self, ticket):
        if self.pve:
            pfad = "/nodes/" + socket.gethostname().split(".")[0]
            noetig = {"Sys.Modify", "Sys.PowerMgmt"}
        else:
            pfad = "/system"
            noetig = {"Sys.Modify", "Sys.PowerManagement"}
        data, _ = self.ruf("GET", "/access/permissions?path=" + quote(pfad, safe=""), ticket=ticket)
        # Der Wert sagt nur, ob das Recht vererbt wird. Es zählt, ob es da ist.
        rechte = (data or {}).get(pfad) or {}
        return noetig <= set(rechte)


# --- Befehle an den root-Teil -------------------------------------------------

def befehl(zeile):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(310)
        try:
            s.connect(SOCKET)
            s.sendall(zeile.encode() + b"\n")
            s.shutdown(socket.SHUT_WR)
            teile = []
            while True:
                stueck = s.recv(65536)
                if not stueck:
                    break
                teile.append(stueck)
        except OSError as ex:
            log(f"Socket: {ex}")
            raise Fehler("Der Update-Dienst antwortet nicht.") from None
    kopf, _, rest = b"".join(teile).decode("utf-8", "replace").partition("\n")
    if kopf == "OK":
        return rest
    raise Fehler(kopf.removeprefix("FEHLER ") or "Der Update-Dienst antwortet nicht.")


def status():
    st = {"ALTCRON": [], "CTDA": []}
    for zeile in befehl("status").splitlines():
        name, _, wert = zeile.partition("=")
        if name == "ALTCRON":
            st["ALTCRON"].append(wert)
        elif name == "CTDA":
            st["CTDA"].append((wert.split("|", 3) + [""] * 3)[:4])
        else:
            st[name] = wert
    return st


# --- Sitzungen ----------------------------------------------------------------

class Sitzungen:
    def __init__(self):
        self.schloss = threading.Lock()
        self.offen = {}      # Schlüssel -> dict
        self.versuche = {}   # Adresse -> [Zeitpunkte]

    def _putzen(self):
        jetzt = time.monotonic()
        self.offen = {k: v for k, v in self.offen.items()
                      if jetzt - v["zuletzt"] < LEERLAUF and jetzt - v["seit"] < MAX_DAUER}
        self.versuche = {a: t for a, t in
                         ((a, [x for x in t if jetzt - x < SPERRZEIT]) for a, t in self.versuche.items())
                         if t}

    def neu(self, **werte):
        with self.schloss:
            self._putzen()
            if len(self.offen) >= 200:
                raise Fehler("Zu viele offene Sitzungen, bitte später erneut versuchen.")
            schluessel = secrets.token_urlsafe(32)
            jetzt = time.monotonic()
            self.offen[schluessel] = dict(werte, seit=jetzt, zuletzt=jetzt,
                                          csrf=secrets.token_urlsafe(32), meldung=None)
            return schluessel

    def holen(self, schluessel):
        with self.schloss:
            self._putzen()
            s = self.offen.get(schluessel or "")
            if s:
                s["zuletzt"] = time.monotonic()
            return s

    def weg(self, schluessel):
        with self.schloss:
            self.offen.pop(schluessel or "", None)

    def versuch(self, adresse):
        """Zählt vorab, damit parallele Anfragen die Grenze nicht umgehen."""
        with self.schloss:
            self._putzen()
            liste = self.versuche.setdefault(adresse, [])
            if len(liste) >= MAX_FEHLVERSUCHE:
                raise Fehler("Zu viele Fehlversuche. Bitte fünf Minuten warten.")
            liste.append(time.monotonic())

    def erfolg(self, adresse):
        with self.schloss:
            self.versuche.pop(adresse, None)


# --- Seiten -------------------------------------------------------------------

CSS = """
:root{color-scheme:light dark;--bg:#f3f4f6;--card:#fff;--fg:#1c2430;--mut:#5b6675;--line:#d5dae1;
--acc:#b34700;--accfg:#fff;--ok:#1b7a43;--bad:#b3261e;--warn:#fff4dc;--warnfg:#5c4200}
@media(prefers-color-scheme:dark){:root{--bg:#14181e;--card:#1e242c;--fg:#e8ebef;--mut:#a0abb9;
--line:#38414d;--acc:#ff8a3d;--accfg:#1c1208;--ok:#62c98d;--bad:#ff8f87;--warn:#3a2f14;--warnfg:#f3dca3}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);
font:16px/1.5 system-ui,sans-serif}
main{max-width:44rem;margin:0 auto;padding:1rem}
header{display:flex;flex-wrap:wrap;gap:.5rem 1rem;align-items:center;justify-content:space-between;margin:.5rem 0 1rem}
h1{font-size:1.35rem;margin:0}h2{font-size:1.05rem;margin:0 0 .75rem}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:1.1rem;margin-bottom:1rem}
.mut{color:var(--mut)}.big{font-size:1.25rem;font-weight:600}
fieldset{border:0;padding:0;margin:0 0 1.1rem}legend,.lab{font-weight:600;padding:0;margin-bottom:.4rem;display:block}
.tage{display:grid;grid-template-columns:repeat(7,1fr);gap:.4rem}
.tage input{position:absolute;opacity:0}
.tage span{display:block;text-align:center;padding:.55rem 0;border:1px solid var(--line);border-radius:8px;cursor:pointer}
.tage input:checked+span{background:var(--acc);border-color:var(--acc);color:var(--accfg);font-weight:600}
.tage input:focus-visible+span{outline:3px solid var(--fg);outline-offset:2px}
.wahl{display:flex;gap:.6rem;align-items:flex-start;padding:.3rem 0}
.wahl input{width:1.15rem;height:1.15rem;margin:.2rem 0 0;accent-color:var(--acc);flex:none}
input[type=text],input[type=password],input[type=time],select{font:inherit;color:inherit;background:var(--bg);
border:1px solid var(--line);border-radius:8px;padding:.5rem .7rem;width:100%}input[type=time]{width:9rem}
button{font:inherit;padding:.55rem 1.1rem;border-radius:8px;border:1px solid var(--line);background:var(--card);
color:var(--fg);cursor:pointer}button.haupt{background:var(--acc);border-color:var(--acc);color:var(--accfg);font-weight:600}
:is(button,input,select,a,summary):focus-visible{outline:3px solid var(--fg);outline-offset:2px}
details{margin-top:.9rem}summary{cursor:pointer}.reihe{display:flex;flex-wrap:wrap;gap:.6rem}.meldung{border-left:4px solid var(--ok)}.meldung.bad{border-color:var(--bad)}
.warn{background:var(--warn);color:var(--warnfg)}.ok{color:var(--ok)}.bad{color:var(--bad)}
pre{overflow:auto;max-height:26rem;margin:0;font-size:.85rem;white-space:pre-wrap;overflow-wrap:anywhere}
ul{list-style:none;padding:0;margin:0}li{padding:.25rem 0}a{color:var(--acc)}
.login{max-width:24rem;margin:8vh auto 0}
"""


def seite(titel, inhalt, neuladen=False):
    refresh = '<meta http-equiv="refresh" content="10">' if neuladen else ""
    return (f'<!DOCTYPE html><html lang="de"><head><meta charset="utf-8">'
            f'<meta name="viewport" content="width=device-width,initial-scale=1">{refresh}'
            f"<title>{e(titel)}</title><style>{CSS}</style></head><body><main>{inhalt}</main></body></html>")


def meldung_html(m):
    if not m:
        return ""
    art, text = m
    return f'<p class="card meldung {"" if art == "ok" else "bad"}" role="status">{e(text)}</p>'


def zeitpunkt(sek):
    try:
        t = datetime.fromtimestamp(int(sek))
    except (ValueError, OverflowError, OSError):
        return ""
    return f"{WOCHENTAG[t.weekday()]}, {t:%d.%m.%Y, %H:%M} Uhr"


def login_seite(realms, fehler=None, name=""):
    optionen = "".join(f'<option value="{e(r)}">{e(t)}</option>' for r, t in realms)
    return seite("Anmelden", f"""<div class="login"><h1>Proxmox Auto-Update</h1>
<p class="mut">Mit deinem Proxmox-Konto anmelden.</p>{meldung_html(("bad", fehler) if fehler else None)}
<form class="card" method="post" action="/login">
<fieldset><label class="lab" for="n">Benutzer</label>
<input id="n" type="text" name="name" value="{e(name)}" autocomplete="username" required autofocus></fieldset>
<fieldset><label class="lab" for="p">Passwort</label>
<input id="p" type="password" name="passwort" autocomplete="current-password" required></fieldset>
<fieldset><label class="lab" for="r">Bereich</label><select id="r" name="realm">{optionen}</select></fieldset>
<button class="haupt">Anmelden</button></form></div>""")


def tfa_seite(csrf, fehler=None):
    return seite("Zweiter Faktor", f"""<div class="login"><h1>Zweiter Faktor</h1>
{meldung_html(("bad", fehler) if fehler else None)}
<form class="card" method="post" action="/tfa"><input type="hidden" name="csrf" value="{e(csrf)}">
<fieldset><label class="lab" for="c">Code aus der App oder Wiederherstellungsschlüssel</label>
<input id="c" type="text" name="code" autocomplete="one-time-code" required autofocus></fieldset>
<button class="haupt">Weiter</button></form>
<p class="mut">Sicherheitsschlüssel (WebAuthn) gehen hier nicht.</p></div>""")


def knopf(csrf, ziel, text, klasse=""):
    return (f'<form method="post" action="{ziel}"><input type="hidden" name="csrf" value="{e(csrf)}">'
            f'<button class="{klasse}">{e(text)}</button></form>')


def kopf_html(s, knoten):
    return (f'<header><div><h1>Proxmox Auto-Update</h1><span class="mut">{e(knoten)} · {e(s["name"])}</span></div>'
            f'{knopf(s["csrf"], "/logout", "Abmelden")}</header>')


SYSTEME = {"debian": "Debian", "devuan": "Devuan", "ubuntu": "Ubuntu", "alpine": "Alpine",
           "centos": "CentOS, Alma, Rocky", "fedora": "Fedora", "opensuse": "openSUSE",
           "archlinux": "Arch Linux", "gentoo": "Gentoo", "nixos": "NixOS", "unmanaged": "Unbekanntes System"}
OHNE_UPDATE = {"gentoo", "nixos"}


def container_html(c, st):
    if "CT" not in st:
        return ""
    gewaehlt = st.get("CT_LISTE", "").split(",")
    zeilen = []
    for nr, zustand, system, name in st["CTDA"]:
        geht = system not in OHNE_UPDATE
        info = SYSTEME.get(system, system)
        if not geht:
            info += ", wird nicht unterstützt"
        elif zustand != "running":
            info += ", gestoppt, wird übersprungen"
        zeilen.append(f'<label class="wahl"><input type="checkbox" name="ct" value="{e(nr)}"'
                      f'{" checked" if geht and nr in gewaehlt else ""}{"" if geht else " disabled"}>'
                      f'<span>{e(nr)} {e(name)}<br><span class="mut">{e(info)}</span></span></label>')
    liste = "".join(zeilen) or '<p class="mut">Auf diesem Host gibt es keine Container.</p>'
    return f"""<form class="card" method="post" action="/container"><h2>LXC-Container</h2>
<input type="hidden" name="csrf" value="{e(c)}">
<fieldset><label class="wahl"><input type="checkbox" name="an" value="ja"{" checked" if st["CT"] == "ja" else ""}>
<span>Ausgewählte Container mit aktualisieren<br><span class="mut">Läuft vor dem Host-Update. Aktualisiert die Pakete
des Systems, nicht Docker-Images oder von Hand installierte Programme.</span></span></label></fieldset>
<fieldset><legend>Welche Container</legend>{liste}</fieldset>
<fieldset><legend>Sicherheit</legend><label class="wahl"><input type="checkbox" name="ohnesnap" value="ja"
{"checked" if st.get("CT_OHNE_SNAP") == "ja" else ""}><span>Auch ohne Snapshot aktualisieren<br>
<span class="mut">Vor jedem Update entsteht ein Snapshot, der letzte bleibt liegen. Kann der Speicher das nicht,
wird der Container übersprungen, außer du setzt diesen Haken.</span></span></label></fieldset>
<button class="haupt">Container speichern</button></form>"""


def haupt_seite(s, st, meldung):
    c = s["csrf"]
    aktiv = st.get("AKTIV") == "ja"
    laeuft = st.get("LAEUFT") == "ja"
    if laeuft:
        zustand = '<div class="big">Update läuft gerade</div><div class="mut">Die Seite lädt sich selbst neu.</div>'
    elif aktiv:
        zustand = ('<div class="mut">Nächstes Update</div>'
                   f'<div class="big">{e(zeitpunkt(st.get("NAECHSTER")) or "geplant")}</div>')
    else:
        zustand = '<div class="big">Kein Zeitplan aktiv</div><div class="mut">Wähle unten Tag und Uhrzeit.</div>'
    wann, _, was = st.get("LETZTER", "").partition(" ")
    if was:
        zustand += f'<p class="mut">Letzter Lauf: {e(zeitpunkt(wann))}<br>{e(was)}</p>'

    alt = ""
    if st["ALTCRON"]:
        zeilen = "\n".join(st["ALTCRON"])
        alt = (f'<section class="card warn"><h2>Es läuft noch ein alter Cron-Eintrag</h2><pre>{e(zeilen)}</pre>'
               "<p>Er startet zusätzlich ein Update. Beim Stilllegen wird die crontab vorher in /root gesichert.</p>"
               f'{knopf(c, "/altcron", "Alten Eintrag stilllegen")}</section>')

    gewaehlt = st.get("TAGE", "").split(",")
    tage = "".join(f'<label><input type="checkbox" name="tag" value="{w}"{" checked" if w in gewaehlt else ""}>'
                   f"<span>{t}</span></label>" for w, t in TAGE)
    rhythmus = "".join(f'<label class="wahl"><input type="radio" name="rhythmus" value="{w}"'
                       f'{" checked" if w == st.get("RHYTHMUS") else ""}><span>{t}</span></label>' for w, t in RHYTHMEN)
    cluster = ('<p class="mut">Gilt nur für diesen Knoten. Im Cluster startet immer nur ein Knoten neu.</p>'
               if st.get("CLUSTER") == "ja" else "")
    aus = knopf(c, "/aus", "Zeitplan abschalten") if aktiv else ""
    start = "" if laeuft else (
        '<details><summary>Jetzt aktualisieren …</summary><p>Das Update startet sofort'
        + (", danach startet der Host bei Bedarf neu." if st.get("NEUSTART") == "ja" else ", ohne Neustart.")
        + f'</p>{knopf(c, "/starten", "Ja, jetzt aktualisieren", "haupt")}</details>')
    return seite("Proxmox Auto-Update", f"""{kopf_html(s, " · ".join(filter(None, (TYPEN.get(st.get("TYP")), st.get("KNOTEN")))))}{meldung_html(meldung)}
<section class="card">{zustand}</section>{alt}
<form class="card" method="post" action="/setzen"><h2>Zeitplan</h2><input type="hidden" name="csrf" value="{e(c)}">
<fieldset><legend>Wochentage</legend><div class="tage">{tage}</div></fieldset>
<fieldset><label class="lab" for="z">Uhrzeit</label>
<input id="z" type="time" name="zeit" value="{e(st.get("ZEIT", ""))}" required></fieldset>
<fieldset><legend>Wie oft</legend>{rhythmus}</fieldset>
<fieldset><legend>Neustart</legend><label class="wahl"><input type="checkbox" name="neustart" value="ja"
{"checked" if st.get("NEUSTART") == "ja" else ""}><span>Automatisch neu starten, wenn es nötig ist<br>
<span class="mut">{HINWEIS_PBS if st.get("TYP") == "pbs" else HINWEIS_PVE}</span></span></label></fieldset>
<button class="haupt">{"Speichern" if aktiv else "Zeitplan einschalten"}</button>{cluster}</form>
{container_html(c, st)}
<section class="card"><h2>Aktionen</h2><div class="reihe">
{knopf(c, "/pruefen", "Neustart-Bedingungen prüfen")}
<form method="get" action="/protokoll"><button>Protokoll</button></form>{aus}</div>{start}
<details><summary>Komplett entfernen …</summary><p>Löscht Zeitplan, Einstellungen und diese Weboberfläche vom Host.
Installierte Updates und Container-Snapshots bleiben. Einen stillgelegten alten Cron-Eintrag musst du selbst wieder einschalten.</p>{knopf(c, "/entfernen", "Ja, alles entfernen")}</details></section>
<footer class="mut">Version {e(st.get("VERSION", ""))} · <a href="https://github.com/soleil0815/pve-pbs-autoupdate" rel="noreferrer">Quelltext (AGPL-3.0)</a> · Kein offizielles Proxmox-Projekt</footer>""", laeuft)


PRUEFUNG = {"cluster_ok": "Cluster", "tasks_ok": "Laufende Aufgaben", "ceph_ok": "Ceph",
            "zfs_ok": "ZFS", "san_ok": "iSCSI und SAN"}


def pruef_seite(s, text):
    zeilen = []
    for z in text.splitlines():
        z = re.sub(r"^\S+ \S+ ", "", z)
        m = re.match(r"\[(OK|FEHLER)\]\s+(\w+)(?:: (.*))?$", z)
        if m and m[2] in PRUEFUNG:
            gut = m[1] == "OK"
            zeilen.append(f'<li><b class="{"ok" if gut else "bad"}">{"In Ordnung" if gut else "Hindernis"}</b> '
                          f'{e(PRUEFUNG[m[2]])}{": " + e(m[3]) if m[3] else ""}</li>')
        else:
            zeilen.append(f'<li class="mut">{e(z.removeprefix("[INFO] "))}</li>')
    return seite("Prüfung", f"""{kopf_html(s, "Prüfung")}<section class="card"><h2>Neustart-Bedingungen</h2>
<ul>{"".join(zeilen)}</ul></section><p><a href="/">Zurück</a></p>""")


def protokoll_seite(s, text):
    return seite("Protokoll", f"""{kopf_html(s, "Protokoll")}<section class="card">
<pre tabindex="0">{e(text) or "Noch keine Einträge."}</pre></section><p><a href="/">Zurück</a></p>""")


# --- HTTP ---------------------------------------------------------------------

class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 32

    def __init__(self, port, ctx, api):
        self.ctx, self.api, self.sitzungen = ctx, api, Sitzungen()
        self.plaetze = threading.BoundedSemaphore(32)
        try:
            self.address_family = socket.AF_INET6
            super().__init__(("::", port), Handler)
        except OSError:
            self.address_family = socket.AF_INET
            super().__init__(("0.0.0.0", port), Handler)

    def server_bind(self):
        if self.address_family == socket.AF_INET6:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

    def process_request(self, request, client_address):
        if not self.plaetze.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.plaetze.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.plaetze.release()

    def handle_error(self, request, client_address):
        ex = sys.exc_info()[1]
        if not isinstance(ex, OSError):     # abgebrochene Verbindungen sind normal
            log(f"Fehler: {type(ex).__name__}: {ex}")


class Handler(BaseHTTPRequestHandler):
    server_version = "pve-auto-update"
    sys_version = ""

    def setup(self):
        # TLS erst hier im eigenen Thread, sonst blockiert ein Client alle anderen
        self.request.settimeout(15)
        self.request = self.server.ctx.wrap_socket(self.request, server_side=True)
        super().setup()

    def finish(self):
        try:
            super().finish()
        finally:
            self.request.close()

    def log_message(self, *args):
        pass

    @property
    def adresse(self):
        return self.client_address[0].removeprefix("::ffff:")

    def senden(self, inhalt, code=200, kopf=()):
        daten = inhalt.encode()
        self.send_response(code)
        for k, v in (("Content-Type", "text/html; charset=utf-8"), ("Content-Length", str(len(daten))),
                     ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff"),
                     ("X-Frame-Options", "DENY"), ("Referrer-Policy", "same-origin"),
                     ("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; "
                      "form-action 'self'; frame-ancestors 'none'; base-uri 'none'"), *kopf):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(daten)

    def weiter(self, cookie=None):
        self.senden("", 303, [("Location", "/")] + ([("Set-Cookie", cookie)] if cookie else []))

    def cookie(self, wert, alter=MAX_DAUER):
        return f"{COOKIE}={wert}; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age={alter}"

    def schluessel(self):
        try:
            c = http.cookies.SimpleCookie(self.headers.get("Cookie", ""))
            return c[COOKIE].value
        except (KeyError, http.cookies.CookieError):
            return None

    def login_zeigen(self, fehler=None, name="", code=200):
        self.senden(login_seite(self.server.api.realms(), fehler, name), code)

    def do_GET(self):
        pfad = urlsplit(self.path).path
        if pfad not in ("/", "/protokoll"):
            return self.senden(seite("Nicht gefunden", '<p>Nicht gefunden. <a href="/">Zurück</a></p>'), 404)
        s = self.server.sitzungen.holen(self.schluessel())
        if not s:
            return self.login_zeigen()
        if s["stufe"] == "tfa":
            return self.senden(tfa_seite(s["csrf"]))
        try:
            if pfad == "/protokoll":
                return self.senden(protokoll_seite(s, befehl("protokoll")))
            st = status()
        except Fehler as ex:
            return self.senden(seite("Fehler", kopf_html(s, "") + meldung_html(("bad", str(ex)))), 503)
        meldung, s["meldung"] = s["meldung"], None
        self.senden(haupt_seite(s, st, meldung))

    do_HEAD = do_GET

    def do_POST(self):
        try:
            laenge = int(self.headers.get("Content-Length", ""))
        except ValueError:
            laenge = -1
        herkunft = self.headers.get("Origin")
        if not 0 <= laenge <= MAX_BODY or (herkunft and herkunft != "https://" + self.headers.get("Host", "")):
            return self.senden(seite("Abgelehnt", "<p>Anfrage abgelehnt.</p>"), 400)
        felder = parse_qs(self.rfile.read(laenge).decode("utf-8", "replace"), keep_blank_values=True)
        pfad = urlsplit(self.path).path
        if pfad == "/login":
            return self.anmelden(felder)

        sch = self.schluessel()
        s = self.server.sitzungen.holen(sch)
        if not s:
            return self.weiter()
        if not hmac.compare_digest(felder.get("csrf", [""])[0].encode(), s["csrf"].encode()):
            return self.senden(seite("Abgelehnt", "<p>Anfrage abgelehnt.</p>"), 403)
        if pfad == "/logout":
            self.server.sitzungen.weg(sch)
            return self.weiter(self.cookie("", 0))
        if s["stufe"] == "tfa":
            return self.zweiter_faktor(sch, s, felder) if pfad == "/tfa" else self.weiter()

        try:
            if pfad == "/pruefen":
                return self.senden(pruef_seite(s, befehl("pruefen")))
            if pfad == "/entfernen":
                befehl("entfernen")
                log(f"{s['name']} von {self.adresse}: entfernen")
                return self.senden(seite("Entfernt", '<h1>Proxmox Auto-Update wird entfernt</h1>'
                                         "<p>Das dauert ein paar Sekunden. Du kannst die Seite schließen.</p>"))
            if pfad == "/setzen":
                zeile, text = self.zeitplan(felder), "Zeitplan gespeichert."
            elif pfad == "/container":
                zeile, text = self.container(felder), "Container-Auswahl gespeichert."
            else:
                zeile, text = {"/aus": ("aus", "Zeitplan abgeschaltet."),
                               "/starten": ("starten", "Update gestartet."),
                               "/altcron": ("altcron", "Alter Eintrag stillgelegt.")}.get(pfad, (None, None))
            if zeile:
                befehl(zeile)
                log(f"{s['name']} von {self.adresse}: {zeile}")
                s["meldung"] = ("ok", text)
        except Fehler as ex:
            s["meldung"] = ("bad", str(ex))
        self.weiter()

    @staticmethod
    def zeitplan(felder):
        tage = [w for w, _ in TAGE if w in felder.get("tag", [])]
        zeit = felder.get("zeit", [""])[0]
        rhythmus = felder.get("rhythmus", [""])[0]
        if not tage:
            raise Fehler("Bitte mindestens einen Wochentag auswählen.")
        if not re.fullmatch(r"([01][0-9]|2[0-3]):[0-5][0-9]", zeit):
            raise Fehler("Bitte eine gültige Uhrzeit angeben.")
        if rhythmus not in dict(RHYTHMEN):
            raise Fehler("Bitte auswählen, wie oft.")
        return f"setzen {','.join(tage)} {zeit} {rhythmus} {'ja' if 'neustart' in felder else 'nein'}"

    @staticmethod
    def container(felder):
        nummern = [n for n in felder.get("ct", []) if re.fullmatch(r"[1-9][0-9]{2,8}", n)]
        an = "an" in felder
        if an and not nummern:
            raise Fehler("Bitte mindestens einen Container auswählen.")
        return (f"container {'ja' if an else 'nein'} {','.join(nummern) or '-'} "
                f"{'ja' if 'ohnesnap' in felder else 'nein'}")

    # Anmeldung ------------------------------------------------------------------

    def anmelden(self, felder):
        name = felder.get("name", [""])[0].strip()
        realm = felder.get("realm", [""])[0]
        benutzer = name if "@" in name else f"{name}@{realm}"
        try:
            self.server.sitzungen.versuch(self.adresse)
            try:
                ticket, konto = self.server.api.ticket(benutzer, felder.get("passwort", [""])[0])
            except ZweiterFaktor as z:
                sch = self.server.sitzungen.neu(stufe="tfa", name=benutzer, challenge=z.ticket)
                return self.weiter(self.cookie(sch))
            self.fertig(ticket, konto)
        except Fehler as ex:
            log(f"Anmeldung abgelehnt: {benutzer[:100]} von {self.adresse}")
            self.login_zeigen(str(ex), name, 401)

    def zweiter_faktor(self, sch, s, felder):
        code = felder.get("code", [""])[0].replace(" ", "")
        art = "totp" if re.fullmatch(r"[0-9]{6,8}", code) else "recovery"
        try:
            self.server.sitzungen.versuch(self.adresse)
            ticket, konto = self.server.api.ticket(s["name"], f"{art}:{code}", s["challenge"])
            self.server.sitzungen.weg(sch)
            self.fertig(ticket, konto)
        except Fehler as ex:
            log(f"Zweiter Faktor abgelehnt: {s['name'][:100]} von {self.adresse}")
            self.senden(tfa_seite(s["csrf"], str(ex)), 401)

    def fertig(self, ticket, konto):
        if not self.server.api.darf(ticket):
            raise Fehler("Dieses Konto darf das System nicht ändern und neu starten.")
        self.server.sitzungen.erfolg(self.adresse)
        log(f"Angemeldet: {konto} von {self.adresse}")
        self.weiter(self.cookie(self.server.sitzungen.neu(stufe="ok", name=konto)))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8016)
    p.add_argument("--api", type=int, choices=(8006, 8007), required=True)
    a = p.parse_args()
    ordner = os.environ["CREDENTIALS_DIRECTORY"]
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(os.path.join(ordner, "zert"), os.path.join(ordner, "key"))
    server = Server(a.port, ctx, Api(a.api))
    log(f"Weboberfläche läuft auf Port {a.port}")
    server.serve_forever()


if __name__ == "__main__":
    main()
