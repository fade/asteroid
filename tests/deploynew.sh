#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Regression tests for scripts/deploynew.sh against an isolated, test-owned world.
#
# Provenance of what is real and what is simulated:
#   real:      scripts/deploynew.sh and scripts/station-supervisor (unmodified), GNU
#              screen (/usr/bin/screen, private SCREENDIR), ss, /proc, flock, timeout,
#              and systemd-analyze verify of the generated unit.
#   simulated: the service manager (fake systemctl keeping state in a temp dir), root
#              (fake id/install/runuser/hostname; the station account is the invoking
#              user), the station (a copy of the python3 ELF serving a minimal JSON
#              status document), and the readiness helper. None of this is recorded
#              output of the production station or of systemd; it proves the script's
#              control flow and its use of real screen/ss/proc, not compatibility
#              with live systemd or b612.
# No host unit is installed and nothing outside the temporary directory is touched.
# Usage: bash tests/deploynew.sh [scenario ...]   (TMPDIR selects the scratch root)
set -uo pipefail

BASE_PATH=$PATH
DN_REAL_SS=$(command -v ss)
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$ROOT/scripts/deploynew.sh"
SUP="$ROOT/scripts/station-supervisor"
HOST=b612.asteroid.radio
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/dn-regress.XXXXXX")
RESULTS="$SCRATCH/results"; : >"$RESULTS"
WORLDS=()

for t in screen ss python3 flock timeout systemd-analyze; do
  command -v "$t" >/dev/null || { echo "SKIP: required tool missing: $t" >&2; exit 3; }
done

