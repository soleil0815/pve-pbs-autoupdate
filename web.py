#!/usr/bin/env python3
"""Web interface for pve-auto-update.

Runs without root rights. The Proxmox API on this host (Proxmox VE or Backup Server)
checks the sign-in, there are no accounts of its own. Commands go through a Unix
socket to "pve-auto-update.sh --request".

Python standard library only. The interface is available in English and German.

SPDX-License-Identifier: AGPL-3.0-only
https://github.com/soleil0815/pve-pbs-autoupdate
"""
import argparse
import hmac
import html
import http.client
import http.cookies
import ipaddress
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

THIS_NODE = socket.gethostname().split(".")[0]
SOCKET = "/run/pve-auto-update.sock"
COOKIE = "__Host-pve-auto-update"
LANG_COOKIE = "__Host-pve-auto-update-lang"
IDLE = 15 * 60            # signed out after this time without activity
MAX_AGE = 60 * 60         # sign in again after this time at the latest
MAX_BODY = 32768
READ_TIME = 30            # a request must have arrived completely by then
MAX_CONNECTIONS = 32
MAX_PER_ADDRESS = 10
MAX_FAILURES = 5          # per address within BLOCK_TIME
BLOCK_TIME = 5 * 60
SOURCE_URL = "https://github.com/soleil0815/pve-pbs-autoupdate"
INSTALL = 'sh -c "$(curl -fsSL https://raw.githubusercontent.com/soleil0815/pve-pbs-autoupdate/main/install.sh)"'

DAYS = [("Mon", "Mo"), ("Tue", "Di"), ("Wed", "Mi"), ("Thu", "Do"),
        ("Fri", "Fr"), ("Sat", "Sa"), ("Sun", "So")]
RHYTHMS = [("weekly", "Every week", "Jede Woche"),
           ("twice", "1st and 3rd week of the month", "1. und 3. Woche im Monat"),
           ("monthly", "1st week of the month", "1. Woche im Monat")]
MAILS = [("always", "After every run", "Nach jedem Lauf"),
         ("problems", "Only if something was updated or went wrong", "Nur wenn etwas aktualisiert wurde oder schiefging"),
         ("never", "Never", "Nie")]
def targets_of(st):
    """The mail targets of Proxmox: [(name, recipients)]. The one Proxmox brings along is only
    offered if there is no other one or if it is in use."""
    found = [tuple(x.split("|", 1)) for x in st.get("TARGET", []) if "|" in x]
    own = [x for x in found if x[0] != "mail-to-root" or st.get("VIA") == "target:mail-to-root"]
    return own or found


TYPES = {"pve": ("Proxmox VE", "Proxmox VE"),
         "pbs": ("Proxmox Backup Server", "Proxmox Backup Server"),
         "both": ("Proxmox VE and Backup Server", "Proxmox VE und Backup Server")}
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()

e = html.escape


def pick(lang, en, de):
    return de if lang == "de" else en


def log(text):
    # No line breaks, so that nobody can forge log lines
    print(re.sub(r"[^\x20-\x7e\u00a0-\uffff]", "?", text), file=sys.stderr, flush=True)


class Problem(Exception):
    """A message that may be shown to the user, in both languages."""

    def __init__(self, en, de=None):
        super().__init__(en)
        self.en, self.de = en, de or en

    def text(self, lang):
        return pick(lang, self.en, self.de)


class Denied(Problem):
    """Proxmox refused the account or its ticket."""


class SecondFactor(Exception):
    def __init__(self, ticket):
        super().__init__()
        self.ticket = ticket


# --- Proxmox API ---------------------------------------------------------------

class Api:
    def __init__(self, port):
        self.port = port
        self.pve = port == 8006
        # Loopback only and mostly self-signed, so the certificate is not checked
        self.ctx = ssl.create_default_context()
        self.ctx.check_hostname = False
        self.ctx.verify_mode = ssl.CERT_NONE

    def call(self, method, path, data=None, ticket=None):
        headers = {}
        body = None
        if data is not None:
            body = urlencode(data)
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        if ticket:
            value = quote(ticket, safe="")
            names = ["PVEAuthCookie"] if self.pve else ["PBSAuthCookie", "__Host-PBSAuthCookie"]
            headers["Cookie"] = "; ".join(f"{n}={value}" for n in names)
        conn = http.client.HTTPSConnection("127.0.0.1", self.port, timeout=20, context=self.ctx)
        try:
            conn.request(method, "/api2/json" + path, body, headers)
            answer = conn.getresponse()
            content = answer.read(1 << 20)
            if answer.status in (401, 403):
                raise Denied("Sign-in failed.", "Anmeldung fehlgeschlagen.")
            if answer.status != 200:
                raise Problem(f"Proxmox answers with error {answer.status}.",
                              f"Proxmox antwortet mit Fehler {answer.status}.")
            return json.loads(content).get("data"), answer.headers.get_all("Set-Cookie") or []
        except (OSError, http.client.HTTPException, ValueError, AttributeError) as ex:
            log(f"API {path}: {ex}")
            raise Problem("The Proxmox sign-in cannot be reached right now.",
                          "Die Proxmox-Anmeldung ist gerade nicht erreichbar.") from None
        finally:
            conn.close()

    def realms(self):
        try:
            data, _ = self.call("GET", "/access/domains")
            found = [(d["realm"], d.get("comment") or d["realm"]) for d in data]
            if found:
                return sorted(found, key=lambda x: x[0] != "pam")
        except (Problem, KeyError, TypeError):
            pass
        return [("pam", "Linux PAM"), ("pve", "Proxmox VE") if self.pve else ("pbs", "Backup Server")]

    def ticket(self, user, password, challenge=None):
        data = {"username": user, "password": password}
        if challenge:
            data["tfa-challenge"] = challenge
        answer, cookies = self.call("POST", "/access/ticket", data)
        answer = answer or {}
        ticket = answer.get("ticket")
        if not ticket:
            for c in cookies:
                name, _, value = c.split(";")[0].partition("=")
                if name.endswith("AuthCookie") and value:
                    ticket = unquote(value)
        if not ticket:
            raise Problem("Sign-in failed.", "Anmeldung fehlgeschlagen.")
        if answer.get("NeedTFA") or ":!tfa!" in ticket:
            if challenge:
                raise Problem("Sign-in failed.", "Anmeldung fehlgeschlagen.")
            raise SecondFactor(ticket)
        # The user name in the answer counts, not the one that was typed
        return ticket, answer.get("username") or user

    def allowed(self, ticket, node=""):
        """May this account modify and restart this host, or another node of the cluster?"""
        if self.pve:
            path = "/nodes/" + (node or THIS_NODE)
            needed = {"Sys.Modify", "Sys.PowerMgmt"}
        else:
            path = "/system"
            needed = {"Sys.Modify", "Sys.PowerManagement"}
        return self.has(ticket, path, needed)

    def containers_allowed(self, ticket):
        """Updating containers means running commands in them as root."""
        return self.pve and self.has(ticket, "/vms", {"VM.Audit", "VM.Console", "VM.Snapshot"})

    def has(self, ticket, path, needed):
        data, _ = self.call("GET", "/access/permissions?path=" + quote(path, safe=""), ticket=ticket)
        # The value only says whether the privilege propagates. Being listed is what counts.
        rights = (data or {}).get(path) or {}
        return needed <= set(rights)


