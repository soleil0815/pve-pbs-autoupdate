"""Tests for web.py: python3 -m unittest discover tests"""
import os
import sys
import threading
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import web  # noqa: E402


class Limits(unittest.TestCase):
    def count(self, addresses):
        sessions, passed = web.Sessions(), 0
        for a in addresses:
            try:
                sessions.attempt(a)
                passed += 1
            except web.Problem:
                pass
        return passed

    def test_ipv6_network_counts_as_one(self):
        self.assertEqual(self.count(f"2001:db8::{i:x}" for i in range(50)), web.MAX_FAILURES)

    def test_mapped_ipv4_is_the_ipv4_address(self):
        self.assertEqual(self.count(["::ffff:192.0.2.1", "192.0.2.1"] * 10), web.MAX_FAILURES)

    def test_other_ipv4_addresses_count_separately(self):
        self.assertEqual(self.count(f"192.0.2.{i}" for i in range(1, 21)), 20)

    def test_parallel_attempts(self):
        sessions, passed = web.Sessions(), []

        def attempt():
            try:
                sessions.attempt("192.0.2.1")
                passed.append(1)
            except web.Problem:
                pass
        threads = [threading.Thread(target=attempt) for _ in range(40)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(len(passed), web.MAX_FAILURES)


class Rights(unittest.TestCase):
    def api(self, answer):
        api = web.Api(8006)
        api.call = mock.Mock(return_value=(answer, []))
        return api

    def path(self):
        return "/nodes/" + web.socket.gethostname().split(".")[0]

    def test_listed_privileges_count_even_without_propagation(self):
        self.assertTrue(self.api({self.path(): {"Sys.Modify": 0, "Sys.PowerMgmt": 0}}).allowed("t"))

    def test_missing_privilege(self):
        for rights in ({}, {"Sys.Modify": 1}, {"Sys.Audit": 1}):
            self.assertFalse(self.api({self.path(): rights}).allowed("t"))
        self.assertFalse(self.api(None).allowed("t"))

    def test_containers_need_rights_on_guests(self):
        self.assertFalse(self.api({"/vms": {"VM.Audit": 1}}).containers_allowed("t"))
        self.assertTrue(self.api({"/vms": {"VM.Audit": 1, "VM.Console": 1, "VM.Snapshot": 1}}).containers_allowed("t"))

    def test_withdrawn_rights_end_the_session(self):
        for result in (mock.Mock(return_value=False), mock.Mock(side_effect=web.Denied("x"))):
            handler = web.Handler.__new__(web.Handler)
            handler.client_address = ("192.0.2.1", 1)
            handler.server = mock.Mock(sessions=web.Sessions())
            handler.server.api.allowed = result
            key = handler.server.sessions.new(name="a@pve", ticket="t")
            with mock.patch.object(web, "log"):
                self.assertFalse(handler.still_allowed(key, handler.server.sessions.get(key)))
            self.assertIsNone(handler.server.sessions.get(key))


class Input(unittest.TestCase):
    good = {"day": ["Sun"], "time": ["03:00"], "rhythm": ["weekly"]}

    def test_schedule(self):
        self.assertEqual(web.Handler.schedule(self.good), "set Sun 03:00 weekly no")

    def test_schedule_refuses_anything_else(self):
        for change in ({"day": ["Sun\nx"]}, {"time": ["03:00\n"]}, {"time": ["24:00"]}, {"rhythm": ["x y"]}):
            with self.assertRaises(web.Problem):
                web.Handler.schedule({**self.good, **change})

    def test_containers(self):
        self.assertEqual(web.Handler.containers({"on": ["1"], "ct": ["101", "1;id", "102\n", "103"]}),
                         "containers yes 101,103 no")

    def test_notify(self):
        self.assertEqual(web.Handler.notify({"mail": ["problems"], "news": ["yes"]}), "notify problems yes")
        self.assertEqual(web.Handler.notify({"mail": ["never"], "via": ["target:x"]}), "notify never no target:x -")
        self.assertEqual(web.Handler.notify({"mail": ["never"], "via": ["target:a.b"], "to": ["a@b.de, c+d@e.org;\n"]}),
                         "notify never no target:a.b a@b.de,c+d@e.org")
        for to in ("a", "-x@y", "a@b@c", "a@b\r\nBcc:x@y", "a@b $(id)", "ä@b.de"):
            with self.assertRaises(web.Problem):
                web.Handler.notify({"mail": ["never"], "via": ["target:x"], "to": [to]})
        for bad in ({}, {"mail": ["x"]}, {"mail": ["never"], "via": ["root"]}, {"mail": ["never"], "via": ["target:a b"]}, {"mail": ["never no"]}):
            with self.assertRaises(web.Problem):
                web.Handler.notify(bad)

    def test_log_lines_cannot_be_forged(self):
        with mock.patch("builtins.print") as p:
            web.log("a\nb\x1b[31m")
        self.assertEqual(p.call_args.args[0], "a?b?[31m")

    def test_older_version(self):
        self.assertTrue(web.older("0.9.0", "0.10.0"))
        self.assertFalse(web.older("0.5.0", "0.5.0"))
        self.assertFalse(web.older("", "0.5.0"))

    def test_nodes_are_escaped_and_forms_name_their_node(self):
        bad = "<script>x</script>"
        s = {"csrf": "x", "name": "root@pam"}
        st = {"OLDCRON": [], "CTDATA": [], "NODE": "pve2", "CT": "no"}
        nodes = [{"HOST": "pve1", "STATE": "ok", "VERSION": "0.5.0"},
                 {"HOST": bad, "STATE": "ok", "VERSION": bad, "LAST": "1 " + bad, "SELFUPDATE": bad, "ACTIVE": "yes", "NEXT": bad},
                 {"HOST": bad, "STATE": "missing"}, {"HOST": "pve4", "STATE": bad}]
        for lang in ("en", "de"):
            html = web.main_page(lang, s, st, "", nodes, "pve2")
            self.assertNotIn("<script", html)
            for form in html.split("<form")[1:]:
                form = form.split("</form>")[0]
                if not any(x in form for x in ('"/logout"', '"/checkversion"', '"/selfupdate"', '"/push"', '"/rollout"', '"/spread"')):
                    self.assertIn('name="node" value="pve2"', form)

    def test_rights_on_the_other_node_count(self):
        asked = []

        class Fake:
            pve = True

            def allowed(self, ticket, node=""):
                asked.append(node)
                return node == "pve2"

        h = web.Handler.__new__(web.Handler)
        h.server = type("S", (), {"api": Fake()})()
        s = {"ticket": "t"}
        self.assertEqual(h.chosen_node(s, {}), "")
        self.assertEqual(h.chosen_node(s, {"node": [web.THIS_NODE]}), "")
        self.assertEqual(h.chosen_node(s, {"node": ["pve2"]}), "pve2")
        for node in ("pve3", "-x", "a b", "a;id", "../x", "pve2\n"):
            with self.assertRaises(web.Problem):
                h.chosen_node(s, {"node": [node]})
        self.assertEqual(asked, ["pve2", "pve3"])

    def test_version_is_shown_on_every_node(self):
        s = {"csrf": "x", "name": "root@pam"}
        st = {"OLDCRON": [], "CTDATA": [], "TARGET": [], "NODE": "pve2", "VERSION": "0.1.0"}
        for own, there, gone in (({"CHECKED": "1"}, "Up to date", "/selfupdate"), ({}, "Not checked", "Up to date"),
                                 ({"NEWVERSION": "0.9.0"}, "/selfupdate", "Up to date")):
            html = web.main_page("en", s, st, "", [dict(st, HOST="pve1", STATE="ok", **own)], "pve2")
            self.assertIn(there, html)
            self.assertNotIn(gone, html)

    def test_browser_title_names_the_program(self):
        s = {"csrf": "x", "name": "root@pam"}
        for html in (web.login_page("de", []), web.tfa_page("de", "x"), web.log_page("de", s, ""), web.check_page("de", s, "")):
            self.assertIn("<title>Proxmox Auto-Update – ", html)
        self.assertIn("<title>Proxmox Auto-Update</title>", web.page("de", "Proxmox Auto-Update", ""))

    def test_output_is_escaped(self):
        bad = "<script>"
        s = {"csrf": "x", "name": bad}
        st = {"OLDCRON": [bad], "CTDATA": [["101", "running", bad, bad]], "CT": "yes", "NODE": bad, "LAST": "1 " + bad,
              "NEWVERSION": bad, "TIME": bad, "VERSION": bad, "VIA": "target:" + bad, "TO": bad,
              "TARGET": [bad + "|" + bad], "UNSENT": bad}
        gone = dict(st, TARGET=[])
        for lang in ("en", "de"):
            for html in (web.main_page(lang, s, st, ""), web.main_page(lang, s, gone, ""), web.check_page(lang, s, "a b [ERROR] zfs_ok: " + bad),
                         web.log_page(lang, s, bad), web.login_page(lang, [(bad, bad)], bad, bad)):
                self.assertNotIn(bad, html)


if __name__ == "__main__":
    unittest.main()
