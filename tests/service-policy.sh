#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
export POLICY_ROOT="$ROOT" PYTHONDONTWRITEBYTECODE=1
exec python3 - "$@" <<'PY'
import hashlib
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(os.environ["POLICY_ROOT"])
loader = importlib.machinery.SourceFileLoader("supervisor", str(ROOT / "scripts/station-supervisor"))
spec = importlib.util.spec_from_loader(loader.name, loader)
sup = importlib.util.module_from_spec(spec)
loader.exec_module(sup)


class Fixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="station-policy-", dir="/tmp/opencode")
        self.base = Path(self.temp.name)
        self.runtime = self.base / "run"
        self.runtime.mkdir(mode=0o700)
        self.candidate = self.base / "candidate"
        shutil.copyfile(sys.executable, self.candidate)
        self.candidate.chmod(0o700)
        self.helper = self.base / "readiness"
        self.helper.write_text("#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n")
        self.helper.chmod(0o700)
        self.child = self.base / "child.py"
        self.child.write_text("import time\ntime.sleep(60)\n")
        self.processes = []
        self.invocation = "0123456789abcdef0123456789abcdef"
        self.log = self.base / "events"
        with socket.socket() as free_port:
            free_port.bind(("127.0.0.1", 0))
            self.port = free_port.getsockname()[1]
        self.driver = ROOT / "scripts/station-supervisor"

    def tearDown(self):
        for p in reversed(self.processes):
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait(timeout=2)
            for stream in (p.stdout, p.stderr):
                if stream:
                    stream.close()
        self.temp.cleanup()

    def args(self, mode=None):
        args = ([] if mode is None else [mode]) + [
            "--runtime-dir", str(self.runtime), "--candidate", str(self.candidate),
            "--readiness", str(self.helper), "--helper-timeout", "2",
            "--stop-timeout", "1", "--startup-timeout", "4",
            "--app-port", str(self.port), "--slynk-disabled",
        ]
        return args + ["--", str(self.child)]

    def start(self, mode=None, mainpid=None, extra=()):
        env = dict(os.environ, INVOCATION_ID=self.invocation)
        if mainpid is not None:
            env["MAINPID"] = str(mainpid)
        else:
            env.pop("MAINPID", None)
        args = self.args(mode)
        if "--slynk-enabled" in extra:
            args.remove("--slynk-disabled")
        index = args.index("--")
        args[index:index] = extra
        p = subprocess.Popen([sys.executable, str(self.driver), *args],
                             env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.processes.append(p)
        return p

    def until(self, predicate, timeout=4):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = predicate()
            if result:
                return result
            time.sleep(0.02)
        self.fail("bounded observation expired")

    def ready(self):
        def read():
            try:
                return json.loads((self.runtime / "ready.json").read_text())
            except (FileNotFoundError, json.JSONDecodeError):
                return None
        return self.until(read)

    def observe(self, label, p, expected, timeout=5):
        status = p.wait(timeout=timeout)
        output, error = p.communicate()
        print(json.dumps({"kind": "real-subprocess", "case": label, "wait_status": status,
                          "stdout": output, "stderr": error}), flush=True)
        self.assertEqual(status, expected)
        return output + error


class NormalEntry(Fixture):
    def test_unprivileged_start_with_unrelated_uid(self):
        self.assertNotEqual(os.getuid(), 0, "run with the dedicated unprivileged test account")
        with Path("/proc/1/status").open() as stream:
            uid_line = next(line for line in stream if line.startswith("Uid:"))
        init_uid = int(uid_line.split()[1])
        self.assertNotEqual(init_uid, os.getuid())
        try:
            Path("/proc/1/exe").stat()
            init_exe_denied = False
        except PermissionError:
            init_exe_denied = True
        print(json.dumps({"kind": "real-proc-ownership", "case": "unrelated-init",
                          "station_uid": os.getuid(), "init_uid": init_uid,
                          "init_exe_permission_denied": init_exe_denied}), flush=True)
        p = self.start()
        self.until(lambda: p.poll() is not None or (self.runtime / "ready.json").exists())
        if p.poll() is not None:
            self.observe("normal-entry-premature-exit", p, 0)
        marker = self.ready()
        self.observe("normal-entry-matching-observer", self.start("await-ready", p.pid), 0)
        self.assertEqual(marker["supervisor_pid"], p.pid)
        p.terminate()
        text = self.observe("normal-entry-unprivileged-start-stop", p, 0)
        self.assertIn("event=station.ready", text)
        self.assertFalse(Path(f"/proc/{marker['child_pid']}").exists())

    def test_same_account_hidden_executable_is_ambiguous(self):
        self.assertNotEqual(os.getuid(), 0, "run with the dedicated unprivileged test account")
        hidden_script = self.base / "nondumpable.py"
        hidden_script.write_text(
            "import ctypes,os,pathlib,time\n"
            "libc=ctypes.CDLL(None,use_errno=True)\n"
            "assert libc.prctl(4,0,0,0,0)==0\n"
            f"pathlib.Path({str(self.log)!r}).write_text(str(os.getpid()))\n"
            "time.sleep(60)\n")
        hidden = subprocess.Popen([sys.executable, str(hidden_script)])
        self.processes.append(hidden)
        self.until(self.log.exists)
        with Path(f"/proc/{hidden.pid}/status").open() as stream:
            uids = next(line for line in stream if line.startswith("Uid:")).split()[1:]
        self.assertEqual([int(uid) for uid in uids], [os.getuid()] * 4)
        with self.assertRaises(PermissionError):
            Path(f"/proc/{hidden.pid}/exe").stat()
        text = self.observe("same-account-executable-ambiguity", self.start(), 78)
        self.assertIn("reason=process-identity-unavailable", text)
        self.assertNotIn("event=child.started", text)
        self.assertIsNone(hidden.poll())
        print(json.dumps({"kind": "real-proc-ownership", "case": "nondumpable-station-account",
                          "station_uid": os.getuid(), "process_uid": int(uids[0]),
                          "proc_directory_uid": Path(f"/proc/{hidden.pid}").stat().st_uid}),
              flush=True)


class Retries(Fixture):
    def test_synthetic_window_boundaries(self):
        for age, allowed in ((299, False), (300, True), (301, True)):
            budget = sup.RetryBudget()
            budget.attempts = [0, 0, 0]
            self.assertEqual(budget.propose(age - 10) is not None, allowed)
            print(json.dumps({"kind": "synthetic-clock", "age_at_proposal": age,
                              "allowed": allowed}))
        budget = sup.RetryBudget()
        self.assertEqual([budget.propose(t) for t in (0, 10, 20, 30)],
                         [10, 20, 30, None])
        budget.attempts = [0, 200, 250]
        self.assertEqual(budget.propose(300), 310)
        self.assertEqual(budget.attempts, [200, 250, 310])

    def test_actual_retry_spacing_and_clean_exit(self):
        self.child.write_text(
            "import json,os,time\n"
            f"with open({str(self.log)!r},'a') as f:\n"
            " f.write(json.dumps({'pid':os.getpid(),'time':time.monotonic()})+'\\n')\n")
        started = time.monotonic()
        p = self.start()
        text = self.observe("four-clean-exits-exhaustion", p, 1, timeout=38)
        records = [json.loads(line) for line in self.log.read_text().splitlines()]
        self.assertEqual(len(records), 4)
        gaps = [b["time"] - a["time"] for a, b in zip(records, records[1:])]
        self.assertTrue(all(gap >= 10 for gap in gaps), gaps)
        self.assertLess(time.monotonic() - started, 37)
        self.assertEqual(text.count("event=child.exit status=0"), 4)
        print(json.dumps({"kind": "real-monotonic", "case": "retry-spacing",
                          "launches": records, "gaps": gaps}))
        # A deliberate new invocation receives its own free initial attempt.
        self.child.write_text("import sys\nsys.exit(78)\n")
        self.observe("operator-start-after-intervention", self.start(), 78)

    def test_inherited_ignored_child_signal(self):
        target = self.driver
        self.driver = self.base / "ignored-sigchld.py"
        self.driver.write_text(
            "import os,signal,sys\nsignal.signal(signal.SIGCHLD,signal.SIG_IGN)\n"
            f"os.execv(sys.executable,[sys.executable,{str(target)!r},*sys.argv[1:]])\n")
        self.child.write_text("import sys\nsys.exit(78)\n")
        text = self.observe("inherited-ignored-sigchld-reset-for-owned-reaping", self.start(), 78)
        self.assertIn("event=child.reaped status=78", text)

    def test_real_helper_statuses_with_injected_retry_clock(self):
        for statuses, expected, launches in (
                ([75, 75, 75, 75], 1, 0), ([78], 78, 0), ([3], 1, 0),
                ([0, 78], 78, 1), ([0, 3], 1, 1),
                ([0, 75, 0, 0], 78, 2)):
            with self.subTest(statuses=statuses):
                self.helper.write_text(
                    "#!/usr/bin/env python3\nimport json,pathlib,sys\n"
                    f"p=pathlib.Path({str(self.base / 'counter')!r})\n"
                    "i=int(p.read_text()) if p.exists() else 0\np.write_text(str(i+1))\n"
                    f"s={statuses!r}\nsys.exit(s[min(i,len(s)-1)])\n")
                (self.base / "counter").unlink(missing_ok=True)
                self.child.write_text(
                    f"import pathlib,time,sys\np=pathlib.Path({str(self.log)!r})\n"
                    "i=int(p.read_text()) if p.exists() else 0\np.write_text(str(i+1))\n"
                    "time.sleep(.2)\nsys.exit(78)\n")
                self.log.unlink(missing_ok=True)
                now = [0.]
                def advance(seconds):
                    now[0] += seconds
                    return False
                config = sup.parse_args(self.args())
                old = os.environ.get("INVOCATION_ID")
                os.environ["INVOCATION_ID"] = self.invocation
                try:
                    runner = sup.Supervisor(config, clock=lambda: now[0], retry_wait=advance)
                    actual = runner.run()
                finally:
                    if old is None:
                        os.environ.pop("INVOCATION_ID", None)
                    else:
                        os.environ["INVOCATION_ID"] = old
                self.assertEqual(actual, expected)
                self.assertEqual(int(self.log.read_text()) if self.log.exists() else 0, launches)
                print(json.dumps({"kind": "real-process-synthetic-retry-clock",
                                  "helper_fixture_exit_codes": statuses,
                                  "supervisor_status": actual, "launches": launches}))

    def test_bounded_helper_timeout_and_reaping(self):
        self.helper.write_text(
            "#!/usr/bin/env python3\nimport os,pathlib,time\n"
            f"with pathlib.Path({str(self.log)!r}).open('a') as f: f.write(str(os.getpid())+'\\n')\n"
            "time.sleep(60)\n")
        args = self.args()
        args[args.index("--helper-timeout") + 1] = ".15"
        config = sup.parse_args(args)
        now = [0.]
        def advance(seconds):
            now[0] += seconds
            return False
        old = os.environ.get("INVOCATION_ID")
        os.environ["INVOCATION_ID"] = self.invocation
        try:
            runner = sup.Supervisor(config, clock=lambda: now[0], retry_wait=advance)
            self.assertEqual(runner.run(), 1)
        finally:
            if old is None:
                os.environ.pop("INVOCATION_ID", None)
            else:
                os.environ["INVOCATION_ID"] = old
        pids = [int(line) for line in self.log.read_text().splitlines()]
        self.assertEqual(len(pids), 4)
        self.assertTrue(all(not Path(f"/proc/{pid}").exists() for pid in pids))
        print(json.dumps({"kind": "real-process-synthetic-retry-clock",
                          "case": "four-helper-timeouts-reaped", "helper_pids": pids,
                          "supervisor_status": 1}))


class ConflictsAndStop(Fixture):
    def test_racing_start_and_stop_child(self):
        one, two = self.start(), self.start()
        marker = self.ready()
        winner = one if marker["supervisor_pid"] == one.pid else two
        loser = two if winner is one else one
        self.observe("racing-start-refusal", loser, 78)
        child = marker["child_pid"]
        winner.terminate()
        self.observe("stop-live-child", winner, 0)
        self.assertFalse(Path(f"/proc/{child}").exists())
        self.assertFalse((self.runtime / "ready.json").exists())
        self.child.write_text("import sys\nsys.exit(78)\n")
        self.observe("kernel-released-lock-reuse", self.start(), 78)

    def test_stale_lock_after_supervisor_crash(self):
        self.child.write_text(
            f"import pathlib,os,sys\npathlib.Path({str(self.log)!r}).write_text(str(os.getpid()))\n"
            "sys.exit(1)\n")
        p = self.start()
        self.until(self.log.exists)
        child = int(self.log.read_text())
        self.until(lambda: not Path(f"/proc/{child}").exists())
        # No live child or helper is left before deliberately crashing the owner.
        time.sleep(.15)
        p.kill()
        self.observe("supervisor-crash-in-retry-wait", p, -signal.SIGKILL)
        self.child.write_text("import sys\nsys.exit(78)\n")
        self.observe("stale-lock-after-crash", self.start(), 78)

    def test_stop_during_delay_and_preflight(self):
        self.child.write_text("import sys\nsys.exit(1)\n")
        p = self.start()
        self.until(lambda: not (self.runtime / "ready.json").exists()
                   and (self.runtime / "station.lock").exists())
        time.sleep(.3)
        p.terminate()
        text = self.observe("stop-retry-delay", p, 0)
        self.assertEqual(text.count("event=child.exit"), 1)
        self.helper.write_text(
            "#!/usr/bin/env python3\nimport os,pathlib,time\n"
            f"pathlib.Path({str(self.log)!r}).write_text(str(os.getpid()))\n"
            "time.sleep(60)\n")
        p = self.start()
        self.until(self.log.exists)
        helper = int(self.log.read_text())
        p.terminate()
        self.observe("stop-preflight", p, 0)
        self.assertFalse(Path(f"/proc/{helper}").exists())

    def test_foreign_port_and_legacy_binary_survive(self):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            text = self.observe("foreign-app-port", self.start(
                extra=("--app-port", str(listener.getsockname()[1]))), 78)
            self.assertIn("reason=app-port-unavailable", text)
            self.assertGreaterEqual(listener.fileno(), 0)
        legacy = subprocess.Popen([str(self.candidate), str(self.child)])
        self.processes.append(legacy)
        text = self.observe("legacy-binary-without-lock", self.start(), 78)
        self.assertIn("reason=legacy-station-running", text)
        self.assertIsNone(legacy.poll())
        old = self.candidate
        self.candidate = self.base / "new-candidate"
        shutil.copyfile(old, self.candidate)
        self.candidate.chmod(0o700)
        text = self.observe("preserved-legacy-executable", self.start(
            extra=("--legacy-executable", str(old))), 78)
        self.assertIn("reason=legacy-station-running", text)
        self.assertIsNone(legacy.poll())

    def test_slynk_and_dependency_listener_scope(self):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = str(listener.getsockname()[1])
            self.observe("enabled-slynk-conflict", self.start(
                extra=("--slynk-enabled", "--slynk-port", port)), 78)
            p = self.start(extra=("--slynk-port", port))
            self.ready()
            self.assertIsNone(p.poll())
            p.terminate()
            self.observe("disabled-slynk-or-dependency-port-not-probed", p, 0)
            self.assertGreaterEqual(listener.fileno(), 0)

    def test_marker_and_observer(self):
        p = self.start()
        marker = self.ready()
        self.assertEqual(marker["candidate_digest"],
                         hashlib.sha256(self.candidate.read_bytes()).hexdigest())
        self.observe("matching-ready", self.start("await-ready", p.pid), 0)
        for field, value in (("invocation_id", "stale"), ("child_start", -1),
                             ("candidate_digest", "0" * 64), ("attempt", -1)):
            bad = dict(marker, **{field: value})
            (self.runtime / "ready.json").write_text(json.dumps(bad))
            self.observe("invalid-marker-" + field, self.start("await-ready", p.pid), 1)
        (self.runtime / "ready.json").unlink()
        (self.runtime / "ready.json").symlink_to(self.child)
        self.observe("symlink-marker", self.start("await-ready", p.pid), 1)
        (self.runtime / "ready.json").unlink()
        p.terminate()
        self.observe("stop-after-marker-rejection", p, 0)
        self.observe("dead-supervisor-observer", self.start("await-ready", p.pid), 1)

    def test_postflight_retry_observer_and_slow_readiness(self):
        counter = self.base / "post-count"
        self.helper.write_text(
            "#!/usr/bin/env python3\nimport pathlib,sys,time\n"
            f"p=pathlib.Path({str(counter)!r})\n"
            "if sys.argv[1]=='pre': sys.exit(0)\n"
            "i=int(p.read_text()) if p.exists() else 0\np.write_text(str(i+1))\n"
            "time.sleep(.3)\nsys.exit(75 if i==0 else 0)\n")
        started = time.monotonic()
        p = self.start()
        observer = self.start("await-ready", p.pid, extra=("--startup-timeout", "16"))
        time.sleep(.2)
        self.assertIsNone(observer.poll())
        self.assertFalse((self.runtime / "ready.json").exists())
        self.observe("postflight-retry-then-ready", observer, 0, timeout=16)
        marker = self.ready()
        self.assertEqual(marker["attempt"], 2)
        self.assertGreaterEqual(time.monotonic() - started, 10)
        p.terminate()
        text = self.observe("stop-after-postflight-recovery", p, 0)
        self.assertEqual(text.count("event=child.started"), 2)
        self.assertIn("stage=post status=75", text)
        self.assertFalse(Path(f"/proc/{marker['child_pid']}").exists())

    def test_stop_postflight_and_observer_deadline(self):
        self.helper.write_text(
            "#!/usr/bin/env python3\nimport pathlib,os,sys,time\n"
            "if sys.argv[1]=='post':\n"
            f" pathlib.Path({str(self.log)!r}).write_text(os.environ['STATION_CHILD_PID']+' '+str(os.getpid()))\n"
            " time.sleep(60)\n")
        p = self.start()
        self.until(self.log.exists)
        child, helper = map(int, self.log.read_text().split())
        self.observe("observer-finite-startup-deadline", self.start(
            "await-ready", p.pid, extra=("--startup-timeout", ".15")), 1)
        p.terminate()
        self.observe("stop-postflight", p, 0)
        self.assertFalse(Path(f"/proc/{child}").exists())
        self.assertFalse(Path(f"/proc/{helper}").exists())

    def test_shared_stop_deadline_and_forced_reaping(self):
        installed = self.base / "child-handler-installed"
        self.child.write_text(
            "import pathlib,signal,time\nsignal.signal(signal.SIGTERM,signal.SIG_IGN)\n"
            f"pathlib.Path({str(installed)!r}).write_text('ready')\ntime.sleep(60)\n")
        self.helper.write_text(
            "#!/usr/bin/env python3\nimport pathlib,os,signal,sys,time\n"
            "if sys.argv[1]=='post':\n"
            " signal.signal(signal.SIGTERM,signal.SIG_IGN)\n"
            f" pathlib.Path({str(self.log)!r}).write_text(os.environ['STATION_CHILD_PID']+' '+str(os.getpid()))\n"
            " time.sleep(60)\n")
        p = self.start()
        self.until(self.log.exists)
        self.until(installed.exists)
        child, helper = map(int, self.log.read_text().split())
        started = time.monotonic()
        p.terminate()
        text = self.observe("shared-stop-deadline-kill-and-reap", p, 0)
        elapsed = time.monotonic() - started
        self.assertLess(elapsed, 1.8)
        self.assertIn("event=child.reaped status=-9", text)
        self.assertFalse(Path(f"/proc/{child}").exists())
        self.assertFalse(Path(f"/proc/{helper}").exists())
        print(json.dumps({"kind": "real-monotonic", "case": "shared-stop-deadline",
                          "configured_seconds": 1, "elapsed_seconds": elapsed}))

    def test_cleanup_failure_preserves_failure_and_reaps_child(self):
        p = self.start()
        marker = self.ready()
        (self.runtime / "ready.json").unlink()
        (self.runtime / "ready.json").mkdir(mode=0o700)
        p.terminate()
        self.observe("marker-cleanup-error-still-reaps-child", p, 1)
        self.assertFalse(Path(f"/proc/{marker['child_pid']}").exists())

    def test_final_bind_race_is_terminal(self):
        gate = self.base / "bind-now"
        self.child.write_text(
            "import pathlib,socket,sys,time\n"
            f"pathlib.Path({str(self.log)!r}).write_text('waiting')\n"
            f"gate=pathlib.Path({str(gate)!r})\n"
            "while not gate.exists(): time.sleep(.01)\n"
            "s=socket.socket()\n"
            f"try: s.bind(('127.0.0.1',{self.port}))\n"
            "except OSError: sys.exit(78)\n"
            "sys.exit(2)\n")
        self.helper.write_text(
            "#!/usr/bin/env python3\nimport sys,time\n"
            "if sys.argv[1]=='post': time.sleep(.5)\n")
        p = self.start()
        self.until(self.log.exists)
        with socket.socket() as foreign:
            foreign.bind(("127.0.0.1", self.port))
            foreign.listen()
            gate.write_text("go")
            text = self.observe("bind-conflict-after-preflight", p, 78)
            self.assertIn("event=child.exit status=78", text)
            self.assertNotIn("event=station.retry", text)
            self.assertGreaterEqual(foreign.fileno(), 0)

    def test_stale_prior_invocation_waits_for_current_readiness(self):
        self.helper.write_text("#!/usr/bin/env python3\nimport time\ntime.sleep(.35)\n")
        p = self.start()
        self.until(lambda: (self.runtime / "attempt.json").exists())
        prior = {"invocation_id": "f" * 32}
        (self.runtime / "ready.json").write_text(json.dumps(prior))
        (self.runtime / "ready.json").chmod(0o600)
        self.observe("prior-marker-does-not-complete-or-fail-start",
                     self.start("await-ready", p.pid), 0)
        self.assertEqual(self.ready()["invocation_id"], self.invocation)
        p.terminate()
        self.observe("stop-current-invocation", p, 0)

    def test_marker_requires_live_locked_supervisor(self):
        marker = {"invocation_id": self.invocation, "supervisor_pid": os.getpid(),
                  "supervisor_start": sup.process_identity(os.getpid())["start"],
                  "cgroup": sup.process_identity(os.getpid())["cgroup"], "attempt": 1,
                  "token": "a" * 32,
                  "candidate_digest": hashlib.sha256(self.candidate.read_bytes()).hexdigest()}
        child = subprocess.Popen([str(self.candidate), str(self.child)])
        self.processes.append(child)
        self.until(lambda: sup.process_identity(child.pid))
        (self.runtime / "attempt.json").write_text(json.dumps(marker))
        marker.update(child_pid=child.pid, child_start=sup.process_identity(child.pid)["start"])
        (self.runtime / "ready.json").write_text(json.dumps(marker))
        (self.runtime / "attempt.json").chmod(0o600)
        (self.runtime / "ready.json").chmod(0o600)
        self.observe("matching-looking-marker-without-supervisor-lock",
                     self.start("await-ready", os.getpid()), 1)

    def test_unsafe_lock_and_directory(self):
        (self.runtime / "station.lock").symlink_to(self.child)
        self.observe("symlink-lock", self.start(), 78)
        (self.runtime / "station.lock").unlink()
        self.runtime.chmod(0o755)
        self.observe("nonprivate-runtime", self.start(), 78)

    def test_synthetic_wrong_owner_metadata(self):
        path = self.base / "private-marker"
        path.write_text("{}")
        path.chmod(0o600)
        with path.open() as stream:
            info = os.fstat(stream.fileno())
            fields = list(info)
            fields[4] = os.getuid() + 1
            synthetic = os.stat_result(fields)
            with mock.patch.object(sup.os, "fstat", return_value=synthetic):
                with self.assertRaises(sup.Refusal):
                    sup.checked_file(stream.fileno())
        print(json.dumps({"kind": "synthetic-file-metadata",
                          "case": "wrong-owner-rejected",
                          "limitation": "not a privileged cross-account filesystem observation"}))


print(json.dumps({"provenance": {"command": "sh tests/service-policy.sh " + " ".join(sys.argv[1:]),
      "python": sys.version, "uid": os.getuid(), "utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
      "clock": "time.monotonic unless explicitly labelled synthetic",
      "authorization": "disposable test-owned files, processes, and loopback ports",
      "entrypoint": "subprocess cases use the normal executable entry point; no injected PID enumeration",
      "identity_assumption": "manual and replacement station use this same dedicated UID",
      "fixtures": "generated stdlib child/helper scripts, not station or manager captures",
      "redactions": "none; no command-line or environment scans"}}), flush=True)
selection = sys.argv[1:] or ["all"]
classes = {"normal-entry": NormalEntry, "retries": Retries, "conflicts-and-stop": ConflictsAndStop}
suite = unittest.TestSuite()
for name in (classes if selection == ["all"] else selection):
    suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(classes[name]))
result = unittest.TextTestRunner(verbosity=2).run(suite)
sys.exit(not result.wasSuccessful())
PY