# --- Commands to the root part ---------------------------------------------------

def command(lang, line, node=""):
    """Runs a command here or, passed on by the root part, on another node of the cluster."""
    if node:
        line = f"on {node} {line}"
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(310)
        try:
            s.connect(SOCKET)
            s.sendall(f"{lang} {line}\n".encode())
            s.shutdown(socket.SHUT_WR)
            parts = []
            while True:
                part = s.recv(65536)
                if not part:
                    break
                parts.append(part)
        except OSError as ex:
            log(f"Socket: {ex}")
            parts = []
    head, _, rest = b"".join(parts).decode("utf-8", "replace").partition("\n")
    if head == "OK":
        return rest
    if head.startswith("ERROR "):
        raise Problem(head.removeprefix("ERROR ") + ".")
    raise Problem("The update service does not answer.", "Der Update-Dienst antwortet nicht.")


def overview(lang):
    """The other nodes of the cluster."""
    nodes = []
    for line in command(lang, "overview").splitlines():
        name, _, value = line.partition("=")
        if name == "HOST":
            nodes.append({"STATE": ""})
        if nodes:
            nodes[-1][name] = value
    return nodes


def status(lang, node=""):
    st = {"OLDCRON": [], "CTDATA": [], "TARGET": []}
    for line in command(lang, "status", node).splitlines():
        name, _, value = line.partition("=")
        if name == "OLDCRON":
            st["OLDCRON"].append(value)
        elif name == "TARGET":
            st["TARGET"].append(value)
        elif name == "CTDATA":
            st["CTDATA"].append((value.split("|", 3) + [""] * 3)[:4])
        else:
            st[name] = value
    return st


def source_of(address):
    """The unit that is counted: an IPv6 host can change its address within its /64 at will."""
    try:
        ip = ipaddress.ip_address(address.split("%")[0])
    except ValueError:
        return address
    if ip.version == 6 and ip.ipv4_mapped:
        return str(ip.ipv4_mapped)
    return str(ipaddress.ip_network((ip, 64), strict=False)) if ip.version == 6 else str(ip)


# --- Sessions --------------------------------------------------------------------

class Sessions:
    def __init__(self):
        self.lock = threading.Lock()
        self.open = {}       # key -> dict
        self.attempts = {}   # address -> [times]

    def _clean(self):
        now = time.monotonic()
        self.open = {k: v for k, v in self.open.items()
                     if now - v["last"] < IDLE and now - v["since"] < MAX_AGE}
        recent = {a: [x for x in t if now - x < BLOCK_TIME] for a, t in self.attempts.items()}
        self.attempts = {a: t for a, t in recent.items() if t}

    def new(self, **values):
        with self.lock:
            self._clean()
            if len(self.open) >= 200:
                raise Problem("Too many open sessions, please try again later.",
                              "Zu viele offene Sitzungen, bitte später erneut versuchen.")
            key = secrets.token_urlsafe(32)
            now = time.monotonic()
            self.open[key] = dict(values, since=now, last=now, csrf=secrets.token_urlsafe(32), message=None)
            return key

    def get(self, key):
        with self.lock:
            self._clean()
            s = self.open.get(key or "")
            if s:
                s["last"] = time.monotonic()
            return s

    def drop(self, key):
        with self.lock:
            self.open.pop(key or "", None)

    def attempt(self, address):
        """Counts beforehand, so that parallel requests cannot get around the limit."""
        address = source_of(address)
        with self.lock:
            self._clean()
            times = self.attempts.setdefault(address, [])
            if len(times) >= MAX_FAILURES:
                raise Problem("Too many failed attempts. Please wait five minutes.",
                              "Zu viele Fehlversuche. Bitte fünf Minuten warten.")
            times.append(time.monotonic())

    def success(self, address):
        with self.lock:
            self.attempts.pop(source_of(address), None)


# --- Pages -------------------------------------------------------------------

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
.days{display:grid;grid-template-columns:repeat(7,1fr);gap:.4rem}
.days input{position:absolute;opacity:0}
.days span{display:block;text-align:center;padding:.55rem 0;border:1px solid var(--line);border-radius:8px;cursor:pointer}
.days input:checked+span{background:var(--acc);border-color:var(--acc);color:var(--accfg);font-weight:600}
.days input:focus-visible+span{outline:3px solid var(--fg);outline-offset:2px}
.choice{display:flex;gap:.6rem;align-items:flex-start;padding:.3rem 0}
.choice input{width:1.15rem;height:1.15rem;margin:.2rem 0 0;accent-color:var(--acc);flex:none}
input[type=text],input[type=password],input[type=time],select{font:inherit;color:inherit;background:var(--bg);
border:1px solid var(--line);border-radius:8px;padding:.5rem .7rem;width:100%}input[type=time]{width:9rem}
button{font:inherit;padding:.55rem 1.1rem;border-radius:8px;border:1px solid var(--line);background:var(--card);
color:var(--fg);cursor:pointer}footer{margin:1.5rem 0}button.primary{background:var(--acc);border-color:var(--acc);color:var(--accfg);font-weight:600}
:is(button,input,select,a,summary):focus-visible{outline:3px solid var(--fg);outline-offset:2px}
details{margin-top:.9rem}summary{cursor:pointer}.row{display:flex;flex-wrap:wrap;gap:.6rem}.msg{border-left:4px solid var(--ok)}.msg.bad{border-color:var(--bad)}
.warn{background:var(--warn);color:var(--warnfg)}.ok{color:var(--ok)}.bad{color:var(--bad)}
pre{overflow:auto;max-height:26rem;margin:0;font-size:.85rem;white-space:pre-wrap;overflow-wrap:anywhere}
.nodes li{padding:.6rem .8rem;border:1px solid var(--line);border-radius:8px;margin-top:.5rem}.nodes form{margin-top:.5rem}
.nodes li.here{border-color:var(--acc);box-shadow:inset 4px 0 0 var(--acc)}
.nodes li>div:first-child{display:flex;flex-wrap:wrap;gap:0 1rem;justify-content:space-between}.nodes ul+form{margin-top:.9rem}
[aria-current]{color:inherit;text-decoration:none}
.tool{display:flex;flex-wrap:wrap;gap:.6rem 1rem;align-items:center;justify-content:space-between;padding:.8rem 1.1rem}
.tool.new{border-left:4px solid var(--acc)}.tool details{flex-basis:100%;margin:0}
.actions{display:flex;flex-wrap:wrap;gap:.6rem;margin-top:1rem}.actions details{margin:0}.actions details[open]{flex-basis:100%}
.actions summary{display:inline-block;list-style:none;padding:.55rem 1.1rem;border:1px solid var(--line);border-radius:8px}
.actions summary::-webkit-details-marker{display:none}
.set{padding:0}.set>h2{padding:1.1rem 1.1rem 0}.set>details{margin:0;border-top:1px solid var(--line)}.set>details:first-child{border-top:0}
.set>details>summary{padding:.9rem 1.1rem}.set>details>summary b+span{display:block;margin-left:1.05rem}
.set>details>:not(summary){padding:.3rem 1.1rem 1.1rem}.set>details>*>p:first-of-type{margin-top:0}
ul{list-style:none;padding:0;margin:0}li{padding:.25rem 0}a{color:var(--acc)}
.login{max-width:24rem;margin:8vh auto 0}
"""


def page(lang, title, content, refresh=""):
    refresh = f'<meta http-equiv="refresh" content="{refresh}">' if refresh else ""
    if title != "Proxmox Auto-Update":
        title = "Proxmox Auto-Update – " + title
    other, name = ("en", "English") if lang == "de" else ("de", "Deutsch")
    footer = (f'<footer class="mut"><a href="/?lang={other}" hreflang="{other}" lang="{other}">{name}</a> · '
              f'<a href="{SOURCE_URL}" rel="noreferrer">{pick(lang, "Source code", "Quelltext")} (AGPL-3.0)</a> · '
              f'{pick(lang, "Not an official Proxmox project", "Kein offizielles Proxmox-Projekt")}</footer>')
    return (f'<!DOCTYPE html><html lang="{lang}"><head><meta charset="utf-8">'
            f'<meta name="viewport" content="width=device-width,initial-scale=1">{refresh}'
            f"<title>{e(title)}</title><style>{CSS}</style></head><body><main>{content}{footer}</main></body></html>")


def message_html(good, text):
    return f'<p class="card msg {"" if good else "bad"}" role="status">{e(text)}</p>' if text else ""


def point_in_time(lang, seconds):
    try:
        t = datetime.fromtimestamp(int(seconds))
    except (ValueError, OverflowError, OSError):
        return ""
    day = pick(lang, *DAYS[t.weekday()])
    if lang == "de":
        return f"{day}, {t:%d.%m.%Y, %H:%M} Uhr"
    return f"{day}, {t.day} {MONTHS[t.month - 1]} {t:%Y, %H:%M}"


def login_page(lang, realms, error=None, name=""):
    options = "".join(f'<option value="{e(r)}">{e(t)}</option>' for r, t in realms)
    return page(lang, pick(lang, "Sign in", "Anmelden"), f"""<div class="login"><h1>Proxmox Auto-Update</h1>
