import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import egressd


class ShutdownTests(unittest.TestCase):
    def test_signals_stop_the_serving_thread(self):
        script = """
import os
import signal
import sys
import threading
from unittest.mock import patch
sys.path.insert(0, os.getcwd())
import egressd

signal_name, config_path = sys.argv[1:]
serve_forever = egressd.ThreadingHTTPServer.serve_forever
def serve_with_signal(server):
    timer = threading.Timer(0.1, signal.raise_signal, args=(getattr(signal, signal_name),))
    timer.daemon = True
    timer.start()
    return serve_forever(server)

with patch.object(egressd.App, "start"), \\
     patch.object(egressd.os, "geteuid", return_value=0, create=True), \\
     patch.object(egressd.ThreadingHTTPServer, "serve_forever", serve_with_signal), \\
     patch.object(sys, "argv", ["egressd.py", "--config", config_path]):
    sys.exit(egressd.main())
"""
        with tempfile.TemporaryDirectory() as tmp:
            config = os.path.join(tmp, "config.json")
            with open(config, "w", encoding="utf-8") as fh:
                json.dump({"port": 0, "state_file": os.path.join(tmp, "state.json"),
                           "token_file": os.path.join(tmp, "token")}, fh)
            for name in ("SIGTERM", "SIGINT"):
                with self.subTest(signal=name):
                    result = subprocess.run(
                        [sys.executable, "-B", "-c", script, name, config],
                        cwd=os.path.dirname(os.path.abspath(__file__)),
                        capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("shutting down (rules stay in place)", result.stderr)


class KillSwitchTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        cfg = dict(egressd.DEFAULTS)
        cfg.update(
            state_file=os.path.join(self.tmp.name, "state.json"),
            events_file=os.path.join(self.tmp.name, "events.jsonl"),
            killswitch_pause=False,
        )
        self.app = egressd.App(cfg)

    def test_kill_drops_before_established_and_covers_bridges(self):
        rules = self.app.nft.render(self.app.cfg, [], True)
        established = next(i for i, line in enumerate(rules)
                           if "out_chain" in line and "ct state established" in line)
        for match in ("ip saddr @srcs", "ip daddr @srcs", "ip saddr @labs", "ip daddr @labs"):
            drop = next(i for i, line in enumerate(rules)
                        if "out_chain %s counter drop" % match in line)
            self.assertLess(drop, established)
        self.assertTrue(any("kill_fwd meta ibrname" in line for line in rules))
        self.assertTrue(any("kill_out oifname @cage_bridges counter drop" in line for line in rules))

    def test_tools_are_isolated_from_each_other_but_each_reaches_the_lab(self):
        rules = self.app.nft.render(self.app.cfg, [], False)
        self.assertEqual(self.app.cfg["sources"],
                         ["172.30.10.0/24", "172.30.30.0/24", "172.30.40.0/24", "172.30.50.0/24"])
        self.assertEqual(self.app.cfg["bridges"], ["artex0", "cairn0", "strix0", "cyberstrike0"])
        first_drop = next(i for i, line in enumerate(rules)
                          if "out_chain ip saddr @srcs ip daddr @srcs counter drop" in line)
        for name in ("artex", "cairn", "strix", "cyberstrike"):
            accept = next(i for i, line in enumerate(rules)
                          if "ip saddr @t_%s ip daddr @t_%s accept" % (name, name) in line)
            self.assertLess(accept, first_drop)
            # Every tool reaches the lab, and lab targets can call back into it.
            self.assertTrue(any("saddr @t_%s ip daddr @labs accept" % name in line for line in rules))
            self.assertTrue(any("@labs ip daddr @t_%s accept" % name in line for line in rules))
        # Tools remain cut off from each other and from the lab as a whole.
        for match in ("ip saddr @srcs ip daddr @srcs", "ip saddr @srcs ip daddr @labs",
                      "ip saddr @labs ip daddr @srcs"):
            self.assertTrue(any("out_chain %s counter drop" % match in line for line in rules))

    def test_denials_are_attributed_to_the_tool(self):
        self.assertEqual(self.app.tool_of("172.30.10.2"), "artex")
        self.assertEqual(self.app.tool_of("172.30.30.2"), "cairn")
        self.assertEqual(self.app.tool_of("8.8.8.8"), "")
        self.app.on_denied("deny", "172.30.30.2", "203.0.113.9", 443, "tcp")
        self.app.on_denied("deny", "172.30.10.2", "203.0.113.9", 443, "tcp")
        pending = next(iter(self.app.state.pending.values()))
        self.assertEqual(sorted(pending["tools"]), ["artex", "cairn"])
        self.assertEqual([e["tool"] for e in self.app.state.events if e["kind"] == "deny"],
                         ["cairn", "artex"])

    def test_old_config_keeps_its_artex_network(self):
        path = os.path.join(self.tmp.name, "old.json")
        with open(path, "w") as fh:
            json.dump({"sources": ["10.9.0.0/24"], "bridges": ["old0"]}, fh)
        cfg = egressd.load_config(path)
        self.assertEqual(cfg["tools"]["artex"]["subnet"], "10.9.0.0/24")
        self.assertEqual(cfg["tools"]["artex"]["bridge"], "old0")
        self.assertIn("cairn", cfg["tools"])

    def _pending(self, *dsts):
        for i, dst in enumerate(dsts):
            self.app.on_denied("deny", "172.30.10.2", dst, 443 + i, "tcp")
        return list(self.app.state.pending.values())

    def test_reject_all_blocks_every_pending_destination_in_one_reconcile(self):
        self.app.reconcile = lambda: True
        self.app._flush = lambda *a: {"flows": 1}
        self._pending("203.0.113.9", "198.51.100.4", "192.0.2.7")
        self.assertEqual(len(self.app.snapshot()["pending"]), 3)

        out = self.app.block_all_pending(note="bulk")

        self.assertEqual(out["blocked"], 3)
        self.assertEqual(out["flows"], 3)
        self.assertEqual(self.app.snapshot()["pending"], [])
        rules = {r["dst"]: r for r in self.app.state.rules}
        self.assertEqual(sorted(rules), ["192.0.2.7", "198.51.100.4", "203.0.113.9"])
        self.assertTrue(all(r["action"] == "block" for r in rules.values()))
        self.assertEqual(self.app.state.events[-1]["kind"], "block_all")
        self.assertEqual(self.app.state.events[-1]["count"], 3)

    def test_reject_all_skips_destinations_that_already_have_a_rule(self):
        self.app.reconcile = lambda: True
        self.app._flush = lambda *a: {"flows": 0}
        self._pending("203.0.113.9", "198.51.100.4")
        self.app.state.put_rule("203.0.113.9", 443, "tcp", "allow")

        out = self.app.block_all_pending()

        self.assertEqual(out, {"blocked": 1, "skipped": 1, "flows": 0})
        kept = self.app.state.find_rule("203.0.113.9", 443, "tcp")
        self.assertEqual(kept["action"], "allow")

    def test_reject_all_with_nothing_pending_does_not_touch_the_ruleset(self):
        self.app.reconcile = lambda: False
        self.assertEqual(self.app.block_all_pending(), {"blocked": 0, "skipped": 0, "flows": 0})
        self.assertEqual(len(self.app.state.events), 0)

    def test_dismiss_all_clears_without_creating_rules(self):
        self.app.reconcile = lambda: False
        self._pending("203.0.113.9", "198.51.100.4")

        self.assertEqual(self.app.dismiss_all_pending(), 2)

        self.assertEqual(self.app.snapshot()["pending"], [])
        self.assertEqual(self.app.state.rules, [])
        self.assertEqual(self.app.state.events[-1]["kind"], "pending_cleared")
        self.assertEqual(self.app.dismiss_all_pending(), 0)

    def test_rule_note_can_be_edited_and_all_rules_cleared(self):
        self.app.reconcile = lambda: True
        self.app._flush = lambda *a: {"flows": 2}
        rule = self.app.allow("203.0.113.9", 443, "tcp")
        self.assertEqual(self.app.set_note(rule["id"], " api.example.com ")["note"], "api.example.com")
        self.assertEqual(self.app.state.rules[0]["note"], "api.example.com")
        self.assertIsNone(self.app.set_note("missing", "x"))
        self.app.block("203.0.113.10", 80, "tcp")
        self.assertEqual(self.app.clear_rules(), 2)
        self.assertEqual(self.app.state.rules, [])
        self.assertEqual(self.app.state.events[-1]["kind"], "rules_cleared")
        self.assertEqual(self.app.clear_rules(), 0)

    def test_dns_without_explicit_upstream_reports_failure_after_firewall(self):
        container = {
            "Name": "/artex",
            "HostConfig": {"Dns": []},
            "NetworkSettings": {"Networks": {"egress": {"IPAddress": "172.30.10.2"}}},
        }
        responses = [
            subprocess.CompletedProcess([], 0, stdout="28.0.0\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout="abc\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout=json.dumps([container]), stderr=""),
        ]
        with patch.object(self.app.nft, "apply") as apply, \
             patch.object(egressd, "flush_subnets", return_value=0), \
             patch.object(egressd.subprocess, "run", side_effect=responses):
            with self.assertRaisesRegex(RuntimeError, "DNS may bypass"):
                self.app.set_killswitch(True)
        self.assertTrue(self.app.state.killswitch)
        self.assertTrue(apply.call_args.args[2])
        self.assertEqual(self.app.state.events[-1]["kind"], "killswitch_dns_error")
        self.assertIn("DNS may bypass", self.app.snapshot()["status"]["dns_error"])

    def test_docker_failure_is_not_reported_as_success(self):
        with patch.object(self.app.nft, "apply"), \
             patch.object(egressd, "flush_subnets", return_value=0), \
             patch.object(egressd.subprocess, "run", side_effect=OSError("docker unavailable")):
            with self.assertRaisesRegex(RuntimeError, "cannot verify container DNS"):
                self.app.set_killswitch(True)
        self.assertFalse(self.app.snapshot()["status"]["ok"])
        self.assertTrue(self.app.state.killswitch)

    def test_explicit_dns_and_unrelated_containers(self):
        containers = [
            {"Name": "/artex", "HostConfig": {"Dns": ["1.1.1.1"]},
             "NetworkSettings": {"Networks": {"egress": {"IPAddress": "172.30.10.2"}}}},
            {"Name": "/other", "HostConfig": {"Dns": []},
             "NetworkSettings": {"Networks": {"other": {"IPAddress": "172.17.0.2"}}}},
        ]
        responses = [
            subprocess.CompletedProcess([], 0, stdout="28.0.0\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout="abc def\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout=json.dumps(containers), stderr=""),
        ]
        with patch.object(egressd.subprocess, "run", side_effect=responses):
            self.app._check_cage_dns()

    def test_release_failure_does_not_unpause_or_clear_kill_state(self):
        self.app.state.killswitch = True
        self.app.state.save()
        with patch.object(self.app.nft, "apply", side_effect=egressd.NftError("rejected")), \
             patch.object(self.app, "_thaw") as thaw:
            with self.assertRaisesRegex(RuntimeError, "rejected"):
                self.app.set_killswitch(False)
        thaw.assert_not_called()
        self.assertTrue(self.app.state.killswitch)
        with open(self.app.state.path, encoding="utf-8") as state_file:
            self.assertTrue(json.load(state_file)["killswitch"])


if __name__ == "__main__":
    unittest.main()