reap() { # world: kill everything the world started (processes with cwd, exe or cmdline under it)
  local w=$1 d p
  [ -d "$w" ] || return 0
  SCREENDIR="$w/screens" screen -wipe >/dev/null 2>&1 || true
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    [ "$p" != "$$" ] || continue
    if [[ $(readlink "$d/cwd" 2>/dev/null) == "$w"* || $(readlink "$d/exe" 2>/dev/null) == "$w"* ||
          $(tr '\0' ' ' <"$d/cmdline" 2>/dev/null || true) == *"$w/"* ]]; then
      kill -KILL "$p" 2>/dev/null || true
    fi
  done
}
cleanup() { [ -z "${DN_KEEP_SCRATCH:-}" ] || { echo "scratch kept: $SCRATCH" >&2; return 0; }; local w; for w in "${WORLDS[@]:-}"; do [ -z "$w" ] || reap "$w"; done; rm -rf -- "$SCRATCH"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

record() { printf '%s\t%s\n' "$1" "$2" >>"$RESULTS"; printf '%s: %s\n' "$1" "$2"; }
check() { local desc=$1; shift; if "$@"; then record PASS "$desc"; else record FAIL "$desc"; fi; }
has() { grep -qF -- "$2" "$1"; }
lacks() { ! grep -qF -- "$2" "$1"; }

# ---- world ---------------------------------------------------------------------
new_world() { # name -> sets W and paths; starts nothing
  W=$(mktemp -d "$SCRATCH/$1.XXXXXX"); WORLDS+=("$W")
  mkdir -p "$W"/{bin,work/template,work/static,state-parent,rel,units,sd,site,screens}
  chmod 0700 "$W/screens"
  STATE="$W/state-parent/state"; WORK="$W/work"; UNITS="$W/units"; REL="$W/rel"; SD="$W/sd"
  ACCT=$(id -un)
  PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
  cp "$(readlink -f "$(command -v python3)")" "$WORK/asteroid"; chmod 0755 "$WORK/asteroid"
  OLD_SHA=$(sha256sum "$WORK/asteroid" | cut -d' ' -f1)
  cp "$WORK/asteroid" "$W/release-asteroid"; printf 'release' >>"$W/release-asteroid"
  REL_SHA=$(sha256sum "$W/release-asteroid" | cut -d' ' -f1)
  printf '#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n' >"$W/ready"; chmod 0755 "$W/ready"
  READY_SHA=$(sha256sum "$W/ready" | cut -d' ' -f1)
  printf 'ASTEROID_DB_NAME="n"\nASTEROID_DB_PASSWORD="synthetic-secret-1"\nASTEROID_DB_USER="u"\nICECAST_ADMIN_PASSWORD="synthetic-icecast-secret"\n' >"$W/station.env"
  chmod 0600 "$W/station.env"
  cat >"$W/site/sitecustomize.py" <<'PY'
import http.server, json, os
if os.environ.get("FAKE_PORT"):
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = json.dumps({"server": "asteroid-radio", "status": "running", "version": "t", "uptime": 5,
                               "listeners": 0, "now-playing": {}, "stream-url": "http://127.0.0.1/s"}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        def log_message(self, *a): pass
    class S(http.server.HTTPServer): allow_reuse_address = True
    S(("127.0.0.1", int(os.environ["FAKE_PORT"])), H).serve_forever()
PY
  cat >"$W/fakesup.py" <<'PY'
import os, signal, subprocess, sys
exe, wd, pidf = sys.argv[1:4]
open(pidf, "w").write(str(os.getpid()))
env = dict(os.environ, PYTHONPATH=os.environ["DN_CHILD_PYTHONPATH"], FAKE_PORT=os.environ["DN_PORT"])
p = subprocess.Popen([exe], cwd=wd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def term(*_):
    p.terminate(); p.wait(); sys.exit(0)
signal.signal(signal.SIGTERM, term)
sys.exit(p.wait() or 1)
PY
  cat >"$W/launch_old.sh" <<EOF
#!/bin/bash
cd "$WORK"
exec env SCREENDIR="$W/screens" PYTHONPATH="$W/site" FAKE_PORT="$PORT" ASTEROID_DB_NAME=n ASTEROID_DB_PASSWORD=synthetic-secret-1 \\
  ASTEROID_DB_USER=u ICECAST_ADMIN_PASSWORD=synthetic-icecast-secret PYTHONUNBUFFERED=1 \\
  /usr/bin/screen -dmS asteroid /bin/bash -c './asteroid; exec /bin/bash'
EOF
  chmod 0755 "$W/launch_old.sh"
  write_fakes
  export DN_W="$W" DN_SD="$SD" DN_UNITS="$UNITS" DN_WORK="$WORK" DN_PORT="$PORT" DN_REAL_SS DN_STATE="$STATE"
  export PATH="$W/bin:$BASE_PATH" SCREENDIR="$W/screens"
}

write_fakes() {
  cat >"$W/bin/hostname" <<EOF
#!/bin/sh
echo $HOST
EOF
  cat >"$W/bin/id" <<'EOF'
#!/bin/sh
if [ "$#" -eq 1 ] && [ "$1" = -u ]; then echo 0; exit 0; fi
exec /usr/bin/id "$@"
EOF
  cat >"$W/bin/install" <<'EOF'
#!/bin/bash
# Drops -o/-g (the test cannot chown to root) and delegates to the real install.
args=()
while [ "$#" -gt 0 ]; do case "$1" in -o|-g) shift 2;; *) args+=("$1"); shift;; esac; done
exec /usr/bin/install "${args[@]}"
EOF
  cat >"$W/bin/runuser" <<'EOF'
#!/bin/bash
[ "$1" = -u ] && shift 2 && [ "${1:-}" = -- ] && shift
exec "$@"
EOF
  cat >"$W/bin/ss" <<'EOF'
#!/bin/bash
# Failure injection: $DN_SD/ss_fail holds a pid; ss fails once that pid is gone.
if [ -s "$DN_SD/ss_fail" ] && ! kill -0 "$(cat "$DN_SD/ss_fail")" 2>/dev/null; then exit 1; fi
exec "$DN_REAL_SS" "$@"
EOF
  cat >"$W/bin/systemd-analyze" <<'EOF'
#!/bin/bash
# Runs a one-shot hook on the post-staging unit verification (used to change the world between
# staging and the final identity check),
# then the real systemd-analyze.
if [[ "$*" == *deploynew-stage* && -x "$DN_SD/analyze_hook" ]]; then h="$DN_SD/analyze_hook"; mv "$h" "$h.done"; "$h.done" >/dev/null 2>&1; fi
exec /usr/bin/systemd-analyze "$@"
EOF
  cat >"$W/bin/systemctl" <<'EOF'
#!/bin/bash
# SIMULATED service manager. Calls are logged to $DN_SD/calls.
echo "$*" >>"$DN_SD/calls"
[ "${1:-}" != --no-pager ] || shift
verb=${1:-}; shift || true
unit=""; for a in "$@"; do case "$a" in -*) ;; *.service|*.target) unit=$a;; esac; done
pidf="$DN_SD/$unit.pid"
alive() { [ -s "$pidf" ] && kill -0 "$(cat "$pidf")" 2>/dev/null; }
case "$verb" in
  is-active)
    case "$unit" in haproxy.service) echo active; exit 0;; esac
    if alive; then echo active; else echo inactive; exit 3; fi;;
  show)
    prop=""; while [ "$#" -gt 0 ]; do [ "$1" = -p ] && prop=$2 && shift; shift; done
    case "$prop" in
      LoadState) echo loaded;; FragmentPath) echo "$DN_UNITS/$unit";;
      ActiveState) alive && echo active || echo inactive;;
      SubState) alive && echo running || echo dead;;
      MainPID) alive && cat "$pidf" || echo 0;; NRestarts) echo 0;; Result) echo success;;
      *) echo;;
    esac;;
  daemon-reload|reset-failed) exit 0;;
  start)
    if [ -e "$DN_SD/fail_start" ]; then rm -f "$DN_SD/fail_start"; exit 1; fi
    if [ -e "$DN_SD/hang_start" ]; then rm -f "$DN_SD/hang_start"; sleep 20; exit 1; fi
    cand=$(sed -n 's/^ExecStart=.*--candidate \([^ ]*\) .*/\1/p' "$DN_UNITS/$unit")
    [ -n "$cand" ] || exit 1
    DN_CHILD_PYTHONPATH="$DN_W/site" setsid python3 "$DN_W/fakesup.py" "$cand" "$DN_WORK" "$pidf" >/dev/null 2>&1 </dev/null &
    for _ in $(seq 50); do alive && exit 0; sleep 0.1; done; exit 1;;
  stop)
    if alive; then kill -TERM "$(cat "$pidf")"; for _ in $(seq 100); do alive || break; sleep 0.1; done; fi
    rm -f "$pidf"; alive && exit 1 || exit 0;;
  enable)
    [ -x "$DN_SD/enable_hook" ] && "$DN_SD/enable_hook"
    [ ! -e "$DN_SD/fail_enable" ] || exit 1
    touch "$DN_SD/enabled.$unit";;
  disable)
    [ ! -e "$DN_SD/fail_disable" ] || exit 1
    rm -f "$DN_SD/enabled.$unit";;
  is-enabled) if [ -e "$DN_SD/enabled.$unit" ]; then echo enabled; else echo disabled; exit 1; fi;;
  *) exit 0;;