<p class="mut">{pick(lang, "Sign in with your Proxmox account.", "Mit deinem Proxmox-Konto anmelden.")}</p>
{message_html(False, error)}
<form class="card" method="post" action="/login">
<fieldset><label class="lab" for="n">{pick(lang, "User", "Benutzer")}</label>
<input id="n" type="text" name="name" value="{e(name)}" autocomplete="username" required autofocus></fieldset>
<fieldset><label class="lab" for="p">{pick(lang, "Password", "Passwort")}</label>
<input id="p" type="password" name="password" autocomplete="current-password" required></fieldset>
<fieldset><label class="lab" for="r">{pick(lang, "Realm", "Bereich")}</label>
<select id="r" name="realm">{options}</select></fieldset>
<button class="primary">{pick(lang, "Sign in", "Anmelden")}</button></form></div>""")


def tfa_page(lang, csrf, error=None):
    title = pick(lang, "Second factor", "Zweiter Faktor")
    return page(lang, title, f"""<div class="login"><h1>{title}</h1>
{message_html(False, error)}
<form class="card" method="post" action="/tfa"><input type="hidden" name="csrf" value="{e(csrf)}">
<fieldset><label class="lab" for="c">{pick(lang, "Code from the app or recovery key",
                                           "Code aus der App oder Wiederherstellungsschlüssel")}</label>
<input id="c" type="text" name="code" autocomplete="one-time-code" required autofocus></fieldset>
<button class="primary">{pick(lang, "Continue", "Weiter")}</button></form>
<p class="mut">{pick(lang, "Security keys (WebAuthn) do not work here.",
                     "Sicherheitsschlüssel (WebAuthn) gehen hier nicht.")}</p></div>""")


def hidden(s, node=""):
    """The fields every form needs. The node is in the form and not in the session, so
    that two open tabs cannot change the wrong one."""
    field = f'<input type="hidden" name="node" value="{e(node)}">' if node else ""
    return f'<input type="hidden" name="csrf" value="{e(s["csrf"])}">{field}'


def button(key, target, text, css=""):
    return (f'<form method="post" action="{target}">{key}'
            f'<button class="{css}">{e(text)}</button></form>')


def header_html(lang, s, info=""):
    line = " · ".join(filter(None, (info, s["name"])))
    return (f'<header><div><h1>Proxmox Auto-Update</h1><span class="mut">{e(line)}</span></div>'
            f'{button(hidden(s), "/logout", pick(lang, "Sign out", "Abmelden"))}</header>')


SYSTEMS = {"debian": "Debian", "devuan": "Devuan", "ubuntu": "Ubuntu", "alpine": "Alpine",
           "centos": "CentOS, Alma, Rocky", "fedora": "Fedora", "opensuse": "openSUSE",
           "archlinux": "Arch Linux", "gentoo": "Gentoo", "nixos": "NixOS"}
UNSUPPORTED = {"gentoo", "nixos"}


def section(title, now, content, is_open=False):
    """One group of settings. Closed, it shows what is set at the moment."""
    return (f'<details{" open" if is_open else ""}><summary><b>{title}</b> <span class="mut">{e(now)}</span></summary>'
            f'{content}</details>')


def containers_html(lang, key, st):
    if "CT" not in st:
        return ""
    chosen = st.get("CT_LIST", "").split(",")
    rows = []
    for number, state, system, name in st["CTDATA"]:
        works = system not in UNSUPPORTED
        info = SYSTEMS.get(system) or pick(lang, "Unknown system", "Unbekanntes System")
        if not works:
            info += pick(lang, ", not supported", ", wird nicht unterstützt")
        elif state != "running":
            info += pick(lang, ", stopped, will be skipped", ", gestoppt, wird übersprungen")
        rows.append(f'<label class="choice"><input type="checkbox" name="ct" value="{e(number)}"'
                    f'{" checked" if works and number in chosen else ""}{"" if works else " disabled"}>'
                    f'<span>{e(number)} {e(name)}<br><span class="mut">{e(info)}</span></span></label>')
    listing = "".join(rows) or '<p class="mut">' + pick(
        lang, "There are no containers on this host.", "Auf diesem Host gibt es keine Container.") + "</p>"
    count = len([x for x in chosen if x])
    now = (pick(lang, "Are not updated", "Werden nicht aktualisiert") if st["CT"] != "yes" or not count else
           pick(lang, f"{count} selected", f"{count} ausgewählt"))
    return section(pick(lang, "LXC containers", "LXC-Container"), now, f"""<form method="post" action="/containers">{key}
<fieldset><label class="choice"><input type="checkbox" name="on" value="yes"{" checked" if st["CT"] == "yes" else ""}>
<span>{pick(lang, "Update selected containers too", "Ausgewählte Container mit aktualisieren")}<br>
<span class="mut">{pick(lang, "Runs before the host update. Updates the system packages, not Docker images or "
                        "programs installed by hand.",
                        "Läuft vor dem Host-Update. Aktualisiert die Pakete des Systems, nicht Docker-Images oder "
                        "von Hand installierte Programme.")}</span></span></label></fieldset>
