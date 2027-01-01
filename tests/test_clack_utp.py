"""End-to-end integration tests for the native Clack UTP CLI binary."""

import hashlib
import io
import json
import os
import platform
import shutil
import socket
import stat
import subprocess
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.environ.get("UTP_BIN", str(ROOT / "dist" / "utp")))


def plat_tag():
    sysname = platform.system().lower()
    os_part = "macos" if sysname == "darwin" else "linux" if sysname == "linux" else "unknown"
    mach = platform.machine().lower()
    arch_part = "arm64" if mach in ("arm64", "aarch64") else "x86_64" if mach in ("x86_64", "amd64") else mach
    return f"{os_part}-{arch_part}"


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class MockSocketServer:
    def __init__(self, handler):
        self.tmpdir = tempfile.TemporaryDirectory(prefix="utp-sock-")
        self.path = Path(self.tmpdir.name) / "utp.sock"
        self.handler = handler
        self.received = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(str(self.path))
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.stop_event = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                buf = b""
                while b"\n" not in buf:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                if not buf:
                    continue
                req = json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
                self.received.append(req)
                raw = self.handler(req)
                if raw is None:
                    continue
                if isinstance(raw, bytes):
                    conn.sendall(raw)
                else:
                    conn.sendall((json.dumps(raw) + "\n").encode("utf-8"))

    def close(self):
        self.stop_event.set()
        self.thread.join(timeout=2)
        self.sock.close()
        self.tmpdir.cleanup()


def run_utp(args, env_extra=None, bin_path=None):
    env = os.environ.copy()
    env["UTP_NO_UPDATE_CHECK"] = "1"
    env.pop("TMUX_PANE", None)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [str(bin_path or BIN), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )


class ClackUtpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not BIN.is_file():
            raise unittest.SkipTest(f"compiled binary not found at {BIN}")

    def test_version_and_help(self):
        r = run_utp(["--version"])
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout.strip(), "utp 3.0.6")

        r2 = run_utp(["version"])
        self.assertEqual(r2.returncode, 0)
        self.assertEqual(r2.stdout.strip(), "3.0.6")

        rh = run_utp(["--help"])
        self.assertEqual(rh.returncode, 0)
        self.assertIn("UltraTerm Protocol CLI (3.0.6)", rh.stdout)

    def test_savings_deprecated(self):
        r = run_utp(["savings"])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("UltraCompact savings were removed", r.stderr)

    def test_core_commands_over_socket(self):
        def handle(req):
            cmd = req["cmd"]
            if cmd == "diagnose":
                return {"ok": True, "wireVersion": 2}
            if cmd == "list":
                return {
                    "ok": True,
                    "sessions": [
                        {"slot": 2, "title": "Two", "harnessId": "", "launchProfile": "", "id": "id-2"},
                        {"slot": 1, "title": "One", "harnessId": "shell", "launchProfile": "std", "id": "id-1"},
                    ],
                }
            if cmd == "inspect":
                return {"ok": True, "text": f"lines={req['lines']} raw={req['raw']}"}
            if cmd == "refit":
                return {"ok": True, "refit": {"terminals": [{"slot": 1, "id": "id-1"}]}}
            if cmd == "send":
                return {"ok": True}
            if cmd == "open":
                if not req["confirm"]:
                    return {"ok": True, "would": {"slot": 3, "title": "Work"}}
                return {"ok": True, "session": {"slot": 3, "id": "id-3"}}
            if cmd == "close":
                if not req["confirm"]:
                    return {"ok": True, "would": {"slot": req["slot"], "id": "id-2"}}
                return {"ok": True, "closed": {"slot": req["slot"], "id": req["expectedId"]}}
            if cmd == "profile.switch":
                if not req["confirm"]:
                    return {"ok": True, "would": {"id": "id-2"}}
                return {"ok": True, "session": {"slot": req["slot"], "id": "id-2b"}}
            if cmd == "register.manager":
                return {"ok": True, "managerSlot": req["to"], "from": req["from"]}
            if cmd == "message":
                if req.get("noticeOnly"):
                    return {"ok": True}
                return {"ok": True, "recorded": True, "receiptId": req["receiptId"]}
            if cmd == "task.done":
                return {"ok": True, "recorded": True, "receiptId": req["receiptId"]}
            if cmd == "message.receipt":
                return {"ok": True, "waitSupported": True, "waitSatisfied": True, "recorded": True, "deliveryState": "recorded"}
            return {"ok": False, "error": f"unexpected {cmd}"}

        srv = MockSocketServer(handle)
        try:
            env = {"UTP_SOCKET": str(srv.path), "ULTRATERM_SLOT": "1"}

            d = run_utp(["diagnose"], env)
            self.assertEqual(d.returncode, 0)
            self.assertEqual(json.loads(d.stdout)["wireVersion"], 2)

            ls = run_utp(["list"], env)
            self.assertEqual(ls.returncode, 0)
            lines = ls.stdout.strip().splitlines()
            self.assertEqual(lines[0], "1\tOne\tshell\tstd\tid-1")
            self.assertEqual(lines[1], "2\tTwo\tshell\t-\tid-2")

            ins = run_utp(["inspect", "--slot", "2", "--id", "id-2", "--lines", "10", "--raw", "--no-uc"], env)
            self.assertEqual(ins.returncode, 0)
            self.assertEqual(ins.stdout.strip(), "lines=10 raw=True")
            self.assertEqual(srv.received[-1]["id"], "id-2")
            self.assertNotIn("slot", srv.received[-1])

            rf = run_utp(["refit", "--slot", "1"], env)
            self.assertEqual(rf.returncode, 0)
            self.assertIn("refit requested\tslot 1\tid-1", rf.stdout)

            sd = run_utp(["send", "--slot", "1", "--no-enter", "--", "-flag"], env)
            self.assertEqual(sd.returncode, 0)
            self.assertEqual(srv.received[-1]["text"], "-flag")
            self.assertFalse(srv.received[-1]["enter"])

            op_dry = run_utp(["open", "--harness", "h", "--profile", "p"], env)
            self.assertEqual(op_dry.returncode, 0)
            self.assertIn("Dry run only", op_dry.stdout)

            op = run_utp(["open", "--harness", "h", "--profile", "p", "--confirm"], env)
            self.assertEqual(op.returncode, 0)
            self.assertEqual(op.stdout.strip(), "opened slot 3\tid-3")

            cl_bad = run_utp(["close", "--slot", "2", "--confirm"], env)
            self.assertNotEqual(cl_bad.returncode, 0)
            cl = run_utp(["close", "--slot", "2", "--expected-id", "id-2", "--confirm"], env)
            self.assertEqual(cl.returncode, 0)
            self.assertEqual(cl.stdout.strip(), "closed slot 2\tid-2")

            sp = run_utp(["switch-profile", "fast", "--slot", "2", "--expected-id", "id-2", "--confirm"], env)
            self.assertEqual(sp.returncode, 0)
            self.assertIn("switched slot 2 to fast\tid-2b", sp.stdout)

            rm = run_utp(["register-manager", "--from", "2", "--from-id", "id-2", "--slot", "1", "--expected-id", "id-1"], env)
            self.assertEqual(rm.returncode, 0)
            self.assertIn("manager slot 1 registered for worker slot 2", rm.stdout)

            msg = run_utp(["message", "--to", "2", "--expected-id", "id-2", "hello"], env)
            self.assertEqual(msg.returncode, 0)
            self.assertIn("receiptId=", msg.stderr)
            self.assertTrue(json.loads(msg.stdout)["recorded"])

            notice = run_utp(["message", "--to", "2", "--notice-only", "banner"], env)
            self.assertEqual(notice.returncode, 0)
            self.assertNotIn("receiptId=", notice.stderr)

            td_bad = run_utp(["task-done", "--from-id", "id-2", "--to", "1", "--summary", "done"], env)
            self.assertNotEqual(td_bad.returncode, 0)
            td = run_utp(["task-done", "--from-id", "id-2", "--to", "1", "--expected-id", "id-1", "--summary", "done"], env)
            self.assertEqual(td.returncode, 0)
            self.assertIn("receiptId=", td.stderr)

            rc = run_utp(["receipt", "abc", "--wait", "2"], env)
            self.assertEqual(rc.returncode, 0)
        finally:
            srv.close()

    def test_profiles_visibility_and_dials(self):
        def handle(req):
            cmd = req["cmd"]
            if cmd == "profiles.visibility":
                if req["action"] == "list":
                    return {"ok": True, "hidden": [{"harnessId": "h1", "profileId": "p1"}]}
                return {"ok": True, "confirmed": req["confirm"], "would": {"change": True}, "changed": True}
            if cmd == "provider.dials":
                if req["action"] == "list":
                    return {
                        "ok": True,
                        "catalog": {
                            "revision": 7,
                            "dials": [{"id": "d1", "name": "Dial 1", "enabled": False, "order": 1, "kind": "builtin"}, {"id": "d2", "name": "Dial 2", "enabled": True, "order": 2, "kind": "local-counter"}],
                        },
                    }
                return {"ok": False, "error": "revision conflict detected"}
            return {"ok": False, "error": "unexpected"}

        srv = MockSocketServer(handle)
        try:
            env = {"UTP_SOCKET": str(srv.path)}
            h = run_utp(["profiles", "hidden"], env)
            self.assertEqual(h.returncode, 0)
            self.assertEqual(h.stdout.strip(), "h1/p1")

            bad = run_utp(["profiles", "hide", "BAD/ID"], env)
            self.assertNotEqual(bad.returncode, 0)

            hd = run_utp(["profiles", "hide", "h1/p1"], env)
            self.assertEqual(hd.returncode, 0)
            self.assertIn("would hide h1/p1", hd.stdout)

            dl = run_utp(["dials", "list"], env)
            self.assertEqual(dl.returncode, 0)
            self.assertEqual(dl.stdout.strip().splitlines()[0], "d1\tdisabled\tbuiltin\t1\tDial 1")
            self.assertEqual(dl.stdout.strip().splitlines()[1], "d2\tenabled\tlocal-counter\t2\tDial 2")

            dr = run_utp(["dials", "enable", "d1", "--confirm"], env)
            self.assertNotEqual(dr.returncode, 0)
            self.assertIn("DialRevisionConflictError", dr.stderr)
        finally:
            srv.close()

    def test_transport_errors_and_receipt_known(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = run_utp(["list"], {"UTP_SOCKET": str(Path(tmp) / "missing.sock")})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("control socket not found", r.stderr)

        def trunc(req):
            return b'{"ok":true'

        srv = MockSocketServer(trunc)
        try:
            r = run_utp(["send", "--slot", "1", "hi"], {"UTP_SOCKET": str(srv.path)})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("truncated reply", r.stderr)
            self.assertIn("mutation outcome unknown", r.stderr)
        finally:
            srv.close()

        def refuse_no_receipt(req):
            return {"ok": False, "error": "no live host", "receiptKnown": False}

        srv2 = MockSocketServer(refuse_no_receipt)
        try:
            r = run_utp(["message", "--from", "1", "--to", "2", "--expected-id", "id-2", "hi"], {"UTP_SOCKET": str(srv2.path)})
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn("receiptId=", r.stderr)
            self.assertIn("nothing was queued", r.stderr)
        finally:
            srv2.close()

    def test_handoff_packet_validation(self):
        with tempfile.TemporaryDirectory(prefix="utp-pkt-") as tmp:
            pkt = Path(tmp) / "packet.md"
            pkt.write_text("# Goal\nTest\n", encoding="utf-8")
            os.chmod(pkt, 0o644)
            r = run_utp(["handoff", "--new-slot", "--harness", "h", "--profile", "p", "--packet", str(pkt), "--manager-slot", "1"])
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("chmod 600", r.stderr)

            os.chmod(pkt, 0o600)
            r2 = run_utp(["handoff", "--new-slot", "--harness", "h", "--profile", "p", "--packet", str(pkt), "--manager-slot", "1", "--confirm"])
            self.assertNotEqual(r2.returncode, 0)
            self.assertIn("--user-authorized", r2.stderr)

    def test_report_and_redact_hooks(self):
        with tempfile.TemporaryDirectory(prefix="utp-hook-") as tmp:
            hook_dir = Path(tmp) / "priv"
            hook_dir.mkdir(mode=0o700)
            out_file = Path(tmp) / "payload.json"
            hook = hook_dir / "report-hook"
            hook.write_text(f"#!/bin/sh\ncat > '{out_file}'\n", encoding="utf-8")
            os.chmod(hook, 0o700)
            env = {"UTP_REPORT_HOOK": str(hook)}

            r = run_utp(["report", "--route", "main", "--project", "demo", "--new", "Added summary view", "--user-authorized"], env)
            self.assertEqual(r.returncode, 0, r.stderr)
            data = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(data["new"], ["Added summary view"])

            noise = run_utp(["report", "--route", "main", "--project", "demo", "--new", "All tests passed", "--user-authorized"], env)
            self.assertNotEqual(noise.returncode, 0)
            self.assertIn("technical workflow noise", noise.stderr)

            secret = run_utp(["report", "--route", "main", "--project", "demo", "--new", "password=hunter2", "--user-authorized"], env)
            self.assertNotEqual(secret.returncode, 0)
            self.assertIn("protected value", secret.stderr)

            rd = run_utp(["redact", "--route", "main", "--project", "demo", "--message-id", "5", "--message-id", "2", "--reason", "outdated", "--user-authorized"], env)
            self.assertEqual(rd.returncode, 0, rd.stderr)
            rdata = json.loads(out_file.read_text(encoding="utf-8"))
            self.assertEqual(rdata["message_ids"], [2, 5])

            os.chmod(hook_dir, 0o755)
            bad_dir = run_utp(["report", "--route", "main", "--project", "demo", "--new", "Added view", "--user-authorized"], env)
            self.assertNotEqual(bad_dir.returncode, 0)
            self.assertIn("chmod 700", bad_dir.stderr)

    def test_update_contract_check_swap_tamper_rollback_and_cleanup(self):
        with tempfile.TemporaryDirectory(prefix="utp-upd-") as tmp:
            t = Path(tmp)
            cache = t / "cache"
            target = t / "bin" / "utp"
            target.parent.mkdir(parents=True)
            shutil.copy2(BIN, target)
            os.chmod(target, 0o755)

            # Build a fake v3.1.0 release archive
            new_ver = "3.1.0"
            plat = plat_tag()
            arch_name = f"utp-{new_ver}-{plat}.tar.gz"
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
                "tag_name": f"v{new_ver}",
                "draft": False,
                "prerelease": False,
                "body": "Faster socket handling\nImproved diagnostics\n",
            }), encoding="utf-8")

            env = {
                "XDG_CACHE_HOME": str(cache),
                "UTP_CLIENT_PATH": str(target),
                "UTP_UPDATE_API": f"file://{api_file}",
                "UTP_RELEASE_BASE": f"file://{rel_dir}",
            }

            chk = run_utp(["update", "--check"], env, bin_path=target)
            self.assertEqual(chk.returncode, 10, chk.stderr)
            self.assertIn("3.0.6 → 3.1.0", chk.stdout)

            # Tampered archive must be refused
            saved_bytes = arch_path.read_bytes()
            arch_path.write_bytes(saved_bytes + b"tampered")
            bad = run_utp(["update"], env, bin_path=target)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("checksum mismatch", bad.stderr)
            self.assertEqual(run_utp(["--version"], env, bin_path=target).stdout.strip(), "utp 3.0.6")

            # Restore valid archive and install
            arch_path.write_bytes(saved_bytes)
            ok = run_utp(["update"], env, bin_path=target)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertTrue(Path(str(target) + ".previous").is_file())
            self.assertEqual(subprocess.run([str(target), "--version"], capture_output=True, text=True).stdout.strip(), "utp 3.1.0")

            # Rollback from original binary restores 3.0.6 and skips 3.0.6
            rb = run_utp(["update", "--rollback"], env, bin_path=BIN)
            self.assertEqual(rb.returncode, 0, rb.stderr)
            self.assertEqual(run_utp(["--version"], env, bin_path=target).stdout.strip(), "utp 3.0.6")

            # Auto on/off/checks state management
            self.assertEqual(run_utp(["update", "--auto", "on"], env, bin_path=target).returncode, 0)
            self.assertIn("on", run_utp(["update", "--auto", "status"], env, bin_path=target).stdout)
            self.assertEqual(run_utp(["update", "--checks", "off"], env, bin_path=target).returncode, 0)
            self.assertEqual(run_utp(["update", "--auto", "off"], env, bin_path=target).returncode, 0)
            state = json.loads((cache / "utp" / "update.json").read_text(encoding="utf-8"))
            self.assertFalse(state["auto"])
            self.assertFalse(state["checks"])

            # Managed UltraTerm path refuses self-update
            managed_env = dict(env, UTP_CLIENT_PATH="/fake/.ultraterm/bin/utp")
            mg = run_utp(["update"], managed_env, bin_path=target)
            self.assertNotEqual(mg.returncode, 0)
            self.assertIn("managed by UltraTerm", mg.stderr)


if __name__ == "__main__":
    unittest.main()
