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
        for bad in ({}, {"mail": ["x"]}, {"mail": ["never no"]}):
            with self.assertRaises(web.Problem):
                web.Handler.notify(bad)

    def test_log_lines_cannot_be_forged(self):
        with mock.patch("builtins.print") as p:
            web.log("a\nb\x1b[31m")
        self.assertEqual(p.call_args.args[0], "a?b?[31m")

    def test_output_is_escaped(self):
        bad = "<script>"
        s = {"csrf": "x", "name": bad}
        st = {"OLDCRON": [bad], "CTDATA": [["101", "running", bad, bad]], "CT": "yes", "NODE": bad, "LAST": "1 " + bad,
              "NEWVERSION": bad, "TIME": bad, "VERSION": bad}
        for lang in ("en", "de"):
            for html in (web.main_page(lang, s, st, ""), web.check_page(lang, s, "a b [ERROR] zfs_ok: " + bad),
                         web.log_page(lang, s, bad), web.login_page(lang, [(bad, bad)], bad, bad)):
                self.assertNotIn(bad, html)


if __name__ == "__main__":
    unittest.main()