<fieldset><legend>{pick(lang, "Which containers", "Welche Container")}</legend>{listing}</fieldset>
<fieldset><legend>{pick(lang, "Safety", "Sicherheit")}</legend>
<label class="choice"><input type="checkbox" name="nosnap" value="yes"{" checked" if st.get("CT_NO_SNAP") == "yes" else ""}>
<span>{pick(lang, "Update even without a snapshot", "Auch ohne Snapshot aktualisieren")}<br>
<span class="mut">{pick(lang, "A snapshot is taken before each update, and the latest one is kept. If the storage "
                        "cannot do that, the container is skipped unless you tick this box.",
                        "Vor jedem Update entsteht ein Snapshot, der letzte bleibt liegen. Kann der Speicher das "
                        "nicht, wird der Container übersprungen, außer du setzt diesen Haken.")}</span></span></label></fieldset>
<button class="primary">{pick(lang, "Save containers", "Container speichern")}</button></form>""")


def cluster_html(lang, s, nodes, here, busy, new):
    """All nodes with their schedule. "here" is the one the rest of the page is about."""
    def t(en, de):
        return pick(lang, en, de)

    states = {"offline": t("Offline", "Offline"),
              "unreachable": t("Cannot be reached over SSH", "Per SSH nicht erreichbar"),
              "missing": t("The tool is not installed there", "Dort ist das Tool nicht installiert")}
    own = nodes[0].get("VERSION", "")
    rows, outdated = [], False
    missing = [n["HOST"] for n in nodes if n["STATE"] == "missing"]
    for n in nodes:
        host = n["HOST"]
        extra = ""
        if n["STATE"] == "ok":
            name = (f'<a href="/{"" if n is nodes[0] else "?node=" + quote(host)}"'
                    f'{" aria-current=page" if host == here else ""}>{e(host)}</a>')
            if n.get("RUNNING") == "yes":
                line = t("Update is running", "Update läuft gerade")
            elif n.get("ACTIVE") == "yes":
                line = t("Next update", "Nächstes Update") + ": " + point_in_time(lang, n.get("NEXT"))
            else:
                line = t("No schedule active", "Kein Zeitplan aktiv")
            when, _, what = n.get("LAST", "").partition(" ")
            info = [t("Last run", "Letzter Lauf") + f": {point_in_time(lang, when)}, {what}"] if what else []
            # The own version is at the top of the page, so only name the others that differ
            if n.get("VERSION", "") != own:
                version = f'{t("Version", "Version")} {n.get("VERSION", "")}'
                if older(n.get("VERSION", ""), own):
                    outdated = True
                    version += t(", outdated", ", veraltet")
                info.append(version)
            extra = "<br>".join(e(x) for x in info)
            if n.get("SELFUPDATE") and n is not nodes[0]:
                extra += f'<br><span class="bad">{e(n["SELFUPDATE"])}</span>'
        else:
            name, line = e(host), states.get(n["STATE"], "")
            if n["STATE"] == "missing" and not busy:
                extra = button(hidden(s, host), "/push", t(f"Install on {host}", f"Auf {host} installieren"))
        rows.append(f'<li{" class=here" if host == here else ""}><div><b>{name}</b><span>{e(line)}</span></div>'
                    f'<div class="mut">{extra}</div></li>')
    spread = ""
    if len(missing) > 1 and not busy and not new:
        spread = button(hidden(s), "/rollout", t(f"Install {own} on all nodes", f"{own} auf allen Knoten installieren"),
                        "primary")
    elif outdated and not busy and not new:
        spread = button(hidden(s), "/spread", t(f"Update the other nodes to {own}",
                                                f"Andere Knoten auf {own} aktualisieren"), "primary")
    return f"""<section class="card nodes"><h2>{t("Nodes in the cluster", "Knoten im Cluster")}</h2>
<p class="mut">{t("Choose a node to see it and change its settings below.",
                  "Wähle einen Knoten, um ihn unten zu sehen und einzustellen.")}</p>
