"""Additional pre-release regression tests for Clack UTP v3.0.8."""

import hashlib
import json
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

from test_clack_utp import BIN, MockSocketServer, plat_tag, run_utp, sha256_bytes


class ClackUtpRegressionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not BIN.is_file():
            raise AssertionError(f"compiled binary not found at {BIN}")

    def test_boolean_flags_reject_inline_values(self):
        for args in (
            ["close", "--slot", "1", "--confirm=false"],
            ["open", "--harness", "h", "--profile", "p", "--confirm=0"],
            ["inspect", "--slot", "1", "--raw=false"],
            ["message", "--from", "1", "--to", "2", "--notice-only=false", "hi"],
            ["update", "--check=false"],
            ["update", "--rollback=true"],
            ["report", "--route", "r", "--project", "p", "--new", "x", "--user-authorized=false"],
        ):
            r = run_utp(args)
            self.assertNotEqual(r.returncode, 0, f"expected nonzero for {args}")
            self.assertIn("does not take a value", r.stderr, f"missing msg for {args}: {r.stderr}")

    def test_report_rejects_unicode_line_boundaries(self):
        with tempfile.TemporaryDirectory(prefix="utp-uni-") as tmp:
            hook_dir = Path(tmp) / "priv"
            hook_dir.mkdir(mode=0o700)
            hook = hook_dir / "report-hook"
            hook.write_text("#!/bin/sh\ncat >/dev/null\n", encoding="utf-8")
            os.chmod(hook, 0o700)
            env = {"UTP_REPORT_HOOK": str(hook)}
            for sep in ("\u2028", "\u2029", "\u0085", "\x0b", "\x0c", "\x1c"):
                r = run_utp(
                    ["report", "--route", "main", "--project", "demo", "--new", f"a{sep}b", "--user-authorized"],
                    env,
                )
                self.assertNotEqual(r.returncode, 0, f"should reject {repr(sep)}")
                self.assertIn("single line", r.stderr)

    def test_unwritable_cache_fails_preference_writes(self):
        with tempfile.TemporaryDirectory(prefix="utp-ro-") as tmp:
            blocker = Path(tmp) / "not-a-dir"
            blocker.write_text("x", encoding="utf-8")
            env = {"XDG_CACHE_HOME": str(blocker)}
            for flag in (["--checks", "off"], ["--auto", "on"], ["--auto", "off"]):
                r = run_utp(["update", *flag], env)
                self.assertNotEqual(r.returncode, 0, f"expected failure for {flag}")

    def test_installer_layout_upgrade_rollback_skip_and_cleanup(self):
        with tempfile.TemporaryDirectory(prefix="utp-inst-") as tmp:
            t = Path(tmp)
            home = t / "utp-home"
            v30 = home / "3.0.8"
            v30.mkdir(parents=True)
            bin30 = v30 / "utp"
            shutil.copy2(BIN, bin30)
            os.chmod(bin30, 0o755)
            (v30 / ".utp-installed").write_text("installed by test\nversion=3.0.8\n", encoding="utf-8")
            (home / "current").symlink_to(v30)
            cmd_link = t / "bin" / "utp"
            cmd_link.parent.mkdir()
            cmd_link.symlink_to(home / "current" / "utp")

            new_ver = "3.1.0"
            arch_name = f"utp-{new_ver}-{plat_tag()}.tar.gz"
            rel_dir = t / "release"
            rel_dir.mkdir()
            fake_bin = t / "fake-utp"
            fake_bin.write_text("#!/bin/sh\necho 'utp 3.1.0'\n", encoding="utf-8")
            os.chmod(fake_bin, 0o755)
            arch_path = rel_dir / arch_name
            with tarfile.open(arch_path, "w:gz") as tf:
                tf.add(fake_bin, arcname="utp")
            digest = sha256_bytes(arch_path.read_bytes())
            (rel_dir / "SHA256SUMS").write_text(f"{digest}  {arch_name}\n", encoding="utf-8")

            api_file = t / "latest.json"
            api_file.write_text(json.dumps({
                "tag_name": f"v{new_ver}", "draft": False, "prerelease": False, "body": "Notes",
            }), encoding="utf-8")
            cache = t / "cache"
            env = {
                "XDG_CACHE_HOME": str(cache),
                "UTP_UPDATE_API": f"file://{api_file}",
                "UTP_RELEASE_BASE": f"file://{rel_dir}",
            }

            up = run_utp(["update"], env, bin_path=cmd_link)
            self.assertEqual(up.returncode, 0, up.stderr)
            self.assertEqual(Path(os.readlink(home / "current")).resolve(), (home / new_ver).resolve())
            self.assertEqual(Path(os.readlink(home / "previous")).resolve(), v30.resolve())
            self.assertEqual(subprocess.run([str(cmd_link), "--version"], capture_output=True, text=True).stdout.strip(), "utp 3.1.0")

            rb_env = dict(env, UTP_CLIENT_PATH=str(home / new_ver / "utp"))
            rb = run_utp(["update", "--rollback"], rb_env, bin_path=BIN)
            self.assertEqual(rb.returncode, 0, rb.stderr)
            self.assertEqual(Path(os.readlink(home / "current")).resolve(), v30.resolve())
            self.assertFalse((home / "previous").exists())
            self.assertFalse((home / new_ver).exists())
            state = json.loads((cache / "utp" / "update.json").read_text(encoding="utf-8"))
            self.assertEqual(state["skip"], "3.0.8")

    def test_handoff_new_slot_end_to_end_and_failure_cleanup(self):
        events = []

        def handle(req):
            cmd = req["cmd"]
            events.append(cmd)
            if cmd == "list":
                return {"ok": True, "sessions": [{"slot": 1, "id": "mgr-1", "title": "Mgr", "harnessId": "h", "launchProfile": "p"}]}
            if cmd == "open":
                return {"ok": True, "session": {"slot": 2, "id": "wrk-2"}}
            if cmd == "inspect":
                return {"ok": True, "text": "ready prompt >"}
            if cmd == "register.manager":
                return {"ok": True, "managerSlot": 1, "from": 2}
            if cmd == "send":
                return {"ok": True}
            if cmd == "close":
                return {"ok": True, "closed": {"slot": 2, "id": "wrk-2"}}
            return {"ok": False, "error": "unexpected"}

        srv = MockSocketServer(handle)
        try:
            with tempfile.TemporaryDirectory(prefix="utp-pkt-") as tmp:
                pkt = Path(tmp) / "packet.md"
                pkt.write_text("# Goal\nShip it\n", encoding="utf-8")
                os.chmod(pkt, 0o600)
                env = {"UTP_SOCKET": str(srv.path), "ULTRATERM_SLOT": "1"}
                r = run_utp(["handoff", "--new-slot", "--harness", "h", "--profile", "p", "--packet", str(pkt), "--manager-slot", "1", "--confirm", "--user-authorized"], env)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("handoff submitted to worker slot 2", r.stdout)
                self.assertEqual(events, ["list", "open", "inspect", "inspect", "register.manager", "send"])
        finally:
            srv.close()

        fail_events = []

        def handle_fail(req):
            cmd = req["cmd"]
            fail_events.append(cmd)
            if cmd == "list":
                return {"ok": True, "sessions": [{"slot": 1, "id": "mgr-1", "title": "Mgr", "harnessId": "h", "launchProfile": "p"}]}
            if cmd == "open":
                return {"ok": True, "session": {"slot": 2, "id": "wrk-2"}}
            if cmd == "inspect":
                return {"ok": True, "text": "ready >"}
            if cmd == "register.manager":
                return {"ok": False, "error": "manager gone"}
            if cmd == "close":
                return {"ok": True, "closed": {"slot": 2, "id": "wrk-2"}}
            return {"ok": False, "error": "unexpected"}

        srv2 = MockSocketServer(handle_fail)
        try:
            with tempfile.TemporaryDirectory(prefix="utp-pkt-") as tmp:
                pkt = Path(tmp) / "packet.md"
                pkt.write_text("# Goal\nShip it\n", encoding="utf-8")
                os.chmod(pkt, 0o600)
                env = {"UTP_SOCKET": str(srv2.path), "ULTRATERM_SLOT": "1"}
                r = run_utp(["handoff", "--new-slot", "--harness", "h", "--profile", "p", "--packet", str(pkt), "--manager-slot", "1", "--confirm", "--user-authorized"], env)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn("close", fail_events)
        finally:
            srv2.close()

    def test_managed_install_skips_network_lookup(self):
        env = {
            "UTP_CLIENT_PATH": "/nonexistent/.ultraterm/bin/utp",
            "UTP_UPDATE_API": "file:///definitely-does-not-exist.json",
        }
        r = run_utp(["update"], env)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("managed by UltraTerm", r.stderr)

    def test_hook_stdin_write_failure_is_reported(self):
        with tempfile.TemporaryDirectory(prefix="utp-pipe-") as tmp:
            hook_dir = Path(tmp) / "priv"
            hook_dir.mkdir(mode=0o700)
            hook = hook_dir / "report-hook"
            # Exit immediately without reading stdin to trigger EPIPE on large payload.
            hook.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(hook, 0o700)
            env = {"UTP_REPORT_HOOK": str(hook)}
            items = []
            for i in range(12):
                items.extend(["--new", f"item {i} " + ("x" * 200)])
            r = run_utp(["report", "--route", "main", "--project", "demo", *items, "--user-authorized"], env)
            # Depending on kernel pipe buffer size, either succeeds cleanly or reports incomplete delivery (never silent crash).
            if r.returncode != 0:
                self.assertIn("incomplete hook delivery", r.stderr)


    def test_message_requires_recipient_identity_and_supports_to_id(self):
        received = []

        def handle(req):
            received.append(req)
            return {"ok": True, "recorded": True, "receiptId": req.get("receiptId", "r")}

        srv = MockSocketServer(handle)
        try:
            env = {"UTP_SOCKET": str(srv.path), "ULTRATERM_SLOT": "1"}
            bad = run_utp(["message", "--to", "2", "hello"], env)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("--expected-id", bad.stderr)
            self.assertEqual(len(received), 0)

            target_uuid = "11111111-2222-4333-8444-555555555555"
            ok1 = run_utp(["message", "--to-id", target_uuid, "hello by id"], env)
            self.assertEqual(ok1.returncode, 0, ok1.stderr)
            self.assertEqual(received[-1]["toId"], target_uuid)
            self.assertNotIn("to", received[-1])

            ok2 = run_utp(["message", "--to", target_uuid, "hello uuid in --to"], env)
            self.assertEqual(ok2.returncode, 0, ok2.stderr)
            self.assertEqual(received[-1]["toId"], target_uuid)
            self.assertNotIn("to", received[-1])
        finally:
            srv.close()

    def test_live_tmux_pane_identity_wins_over_stale_from_and_supports_slots_above_8(self):
        received = []

        def handle(req):
            received.append(req)
            return {"ok": True, "recorded": True, "receiptId": req.get("receiptId", "r")}

        srv = MockSocketServer(handle)
        try:
            with tempfile.TemporaryDirectory(prefix="utp-tmux-") as tmp:
                fake_tmux = Path(tmp) / "fake-tmux"
                sender_uuid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
                target_uuid = "11111111-2222-4333-8444-555555555555"
                fake_tmux.write_text(
                    f"#!/bin/sh\nprintf 'ultraterm-matrix-12\\t{sender_uuid}\\n'\n",
                    encoding="utf-8",
                )
                os.chmod(fake_tmux, 0o700)
                env = {
                    "UTP_SOCKET": str(srv.path),
                    "TMUX_PANE": "%99",
                    "TMUX_BIN": str(fake_tmux),
                    "ULTRATERM_SLOT": "6",
                }
                r = run_utp(["message", "--from", "6", "--to-id", target_uuid, "after renumber"], env)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("now slot 12", r.stderr)
                self.assertEqual(received[-1]["from"], 12)
                self.assertEqual(received[-1]["fromId"], sender_uuid)
                self.assertEqual(received[-1]["toId"], target_uuid)

                bad = run_utp(
                    ["message", "--from-id", "ffffffff-ffff-4fff-8fff-ffffffffffff", "--to-id", target_uuid, "spoof"],
                    env,
                )
                self.assertNotEqual(bad.returncode, 0)
                self.assertIn("does not match this pane", bad.stderr)
        finally:
            srv.close()


    def test_mixed_to_and_to_id_always_pins_expected_id_and_rejects_conflict(self):
        received = []
        srv = MockSocketServer(lambda req: (received.append(req) or {"ok": True, "recorded": True, "receiptId": req.get("receiptId", "r")}))
        try:
            env = {"UTP_SOCKET": str(srv.path), "ULTRATERM_SLOT": "1"}
            tid = "11111111-2222-4333-8444-555555555555"
            ok = run_utp(["message", "--to", "2", "--to-id", tid, "hi"], env)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertEqual(received[-1]["to"], 2)
            self.assertEqual(received[-1]["toId"], tid)
            self.assertEqual(received[-1]["expectedId"], tid)
            bad = run_utp(["message", "--to-id", tid, "--expected-id", "99999999-2222-4333-8444-555555555555", "hi"], env)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("disagrees", bad.stderr)
            bad2 = run_utp(["message", "--to", tid, "--to-id", "99999999-2222-4333-8444-555555555555", "hi"], env)
            self.assertNotEqual(bad2.returncode, 0)
            self.assertIn("conflicting recipient UUIDs", bad2.stderr)
        finally:
            srv.close()

    def test_switch_profile_explicit_target_slot_is_not_overridden_by_live_pane(self):
        received = []
        def handle(req):
            received.append(req)
            return {"ok": True, "would": {"id": "id-2"}}
        srv = MockSocketServer(handle)
        try:
            with tempfile.TemporaryDirectory(prefix="utp-sp-") as tmp:
                fake_tmux = Path(tmp) / "fake-tmux"
                fake_tmux.write_text("#!/bin/sh\nprintf 'ultraterm-matrix-1\\tid-1\\n'\n", encoding="utf-8")
                os.chmod(fake_tmux, 0o700)
                env = {"UTP_SOCKET": str(srv.path), "TMUX_PANE": "%1", "TMUX_BIN": str(fake_tmux)}
                r = run_utp(["switch-profile", "fast", "--slot", "2"], env)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(received[-1]["slot"], 2)
        finally:
            srv.close()

if __name__ == "__main__":
    unittest.main()