esac
EOF
  chmod 0755 "$W"/bin/*
}

start_old() {
  "$W/launch_old.sh" || return 1
  wait_port 15
}
wait_port() { python3 - "$PORT" "$1" <<'PY'
import socket, sys, time
end = time.time() + float(sys.argv[2])
while time.time() < end:
    try:
        socket.create_connection(("127.0.0.1", int(sys.argv[1])), 0.3).close(); sys.exit(0)
    except OSError:
        time.sleep(0.2)
sys.exit(1)
PY
}
port_owner_exe() { # exe of the pid owning the listener, empty if none
  local pid
  pid=$("$DN_REAL_SS" -H -ltnp "sport = :$PORT" | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -n1)
  [ -z "$pid" ] || readlink "/proc/$pid/exe"
}
port_owner_pid() { "$DN_REAL_SS" -H -ltnp "sport = :$PORT" | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -n1; }
phase_of() { sed -n 's/^phase=//p' "$STATE/state" 2>/dev/null; }
state_of() { sed -n "s/^$1=//p" "$STATE/state" 2>/dev/null; }

COMMON=()
set_common() {
  COMMON=(--release-bin "$W/release-asteroid" --release-sha256 "$REL_SHA" --readiness "$W/ready" --readiness-sha256 "$READY_SHA"
    --supervisor "$SUP" --env-file "$W/station.env" --account "$ACCT" --workdir "$WORK" --old-sha256 "$OLD_SHA"
    --app-port "$PORT" --no-slynk --unit-dir "$UNITS" --release-dir "$REL" --state-dir "$STATE" --helper-timeout 2
    --screen-name asteroid "$@")
}
dn() { # label args... ; stdout+stderr to $W/out.label, rc to $RC
  local label=$1; shift
  RC=0; bash "$SCRIPT" "$@" >"$W/out.$label" 2>&1 || RC=$?
}
apply() { local l=$1; shift; set_common "$@"; dn "$l" apply "${COMMON[@]}" --confirm "$HOST"; }
rollback() { local l=$1; shift; dn "$l" rollback --confirm "$HOST" --state-dir "$STATE" "$@"; }

# ---- scenarios ------------------------------------------------------------------
s_help() {
  new_world help
  bash "$SCRIPT" help >"$W/help" 2>&1; local rc=$?
  check "help exits 0" test "$rc" = 0
  check "help: --no-slynk does not claim to disable Slynk" lacks "$W/help" "supervisor runs with Slynk disabled"
  check "help: Slynk option says the executable controls Slynk" has "$W/help" "the station executable still controls"
  check "help: HAProxy is a warning" has "$W/help" "inactive HAProxy gives a"
  check "help: no 'haproxy is active' prerequisite" lacks "$W/help" "that haproxy is active"
  check "help: check is advisory" has "$W/help" "check is advisory"
  check "help: rollback uses saved unit and is repeatable" has "$W/help" "rollback acts only on the saved unit"
  check "help: interruption may need manual rollback" has "$W/help" "An interruption can"
  check "help: no unconditional auto-rollback claim" lacks "$W/help" "Failure after the old"
  check "help: Icecast credential goes through the env file" has "$W/help" "ICECAST_ADMIN_PASSWORD"
}

s_check() {
  new_world check; start_old || { record FAIL "check: old station started"; return; }
  set_common --expect-host "$HOST"
  dn check check "${COMMON[@]}"
  check "check passes against the isolated old station" test "$RC" = 0
  check "check reports a non-promissory result" has "$W/out.check" "Preflight finished. Check any warnings"
  check "check does not claim apply would proceed" lacks "$W/out.check" "apply would proceed"
  check "check leaves the old station running" test -n "$(port_owner_exe)"
  check "check creates no state or unit" test ! -e "$STATE/state" -a -z "$(ls -A "$UNITS")"
  # Derived environment (no --env-file): allowlisted names only, values never printed.
  set_common --expect-host "$HOST"
  local args=() skip=0 a
  for a in "${COMMON[@]}"; do if [ "$skip" = 1 ]; then skip=0; elif [ "$a" = --env-file ]; then skip=1; else args+=("$a"); fi; done
  dn derive check "${args[@]}"
  check "derived env passes" test "$RC" = 0
  check "derived env names include the Icecast admin credential name" has "$W/out.derive" "ICECAST_ADMIN_PASSWORD"
  check "derived env excludes non-allowlisted names" lacks "$W/out.derive" "PYTHONPATH"
  check "no secret value is printed" lacks "$W/out.derive" "synthetic-icecast-secret"
  check "no secret value in the env-file run either" lacks "$W/out.check" "synthetic-secret-1"
}

s_ignores_term() {
  new_world term; start_old || { record FAIL "term: old station started"; return; }
  # Readiness helper that ignores SIGTERM and spawns a child that also does.
  cat >"$W/ready" <<EOF
#!/bin/bash
trap '' TERM
echo \$\$ >"$W/ready.pid"
sleep 300 &
echo \$! >"$W/ready.child"
wait
EOF
  chmod 0755 "$W/ready"; READY_SHA=$(sha256sum "$W/ready" | cut -d' ' -f1)
  set_common --expect-host "$HOST"
  local t0=$SECONDS
  dn term check "${COMMON[@]}"
  local dt=$((SECONDS - t0))
  check "check fails when the helper ignores SIGTERM" test "$RC" != 0
  check "wait is bounded by timeout plus kill grace (took ${dt}s, limit 2+5)" test "$dt" -le 12
  check "failure message names the timeout" has "$W/out.term" "failed or timed out"
  check "helper process is gone" bash -c '! kill -0 "$(cat "$1")" 2>/dev/null' _ "$W/ready.pid"
  check "helper child is gone" bash -c '! kill -0 "$(cat "$1")" 2>/dev/null' _ "$W/ready.child"
}

s_cutover_and_rollback() {
  new_world cut; start_old || { record FAIL "cut: old station started"; return; }
  local old_pid; old_pid=$(port_owner_pid)
  apply a1
  check "apply succeeds" test "$RC" = 0
  check "phase complete" test "$(phase_of)" = complete
  check "new station owns the port" test "$(port_owner_exe)" = "$REL/${REL_SHA:0:12}/asteroid"
  check "old process is gone" bash -c '! kill -0 "$1" 2>/dev/null' _ "$old_pid"
  check "state dir is 0700" test "$(stat -c %a "$STATE")" = 700
  check "private environ is 0600" test "$(stat -c %a "$STATE/old-environ")" = 600
  check "preserved binary kept in state dir" test "$(sha256sum "$STATE/old-asteroid" | cut -d' ' -f1)" = "$OLD_SHA"
  check "state records identity of the process and screen" test -n "$(state_of old_start)" -a -n "$(state_of screen_start)"
  check "no secret in apply output" lacks "$W/out.a1" "synthetic-secret-1"
  rollback r1
  check "rollback succeeds" test "$RC" = 0
  check "old station restored with original executable" test "$(port_owner_exe)" = "$WORK/asteroid"
  check "phase rolled-back" test "$(phase_of)" = rolled-back
  check "unit stopped" test ! -s "$SD/asteroid-station.service.pid"
  local pid1; pid1=$(port_owner_pid)
  rollback r2
  check "second rollback is idempotent" test "$RC" = 0
  check "second rollback did not launch another station" test "$(port_owner_pid)" = "$pid1"
  check "second rollback reports the verified owner" has "$W/out.r2" "already owns port"
  check "exactly one screen session" test "$(SCREENDIR="$W/screens" screen -ls 2>/dev/null | grep -c '\.asteroid')" = 1
  # Retry after rollback.
  apply a2
  check "apply after rollback succeeds" test "$RC" = 0
  check "new station owns the port again" test "$(port_owner_exe)" = "$REL/${REL_SHA:0:12}/asteroid"
}

s_custom_unit() {
  new_world unit; start_old || { record FAIL "unit: old station started"; return; }
  apply a --unit-name custom-station.service
  check "apply with a custom unit succeeds" test "$RC" = 0
  check "custom unit file installed" test -f "$UNITS/custom-station.service"
  check "state saves the unit" test "$(state_of unit)" = custom-station.service
  : >"$SD/calls"
  rollback bad --unit-name other.service
  check "rollback refuses a conflicting --unit-name" test "$RC" != 0
  check "conflict message names the saved value" has "$W/out.bad" "custom-station.service"
  check "refusal made no service-manager call" test ! -s "$SD/calls"
  rollback r
  check "rollback without --unit-name succeeds" test "$RC" = 0
  check "rollback stopped the saved unit" grep -q '^stop custom-station.service' "$SD/calls"
  check "rollback never touched the default unit" bash -c '! grep -q asteroid-station.service "$1"' _ "$SD/calls"
  check "old station restored" test "$(port_owner_exe)" = "$WORK/asteroid"
}

s_saved_binary() {
  new_world bin; start_old || { record FAIL "bin: old station started"; return; }
  apply a
  check "apply succeeds" test "$RC" = 0
  # Original executable replaced by a different file; rollback must use the preserved copy.
  printf 'not the original\n' >"$WORK/asteroid.new"; chmod 0755 "$WORK/asteroid.new"; mv -f "$WORK/asteroid.new" "$WORK/asteroid"
  rollback r
  local fb="$REL/rollback-${OLD_SHA:0:12}/asteroid"
  check "rollback succeeds with the original replaced" test "$RC" = 0
  check "fallback is warned about" has "$W/out.r" "using the preserved copy"
  check "station runs from the account-readable fallback" test "$(port_owner_exe)" = "$fb"
  check "fallback digest equals the saved digest" test "$(sha256sum "$fb" | cut -d' ' -f1)" = "$OLD_SHA"
  check "fallback is world-executable in a traversable directory" test "$(stat -c %a "$fb")" = 755 -a "$(stat -c %a "$(dirname "$fb")")" = 755
  check "environment stays private in the 0700 state dir" test "$(stat -c %a "$STATE/old-environ")" = 600 -a "$(stat -c %a "$STATE")" = 700
  check "fallback tree holds no environment file" test -z "$(find "$REL" -name '*environ*' -o -name '*.env')"
  check "preserved copy in the state dir untouched" test "$(sha256sum "$STATE/old-asteroid" | cut -d' ' -f1)" = "$OLD_SHA"
  rollback r2
  check "repeat rollback verifies the fallback launch" test "$RC" = 0
  # Original deleted entirely.
  rm -f "$WORK/asteroid"
  reap_station
  rollback r3
  check "rollback with the original missing uses the fallback" test "$RC" = 0 -a "$(port_owner_exe)" = "$fb"
}
reap_station() { # stop whatever owns the port (the test's own process) and the unit
  local pid; pid=$(port_owner_pid); [ -z "$pid" ] || { SCREENDIR="$W/screens" screen -S asteroid -X quit >/dev/null 2>&1 || true; kill "$pid" 2>/dev/null || true; sleep 1; }
}

s_replacement() {
  new_world repl; start_old || { record FAIL "repl: old station started"; return; }
  local old_pid; old_pid=$(port_owner_pid)
  cat >"$SD/analyze_hook" <<EOF
#!/bin/bash
# Replace the old station (same executable, same account) after staging recorded its identity.
SCREENDIR="$W/screens" screen -S asteroid -X quit
for i in \$(seq 50); do kill -0 $old_pid 2>/dev/null || break; sleep 0.2; done
"$W/launch_old.sh"
for i in \$(seq 50); do "$DN_REAL_SS" -H -ltn "sport = :$PORT" | grep -q . && break; sleep 0.2; done
EOF
  chmod 0755 "$SD/analyze_hook"
  apply a
  local new_pid; new_pid=$(port_owner_pid)
  check "apply refuses when the process was replaced after staging" test "$RC" != 0
  check "message says it changed since staging" has "$W/out.a" "changed since staging"
  check "replacement station was not stopped" test -n "$new_pid" -a "$new_pid" != "$old_pid" -a "$(port_owner_exe)" = "$WORK/asteroid"
  check "phase stays staged" test "$(phase_of)" = staged
  check "unit was never started" test ! -e "$SD/asteroid-station.service.pid"
  # A normal retry now succeeds (idempotent after refusal).
  apply a2
  check "retry after the refusal succeeds" test "$RC" = 0 -a "$(port_owner_exe)" = "$REL/${REL_SHA:0:12}/asteroid"
}

s_retry_and_interruption() {
  new_world retry; start_old || { record FAIL "retry: old station started"; return; }
  : >"$SD/fail_start"
  apply a --no-auto-rollback
  check "failed start with --no-auto-rollback fails" test "$RC" != 0
  check "phase needs-operator" test "$(phase_of)" = needs-operator
  check "message names manual rollback" has "$W/out.a" "auto rollback disabled"
  apply b
  check "apply refuses an unfinished run" test "$RC" != 0
  check "refusal names the unfinished phase" has "$W/out.b" "unfinished previous run"
  rollback r1
  check "rollback restores the old station" test "$RC" = 0 -a "$(port_owner_exe)" = "$WORK/asteroid"
  local p1; p1=$(port_owner_pid)
  rollback r2
  check "interrupted/repeated rollback is idempotent" test "$RC" = 0 -a "$(port_owner_pid)" = "$p1"
  # Automatic rollback after a failed start.
  : >"$SD/fail_start"
  apply c
  check "failed start with auto-rollback exits non-zero" test "$RC" != 0
  check "auto-rollback restored the old station" test "$(phase_of)" = rolled-back -a "$(port_owner_exe)" = "$WORK/asteroid"
  apply d
  check "retry after auto-rollback completes" test "$RC" = 0 -a "$(phase_of)" = complete
  # Interrupted apply: SIGKILL the script while it waits for the new station, then roll back.
  rollback r3
  : >"$SD/hang_start"
  set_common
  setsid bash "$SCRIPT" apply "${COMMON[@]}" --confirm "$HOST" >"$W/out.int" 2>&1 </dev/null &
  local ipid=$!
  for _ in $(seq 150); do [ "$(phase_of)" = starting-new ] && break; sleep 0.2; done
  kill -KILL -- "-$ipid" 2>/dev/null || true
  wait "$ipid" 2>/dev/null || true
  local ph; ph=$(phase_of)
  rollback r4
  check "rollback after a killed apply (phase was $ph) succeeds" test "$RC" = 0 -a "$(port_owner_exe)" = "$WORK/asteroid"
}

s_port_ownership() {
  new_world own; start_old || { record FAIL "own: old station started"; return; }
  apply a --no-auto-rollback
  check "apply succeeds" test "$RC" = 0
  # Stop the unit, then let an unrelated process take the application port.
  "$W/bin/systemctl" stop asteroid-station.service
  sleep 0.5
  python3 -c '
import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(120)' "$PORT" &
  local imp=$!
  sleep 0.5
  rollback r
  check "rollback refuses while another process owns the port" test "$RC" != 0
  check "phase needs-operator" test "$(phase_of)" = needs-operator
  check "no old station was launched" test "$(port_owner_pid)" = "$imp" -a "$(SCREENDIR="$W/screens" screen -ls 2>/dev/null | grep -c '\.asteroid')" = 0
  kill "$imp" 2>/dev/null || true; wait "$imp" 2>/dev/null || true
  sleep 0.5
  rollback r2
  check "rollback succeeds once the port is free" test "$RC" = 0 -a "$(port_owner_exe)" = "$WORK/asteroid"
  # A look-alike: a different executable (python3 itself) holds the port while no verified old station exists.
  reap_station; sleep 1
  python3 -c '
import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(120)' "$PORT" &
  imp=$!
  sleep 0.5
  rollback r3
  check "an unverified listener is never accepted as the restored station" test "$RC" != 0
  kill "$imp" 2>/dev/null || true; wait "$imp" 2>/dev/null || true
}

s_ss_failure() {
  new_world ss; start_old || { record FAIL "ss: old station started"; return; }
  local old_pid; old_pid=$(port_owner_pid)
  echo "$old_pid" >"$SD/ss_fail"
  apply a
  check "apply fails when the port cannot be inspected after the stop" test "$RC" != 0
  check "failure names the inspection problem" has "$W/out.a" "cannot inspect port"
  check "port is not treated as free" lacks "$W/out.a" "port $PORT is free"
  check "rollback fails closed while ss is broken" test "$(phase_of)" = needs-operator
  check "no second station was launched" test -z "$(port_owner_exe)" -a "$(SCREENDIR="$W/screens" screen -ls 2>/dev/null | grep -c '\.asteroid')" = 0
  rollback r1
  check "manual rollback also refuses with ss broken" test "$RC" != 0
  rm -f "$SD/ss_fail"
  rollback r2
  check "rollback succeeds once ss works" test "$RC" = 0 -a "$(port_owner_exe)" = "$WORK/asteroid"
}

s_boot_enable() {
  # (a) enable succeeds but the state write fails and the revert works.
  new_world en1; start_old || { record FAIL "en1: old station started"; return; }
  cat >"$SD/enable_hook" <<EOF
#!/bin/bash
chmod 0500 "$STATE"
EOF
  chmod 0755 "$SD/enable_hook"
  apply a --enable
  chmod 0700 "$STATE"
  check "state-write failure after enable is reported" test "$RC" != 0
  check "enablement reverted, boot state reported as not enabled" has "$W/out.a" "is NOT enabled for boot"
  check "manager shows the unit not enabled" test ! -e "$SD/enabled.asteroid-station.service"
  check "verified station left running" test "$(port_owner_exe)" = "$REL/${REL_SHA:0:12}/asteroid"
  check "diagnostic no longer says only 'not enabled' for a recording failure" has "$W/out.a" "state file could not be updated"
  reap_world_services
  # (b) enable succeeds, state write fails, revert fails.
  new_world en2; start_old || { record FAIL "en2: old station started"; return; }
  cat >"$SD/enable_hook" <<EOF
#!/bin/bash
chmod 0500 "$STATE"
touch "$SD/fail_disable"
EOF
  chmod 0755 "$SD/enable_hook"
  apply a --enable
  chmod 0700 "$STATE"
  check "unrecorded enablement is reported as enabled" has "$W/out.a" "IS enabled for boot"
  check "operator is told how to disable it" has "$W/out.a" "systemctl disable asteroid-station.service"
  check "manager shows the unit enabled" test -e "$SD/enabled.asteroid-station.service"
  # (c) already enabled before the run: not claimed, not disabled by rollback.
  new_world en3; start_old || { record FAIL "en3: old station started"; return; }
  touch "$SD/enabled.asteroid-station.service"
  apply a --enable
  check "apply with a pre-enabled unit succeeds" test "$RC" = 0
  check "pre-existing enablement is reported as such" has "$W/out.a" "already enabled for boot before this run"
  check "script does not claim provenance" test "$(state_of enabled_by_script)" = 0
  : >"$SD/calls"
  rollback r
  check "rollback succeeds" test "$RC" = 0
  check "rollback leaves the pre-existing enablement" test -e "$SD/enabled.asteroid-station.service"
  check "rollback made no disable call" bash -c '! grep -q "^disable" "$1"' _ "$SD/calls"
  # (d) normal enable: recorded, undone on rollback.
  new_world en4; start_old || { record FAIL "en4: old station started"; return; }
  apply a --enable
  check "normal --enable records provenance" test "$RC" = 0 -a "$(state_of enabled_by_script)" = 1
  rollback r
  check "rollback disables what the run enabled" test "$RC" = 0 -a ! -e "$SD/enabled.asteroid-station.service"
}
reap_world_services() { reap "$W"; }

s_state_dir() {
  new_world sd; start_old || { record FAIL "sd: old station started"; return; }
  mkdir -p "$STATE"; chmod 0755 "$STATE"
  apply a
  check "a loose state directory is refused" test "$RC" != 0
  check "refusal explains the requirement" has "$W/out.a" "mode 0700"
  check "old station untouched" test "$(port_owner_exe)" = "$WORK/asteroid"
  chmod 0700 "$STATE"
}

ALL=(help check ignores_term cutover_and_rollback custom_unit saved_binary replacement retry_and_interruption port_ownership ss_failure boot_enable state_dir)
if [ "$#" -gt 0 ]; then ALL=("$@"); fi
for s in "${ALL[@]}"; do
  echo "== $s"
  PATH=$BASE_PATH
  ( "s_$s" ) || record FAIL "scenario $s aborted"
  for w in "$SCRATCH"/*/; do reap "${w%/}"; done 2>/dev/null
done
echo
pass=$(grep -c '^PASS' "$RESULTS" || true); fail=$(grep -c '^FAIL' "$RESULTS" || true)
echo "deploynew regression: $pass passed, $fail failed"
[ "$fail" = 0 ]