<ul>{"".join(rows)}</ul>{spread}</section>"""


def older(a, b):
    try:
        return [int(x) for x in a.split(".")] < [int(x) for x in b.split(".")]
    except ValueError:
        return False


def tool_html(lang, s, own, cluster, updating):
    """The version of this tool: is it the newest one, and if not, the button to update it."""
    def t(en, de):
        return pick(lang, en, de)

    if updating:
        return message_html(True, t("The tool is being updated. This page reloads by itself.",
                                    "Das Tool wird gerade aktualisiert. Die Seite lädt sich selbst neu."))
    failed = message_html(False, t("The last update of this tool failed", "Die letzte Aktualisierung des Tools ist gescheitert")
                          + ": " + own["SELFUPDATE"] + ".") if own.get("SELFUPDATE") else ""
    version = f'{t("Version", "Version")} {e(own.get("VERSION", ""))}'
    checked = point_in_time(lang, own.get("CHECKED", ""))
    new = own.get("NEWVERSION")
    if not new:
        line = (t("Up to date, last checked", "Aktuell, zuletzt geprüft") + ": " + checked if checked else
                t("Not checked for a new version yet", "Noch nicht nach einer neuen Version gesucht"))
        return (f'{failed}<section class="card tool"><div><b>{version}</b><br><span class="mut">{e(line)}</span></div>'
                f'{button(hidden(s), "/checkversion", t("Look for a new version", "Nach neuer Version suchen"))}</section>')
    order = "<p>" + t("The button updates this node first, then the others one after the other. If one of them fails, "
                      "the rest stay as they are.",
                      "Der Knopf aktualisiert zuerst diesen Knoten, dann nacheinander die anderen. Klappt es bei einem "
                      "nicht, bleiben die übrigen, wie sie sind.") + "</p>" if cluster else ""
    return (f'{failed}<section class="card tool new"><div><b>{t("New version", "Neue Version")} {e(new)}</b><br>'
            f'<span class="mut">{t("Installed", "Installiert")}: {e(own.get("VERSION", ""))}</span> · '
            f'<a href="{SOURCE_URL}/releases/tag/v{e(new)}" rel="noreferrer">'
            f'{t("What has changed", "Was sich geändert hat")}</a></div>' +
            button(hidden(s), "/selfupdate", t("Update to", "Auf") + " " + new + t("", " aktualisieren"), "primary") +
            f'<details><summary>{t("More about the update", "Mehr zur Aktualisierung")}</summary>{order}<p>' +
            t("By hand: run this as root on the host. Your settings are kept.",
              "Von Hand: als root auf dem Host ausführen. Deine Einstellungen bleiben.") +
            f'</p><pre>{e(INSTALL)}</pre></details></section>')


def main_page(lang, s, st, message, nodes=(), node=""):
    """nodes: all nodes of a cluster, this one first. node: another node that was chosen."""
    def t(en, de):
        return pick(lang, en, de)

    key = hidden(s, node)
    where = f' – {e(st.get("NODE", ""))}' if nodes else ""
    own = nodes[0] if nodes else st      # the tool itself is looked after from this node
    updating = own.get("UPDATING") == "yes"
    active = st.get("ACTIVE") == "yes"
    running = st.get("RUNNING") == "yes"
    restart = st.get("RESTART") == "yes"
    if running:
        state = (f'<div class="big">{t("Update is running", "Update läuft gerade")}</div>'
                 f'<div class="mut">{t("This page reloads by itself.", "Die Seite lädt sich selbst neu.")}</div>')
    elif active:
        state = (f'<div class="mut">{t("Next update", "Nächstes Update")}{where}</div><div class="big">'
                 f'{e(point_in_time(lang, st.get("NEXT")) or t("scheduled", "geplant"))}</div>')
    else:
        state = (f'<div class="big">{t("No schedule active", "Kein Zeitplan aktiv")}</div>'
                 f'<div class="mut">{t("Choose day and time under Schedule.", "Wähle unter Zeitplan Tag und Uhrzeit.")}</div>')
    when, _, what = st.get("LAST", "").partition(" ")
    if what:
        state += f'<p class="mut">{t("Last run", "Letzter Lauf")}: {e(point_in_time(lang, when))}<br>{e(what)}</p>'

    old = ""
    if st["OLDCRON"]:
        lines = "\n".join(st["OLDCRON"])
        old = (f'<section class="card warn"><h2>{t("An old cron entry is still active", "Es läuft noch ein alter Cron-Eintrag")}'
               f"</h2><pre>{e(lines)}</pre><p>" +
               t("It starts an additional update. Before it is disabled, the crontab is saved in /root.",
                 "Er startet zusätzlich ein Update. Beim Stilllegen wird die crontab vorher in /root gesichert.") +
               f'</p>{button(key, "/oldcron", t("Disable old entry", "Alten Eintrag stilllegen"))}</section>')

    news = tool_html(lang, s, own, bool(nodes), updating)
    if nodes:
        news += cluster_html(lang, s, nodes, node or nodes[0]["HOST"], updating, own.get("NEWVERSION"))
    chosen = st.get("DAYS", "").split(",")
    days = "".join(f'<label><input type="checkbox" name="day" value="{en}"{" checked" if en in chosen else ""}>'
                   f"<span>{t(en, de)}</span></label>" for en, de in DAYS)
    rhythm = "".join(f'<label class="choice"><input type="radio" name="rhythm" value="{key}"'
                     f'{" checked" if key == st.get("RHYTHM") else ""}><span>{t(en, de)}</span></label>'
                     for key, en, de in RHYTHMS)
    mails = "".join(f'<label class="choice"><input type="radio" name="mail" value="{key}"'
                    f'{" checked" if key == st.get("MAIL") else ""}><span>{t(en, de)}</span></label>'
                    for key, en, de in MAILS)
    targets = targets_of(st)
    chosen_target = st.get("VIA", "").removeprefix("target:")
    ways = "".join(
        f'<label class="choice"><input type="radio" name="via" value="target:{e(name)}"{" checked" if name == chosen_target else ""}>'
        f'<span>{e(name)}<br><span class="mut">{e(to) or t("No mail address set there.", "Dort ist keine Mailadresse hinterlegt.")}'
        f'</span></span></label>' for name, to in targets)
    if not targets:
        ways = f'<p class="bad">{t("There is no mail target in Proxmox. Set up an SMTP target there under Notifications.", "In Proxmox gibt es kein Mailziel. Richte dort unter Benachrichtigungen ein SMTP-Ziel ein.")}</p>'
    elif chosen_target not in [name for name, _ in targets]:
        ways += (f'<p class="bad">{t("The target that was set is missing or switched off. Please choose another one.", "Das eingestellte Ziel fehlt oder ist abgeschaltet. Bitte wähle ein anderes.")}'
                 f' ({e(chosen_target)})</p>')
    unsent = ""
    if st.get("UNSENT"):
        unsent = (f'<p class="bad">{t("A mail could not be sent", "Eine Mail konnte nicht verschickt werden")}: '
                  f'{e(point_in_time(lang, st["UNSENT"]))}. {t("Send a test mail to see the reason.", "Schick eine Testmail, dann siehst du den Grund.")}</p>')
    if st.get("TYPE") == "pbs":
        note = t("Before that, the storage is checked, and that no backup, verification or garbage collection is running.",
                 "Vorher wird geprüft, ob der Speicher in Ordnung ist und kein Backup, keine Prüfung und keine "
                 "Garbage Collection läuft.")
    else:
        note = t("Before that, cluster and storage are checked, and that nothing is still running. Guests that are not "
                 "moved by HA are off for a short time.",
                 "Vorher wird geprüft, ob Cluster und Speicher in Ordnung sind und nichts mehr läuft. Gäste, die nicht "
                 "per HA umziehen, gehen dabei kurz aus.")
    cluster = ""
    if st.get("CLUSTER") == "yes":
        cluster = '<p class="mut">' + t("Applies to this node only. In a cluster, only one node restarts at a time.",
                                        "Gilt nur für diesen Knoten. Im Cluster startet immer nur ein Knoten neu.") + " " + t(
                                            "Give each node a different time, so that not all of them update at once.",
                                            "Stell für jeden Knoten eine andere Zeit ein, damit nicht alle zugleich "
                                            "aktualisieren.") + "</p>"
    off = f'<button formaction="/off" formnovalidate>{t("Switch schedule off", "Zeitplan abschalten")}</button>' if active else ""
    start = ""
    if not running:
        after = (t("The update starts right away. After that, the host restarts if needed.",
                   "Das Update startet sofort, danach startet der Host bei Bedarf neu.") if restart else
                 t("The update starts right away, without a restart.", "Das Update startet sofort, ohne Neustart."))
        start = (f'<details><summary>{t("Update host now …", "Host jetzt aktualisieren …")}</summary><p>{after}</p>'
                 f'{button(key, "/start", t("Yes, update now", "Ja, jetzt aktualisieren"), "primary")}</details>')
    log_button = (f'<form method="get" action="/log">{f'<input type="hidden" name="node" value="{e(node)}">' if node else ""}'
                  f'<button>{t("Log", "Protokoll")}</button></form>')
    state += (f'<div class="actions">{start}{log_button}'
              f'{button(key, "/check", t("Check restart conditions", "Neustart-Bedingungen prüfen"))}</div>')

    schedule_now = t("Switched off", "Abgeschaltet")
    if active:
        schedule_now = ", ".join([
            " ".join(t(en, de) for en, de in DAYS if en in chosen) + " " + st.get("TIME", ""),
            *(t(en, de)[0].lower() + t(en, de)[1:] for name, en, de in RHYTHMS if name == st.get("RHYTHM")),
            t("with restart", "mit Neustart") if restart else t("without restart", "ohne Neustart")])
    schedule = section(t("Schedule", "Zeitplan"), schedule_now, f"""<div><form method="post" action="/set">
{key}
<fieldset><legend>{t("Weekdays", "Wochentage")}</legend><div class="days">{days}</div></fieldset>
<fieldset><label class="lab" for="z">{t("Time", "Uhrzeit")}</label>
<input id="z" type="time" name="time" value="{e(st.get("TIME", ""))}" required></fieldset>
<fieldset><legend>{t("How often", "Wie oft")}</legend>{rhythm}</fieldset>
<fieldset><legend>{t("Restart", "Neustart")}</legend><label class="choice">
<input type="checkbox" name="restart" value="yes"{" checked" if restart else ""}>
<span>{t("Restart automatically if needed", "Automatisch neu starten, wenn es nötig ist")}<br>
<span class="mut">{note}</span></span></label></fieldset>
{cluster}<div class="row"><button class="primary">{t("Save", "Speichern") if active else t("Switch schedule on", "Zeitplan einschalten")}</button>
{off}</div></form>
<details><summary>{t("Where to find the schedule on the host", "Wo der Zeitplan auf dem Host steht")}</summary><p>{
    t("It is a systemd timer, not a cron job. So it does not appear in crontab -l. On the host you can see it with:",
      "Es ist ein systemd-Timer, kein Cronjob. Deshalb taucht er in crontab -l nicht auf. Auf dem Host siehst du ihn mit:")}</p>
<pre>systemctl list-timers 'pve-auto-update*'</pre><p>{t("Log of the runs:", "Protokoll der Läufe:")}</p>
<pre>journalctl -u pve-auto-update</pre></details></div>""", not active and not running)

    notify_now = "".join(t(en, de) for name, en, de in MAILS if name == st.get("MAIL"))
    if st.get("MAIL") != "never":
        to = st.get("TO", "").replace(",", ", ") or dict(targets).get(chosen_target, "")
        notify_now += t(", to ", ", an ") + to if to else ""
    notifications = section(t("Notifications", "Benachrichtigungen"), notify_now, f"""<form method="post" action="/notify">
{key}
<p class="mut">{t("Sent straight through a mail target that is set up in Proxmox. The matchers are not used.",
                  "Gehen direkt über ein Mailziel, das in Proxmox eingerichtet ist. Die Matcher spielen keine Rolle.")}</p>{unsent}
<fieldset><legend>{t("Report about the runs", "Bericht über die Läufe")}</legend>{mails}</fieldset>
<fieldset><legend>{t("Mail target", "Mailziel")}</legend>{ways}</fieldset>
<fieldset><label class="lab" for="to">{t("Recipients", "Empfänger")}</label>
<input id="to" type="text" name="to" value="{e(st.get("TO", "").replace(",", ", "))}" autocomplete="off">
<span class="mut">{t("Several addresses separated by commas. Empty: the addresses set in the target.",
                     "Mehrere Adressen mit Komma trennen. Leer: die Adressen, die im Ziel hinterlegt sind.")}</span></fieldset>
<fieldset><legend>{t("New versions of this tool", "Neue Versionen dieses Tools")}</legend>
<label class="choice"><input type="checkbox" name="news" value="yes"{" checked" if st.get("NEWS") == "yes" else ""}>
<span>{t("Tell me about new versions", "Über neue Versionen benachrichtigen")}<br><span class="mut">{
    t("Looks on GitHub once a day, one mail per version. Nothing is installed by itself.",
      "Schaut einmal am Tag bei GitHub nach, eine Mail je Version. Installiert wird nichts von selbst.")}</span></span></label></fieldset>
<div class="row"><button class="primary">{t("Save", "Speichern")}</button>
<button formaction="/testmail">{t("Save and send test mail", "Speichern und Testmail schicken")}</button></div>
<details><summary>{t("The test mail does not arrive?", "Die Testmail kommt nicht an?")}</summary><p>{
    t("Test the target in Proxmox as well. If the mail server accepted the mail, it may be in the spam folder.",
      "Teste auch das Ziel in Proxmox. Hat der Mailserver die Mail angenommen, liegt sie vielleicht im Spamordner.")}</p></details></form>""", bool(unsent) or not targets)

    remove = section(t("Remove", "Entfernen"), t("Take the tool off this host", "Das Tool von diesem Host löschen"), f"""<div><p>{
    t("Deletes schedule, settings and this web interface from the host. Installed updates and container snapshots stay. "
      "A disabled old cron entry has to be switched on again by hand.",
      "Löscht Zeitplan, Einstellungen und diese Weboberfläche vom Host. Installierte Updates und Container-Snapshots "
      "bleiben. Einen stillgelegten alten Cron-Eintrag musst du selbst wieder einschalten.")}</p>
{button(key, "/uninstall", t("Yes, remove everything", "Ja, alles entfernen"))}</div>""")
    kind = TYPES.get(st.get("TYPE"))
    info = " · ".join(filter(None, (kind and t(*kind), own.get("NODE"))))
    return page(lang, "Proxmox Auto-Update", f"""{header_html(lang, s, info)}{message}
{news}{old}<section class="card">{state}</section>
<section class="card set"><h2>{t("Settings", "Einstellungen")}{where}</h2>
{schedule}{containers_html(lang, key, st)}{notifications}{remove}</section>""", "10" if running or updating else "")


CHECKS = {"cluster_ok": ("Cluster", "Cluster"), "tasks_ok": ("Running tasks", "Laufende Aufgaben"),
          "ceph_ok": ("Ceph", "Ceph"), "zfs_ok": ("ZFS", "ZFS"), "san_ok": ("iSCSI and SAN", "iSCSI und SAN")}


def back(lang, node=""):
    return f'<p><a href="/{"?node=" + quote(node) if node else ""}">{pick(lang, "Back", "Zurück")}</a></p>'


def check_page(lang, s, text, node=""):
    rows = []
    for line in text.splitlines():
        line = re.sub(r"^\S+ \S+ ", "", line)
        m = re.match(r"\[(OK|ERROR)\]\s+(\w+)(?:: (.*))?$", line)
        if m and m[2] in CHECKS:
            good = m[1] == "OK"
            word = pick(lang, "Fine", "In Ordnung") if good else pick(lang, "Obstacle", "Hindernis")
            rows.append(f'<li><b class="{"ok" if good else "bad"}">{word}</b> {pick(lang, *CHECKS[m[2]])}'
                        f'{": " + e(m[3]) if m[3] else ""}</li>')
        else:
            rows.append(f'<li class="mut">{e(line.removeprefix("[INFO] "))}</li>')
    return page(lang, pick(lang, "Check", "Prüfung"), f"""{header_html(lang, s)}<section class="card">
<h2>{pick(lang, "Restart conditions", "Neustart-Bedingungen")}{" – " + e(node) if node else ""}</h2>
<ul>{"".join(rows)}</ul></section>{back(lang, node)}""")


def log_page(lang, s, text, node=""):
    title = pick(lang, "Log", "Protokoll")
    return page(lang, title, f"""{header_html(lang, s)}<section class="card"><h2>{title}{" – " + e(node) if node else ""}</h2>
<pre tabindex="0">{e(text) or pick(lang, "No entries yet.", "Noch keine Einträge.")}</pre></section>{back(lang, node)}""")


def simple_page(lang, en, de):
    text = pick(lang, en, de)
    return page(lang, text, f"<p>{e(text)}</p>{back(lang)}")


# --- HTTP ------------------------------------------------------------------------

class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 32

    def __init__(self, port, ctx, api):
        self.ctx, self.api, self.sessions = ctx, api, Sessions()
        self.slots_lock = threading.Lock()
        self.slots = {}      # source -> open connections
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
        source = source_of(client_address[0])
        with self.slots_lock:
            mine = self.slots.get(source, 0)
            free = mine < MAX_PER_ADDRESS and sum(self.slots.values()) < MAX_CONNECTIONS
            if free:
                self.slots[source] = mine + 1
        if not free:
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.release(client_address)
            raise

    def release(self, client_address):
        source = source_of(client_address[0])
        with self.slots_lock:
            self.slots[source] -= 1
            if not self.slots[source]:
                del self.slots[source]

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.release(client_address)

    def handle_error(self, request, client_address):
        ex = sys.exc_info()[1]
        if not isinstance(ex, OSError):     # broken connections are normal
            log(f"Error: {type(ex).__name__}: {ex}")


ACTIONS = {"/testmail": ("testmail", "Settings saved, test mail sent.", "Einstellungen gespeichert, Testmail verschickt."),
           "/off": ("off", "Schedule switched off.", "Zeitplan abgeschaltet."),
           "/start": ("start", "Update started.", "Update gestartet."),
           "/oldcron": ("oldcron", "Old entry disabled.", "Alter Eintrag stillgelegt.")}


class Handler(BaseHTTPRequestHandler):
    server_version = "pve-auto-update"
    sys_version = ""

    def setup(self):
        # TLS here in the thread of its own, otherwise one client blocks all others
        self.request.settimeout(15)
        self.request = self.server.ctx.wrap_socket(self.request, server_side=True, do_handshake_on_connect=False)
        # Whoever sends byte by byte must not be able to occupy a connection for good
        self.deadline = threading.Timer(READ_TIME, self.expire)
        self.deadline.daemon = True
        self.deadline.start()
        try:
            self.request.do_handshake()
        except BaseException:
            self.deadline.cancel()
            self.request.close()
            raise
        super().setup()

    def expire(self):
        try:
            self.request.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def finish(self):
        self.deadline.cancel()
        try:
            super().finish()
        finally:
            self.request.close()

    def log_message(self, *args):
        pass

    @property
    def address(self):
        return self.client_address[0].removeprefix("::ffff:")

    def read_cookie(self, name):
        try:
            return http.cookies.SimpleCookie(self.headers.get("Cookie", ""))[name].value
        except (KeyError, http.cookies.CookieError):
            return None

    @property
    def lang(self):
        """The language chosen on the page, otherwise the first one of the browser we have."""
        chosen = self.read_cookie(LANG_COOKIE)
        if chosen in ("de", "en"):
            return chosen
        for part in self.headers.get("Accept-Language", "").split(","):
            code = part.split(";")[0].strip().lower().split("-")[0]
            if code in ("de", "en"):
                return code
        return "en"

    def send(self, content, code=200, headers=()):
        data = content.encode()
        self.send_response(code)
        for k, v in (("Content-Type", "text/html; charset=utf-8"), ("Content-Length", str(len(data))),
                     ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff"),
                     ("X-Frame-Options", "DENY"), ("Referrer-Policy", "same-origin"),
                     ("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; "
                      "form-action 'self'; frame-ancestors 'none'; base-uri 'none'"), *headers):
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def home(self, cookie=None, node=""):
        self.send("", 303, [("Location", "/?node=" + quote(node) if node else "/")] + ([("Set-Cookie", cookie)] if cookie else []))

    @staticmethod
    def cookie(value, age=MAX_AGE, name=COOKIE):
        return f"{name}={value}; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age={age}"

    def still_allowed(self, key, s):
        """Asks Proxmox on every request: a disabled account or withdrawn rights apply at once."""
        try:
            if self.server.api.allowed(s["ticket"]):
                return True
        except Denied:
            pass
        self.server.sessions.drop(key)
        log(f"Session ended, no longer allowed: {s['name']} from {self.address}")
        return False

    def chosen_node(self, s, fields):
        """The other node a request is about, empty for this one. Its own rights count."""
        node = fields.get("node", [""])[0]
        if node in ("", THIS_NODE):
            return ""
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]{0,62}", node):
            raise Problem("Invalid input.", "Ungültige Eingabe.")
        if not self.server.api.pve or not self.may_change(s, node):
            raise Problem(f"This account may not modify {node}.", f"Dieses Konto darf {node} nicht ändern.")
        return node

    def may_change(self, s, node):
        try:
            return self.server.api.allowed(s["ticket"], node)
        except Denied:
            return False

    def do_GET(self):
        self.deadline.cancel()
        lang = self.lang
        url = urlsplit(self.path)
        if url.path not in ("/", "/log"):
            return self.send(simple_page(lang, "Not found.", "Nicht gefunden."), 404)
        wish = parse_qs(url.query).get("lang", [""])[0]
        if wish in ("de", "en"):
            return self.home(self.cookie(wish, 365 * 86400, LANG_COOKIE))
        key = self.read_cookie(COOKIE)
        s = self.server.sessions.get(key)
        if not s:
            return self.send(login_page(lang, self.server.api.realms()))
        if s["stage"] == "tfa":
            return self.send(tfa_page(lang, s["csrf"]))
        try:
            if not self.still_allowed(key, s):
                return self.home(self.cookie("", 0))
            node = self.chosen_node(s, parse_qs(url.query))
            if url.path == "/log":
                return self.send(log_page(lang, s, command(lang, "log", node), node))
            own = status(lang)
            nodes = []
            if own.get("CLUSTER") == "yes":
                nodes = [dict(own, HOST=own["NODE"], STATE="ok")]
                nodes += [n for n in overview(lang) if self.may_change(s, n["HOST"])]
            st = status(lang, node) if node else own
            if "CT" in st and not self.server.api.containers_allowed(s["ticket"]):
                del st["CT"]
        except Problem as ex:
            return self.send(page(lang, pick(lang, "Error", "Fehler"),
                                  header_html(lang, s) + message_html(False, ex.text(lang)) + back(lang)), 503)
        message, s["message"] = s["message"], None
        self.send(main_page(lang, s, st, message_html(message[0], pick(lang, *message[1:])) if message else "",
                            nodes, node))

    do_HEAD = do_GET

    def do_POST(self):
        lang = self.lang
        refused = "Request refused.", "Anfrage abgelehnt."
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            length = -1
        origin = self.headers.get("Origin")
        if not 0 <= length <= MAX_BODY or (origin and origin != "https://" + self.headers.get("Host", "")):
            return self.send(simple_page(lang, *refused), 400)
        fields = parse_qs(self.rfile.read(length).decode("utf-8", "replace"), keep_blank_values=True)
        self.deadline.cancel()
        path = urlsplit(self.path).path
        if path == "/login":
            return self.sign_in(lang, fields)

        key = self.read_cookie(COOKIE)
        s = self.server.sessions.get(key)
        if not s:
            return self.home()
        if not hmac.compare_digest(fields.get("csrf", [""])[0].encode(), s["csrf"].encode()):
            return self.send(simple_page(lang, *refused), 403)
        if path == "/logout":
            self.server.sessions.drop(key)
            return self.home(self.cookie("", 0))
        if s["stage"] == "tfa":
            return self.second_factor(lang, key, s, fields) if path == "/tfa" else self.home()

        node = ""
        try:
            if not self.still_allowed(key, s):
                return self.home(self.cookie("", 0))
            if path in ("/selfupdate", "/spread", "/rollout"):
                # Changes all nodes, so the account needs the rights on all of them
                if self.server.api.pve:
                    for n in overview(lang):
                        self.chosen_node(s, {"node": [n["HOST"]]})
            else:
                node = self.chosen_node(s, fields)
            if path == "/check":
                return self.send(check_page(lang, s, command(lang, "check", node), node))
            if path == "/checkversion":
                found = command(lang, "checkversion").strip()
                s["message"] = ((True, f"Version {found} is available.", f"Version {found} ist verfügbar.") if found else
                                (True, "You already have the newest version.", "Du hast schon die neueste Version."))
                return self.home()
            if path == "/selfupdate":
                command(lang, "selfupdate")
                log(f"{s['name']} from {self.address}: selfupdate")
                return self.send(page(lang, "Proxmox Auto-Update", "<h1>" + pick(
                    lang, "The tool is being updated", "Das Tool wird aktualisiert") + "</h1><p>" + pick(
                    lang, "This takes about half a minute. Then this page goes back to the start by itself, and you sign in again.",
                    "Das dauert etwa eine halbe Minute. Danach geht es von selbst zurück zur Startseite, und du meldest dich "
                    "neu an.") + "</p>", refresh="30;url=/"))
            if path == "/uninstall":
                command(lang, "uninstall", node)
                log(f"{s['name']} from {self.address}: {node} uninstall")
                return self.send(page(lang, "Proxmox Auto-Update", "<h1>" + pick(
                    lang, "Proxmox Auto-Update is being removed", "Proxmox Auto-Update wird entfernt") + "</h1><p>" + pick(
                    lang, "This takes a few seconds. You can close this page.",
                    "Das dauert ein paar Sekunden. Du kannst die Seite schließen.") + "</p>"))
            if path in ("/spread", "/rollout", "/push"):
                command(lang, f"push {node}" if path == "/push" else path[1:])
                log(f"{s['name']} from {self.address}: {path[1:]} {node}")
                return self.home()
            if path == "/set":
                action = self.schedule(fields), "Schedule saved.", "Zeitplan gespeichert."
            elif path == "/containers":
                if not self.server.api.containers_allowed(s["ticket"]):
                    raise Problem("This account may not manage containers.", "Dieses Konto darf keine Container verwalten.")
                action = self.containers(fields), "Container selection saved.", "Container-Auswahl gespeichert."
            elif path == "/notify":
                action = self.notify(fields), "Setting saved.", "Einstellung gespeichert."
            else:
                action = ACTIONS.get(path)
            if path == "/testmail":
                # The button is in the form with the settings, so test what is selected there
                command(lang, self.notify(fields), node)
            if action:
                command(lang, action[0], node)
                log(f"{s['name']} from {self.address}: {node} {action[0]}")
                s["message"] = (True, *action[1:])
        except Problem as ex:
            s["message"] = (False, ex.en, ex.de)
        self.home(node=node)

    @staticmethod
    def schedule(fields):
        days = [d for d, _ in DAYS if d in fields.get("day", [])]
        at = fields.get("time", [""])[0]
        rhythm = fields.get("rhythm", [""])[0]
        if not days:
            raise Problem("Please select at least one weekday.", "Bitte mindestens einen Wochentag auswählen.")
        if not re.fullmatch(r"([01][0-9]|2[0-3]):[0-5][0-9]", at):
            raise Problem("Please enter a valid time.", "Bitte eine gültige Uhrzeit angeben.")
        if rhythm not in [r[0] for r in RHYTHMS]:
            raise Problem("Please select how often.", "Bitte auswählen, wie oft.")
        return f"set {','.join(days)} {at} {rhythm} {'yes' if 'restart' in fields else 'no'}"

    @staticmethod
    def notify(fields):
        mail = fields.get("mail", [""])[0]
        if mail not in [m[0] for m in MAILS]:
            raise Problem("Please select when to send a report.", "Bitte auswählen, wann ein Bericht kommt.")
        line = f"notify {mail} {'yes' if 'news' in fields else 'no'}"
        if "via" in fields:
            if not re.fullmatch(r"target:[A-Za-z0-9_][A-Za-z0-9._-]{0,100}", fields["via"][0]):
                raise Problem("Please select a mail target.", "Bitte ein Mailziel auswählen.")
            to = [x for x in re.split(r"[\s,;]+", fields.get("to", [""])[0]) if x]
            for x in to:
                if not re.fullmatch(r"[A-Za-z0-9._%+][A-Za-z0-9._%+-]*@[A-Za-z0-9.-]+", x):
                    raise Problem(f"This is not a valid mail address: {x[:100]}",
                                  f"Das ist keine gültige Mailadresse: {x[:100]}")
            if len(",".join(to)) > 1000:
                raise Problem("Too many recipients.", "Zu viele Empfänger.")
            line += f" {fields['via'][0]} {','.join(to) or '-'}"
        return line

    @staticmethod
    def containers(fields):
        numbers = [n for n in fields.get("ct", []) if re.fullmatch(r"[1-9][0-9]{2,8}", n)]
        on = "on" in fields
        if on and not numbers:
            raise Problem("Please select at least one container.", "Bitte mindestens einen Container auswählen.")
        return (f"containers {'yes' if on else 'no'} {','.join(numbers) or '-'} "
                f"{'yes' if 'nosnap' in fields else 'no'}")

    # Sign-in --------------------------------------------------------------------

    def sign_in(self, lang, fields):
        name = fields.get("name", [""])[0].strip()
        realm = fields.get("realm", [""])[0]
        user = name if "@" in name else f"{name}@{realm}"
        try:
            self.server.sessions.attempt(self.address)
            try:
                ticket, account = self.server.api.ticket(user, fields.get("password", [""])[0])
            except SecondFactor as f:
                return self.home(self.cookie(self.server.sessions.new(stage="tfa", name=user, challenge=f.ticket)))
            self.signed_in(ticket, account)
        except Problem as ex:
            log(f"Sign-in refused: {user[:100]} from {self.address}")
            self.send(login_page(lang, self.server.api.realms(), ex.text(lang), name), 401)

    def second_factor(self, lang, key, s, fields):
        code = fields.get("code", [""])[0].replace(" ", "")
        kind = "totp" if re.fullmatch(r"[0-9]{6,8}", code) else "recovery"
        try:
            self.server.sessions.attempt(self.address)
            ticket, account = self.server.api.ticket(s["name"], f"{kind}:{code}", s["challenge"])
            self.server.sessions.drop(key)
            self.signed_in(ticket, account)
        except Problem as ex:
            log(f"Second factor refused: {s['name'][:100]} from {self.address}")
            self.send(tfa_page(lang, s["csrf"], ex.text(lang)), 401)

    def signed_in(self, ticket, account):
        if not self.server.api.allowed(ticket):
            raise Problem("This account may not modify and restart the system.",
                          "Dieses Konto darf das System nicht ändern und neu starten.")
        self.server.sessions.success(self.address)
        log(f"Signed in: {account} from {self.address}")
        self.server.sessions.drop(self.read_cookie(COOKIE))
        self.home(self.cookie(self.server.sessions.new(stage="ok", name=account, ticket=ticket)))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8016)
    p.add_argument("--api", type=int, choices=(8006, 8007), required=True)
    a = p.parse_args()
    folder = os.environ["CREDENTIALS_DIRECTORY"]
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(os.path.join(folder, "cert"), os.path.join(folder, "key"))
    server = Server(a.port, ctx, Api(a.api))
    log(f"Web interface running on port {a.port}")
    server.serve_forever()


if __name__ == "__main__":
    main()
