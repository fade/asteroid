#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# deploynew.sh - move the production Asteroid station from a GNU screen session
# to a supervised systemd unit on b612, with explicit rollback to screen.
set -euo pipefail
umask 077

PRODUCTION_HOST="b612.asteroid.radio"
# Recorded in the read-only b612 inventory of 2026-12-27: argv[0] ./asteroid,
# account asteroid, cwd below, parents bash <- screen, executable digest below.
DEFAULT_ACCOUNT="asteroid"
DEFAULT_WORKDIR="/home/asteroid/SourceCode/lisp/asteroid"
DEFAULT_OLD_SHA256="61d23d6010cae98b953bf3b77df1a633fbb0b2cea1d1178968ae148ad3ebbc31"
# Environment names the old station carried plus the optional Icecast admin
# credential (values are never printed).
ENV_ALLOWLIST="ASTEROID_DB_NAME ASTEROID_DB_PASSWORD ASTEROID_DB_USER ASTEROID_STREAM_URL ICECAST_ADMIN_PASSWORD ICECAST_ADMIN_USER ICECAST_ENABLE_YP ICECAST_HOSTNAME STATION_URL"
HELPER_TIMEOUT=20
HELPER_KILL_GRACE=5
STOP_TIMEOUT=10
STARTUP_TIMEOUT="" UNIT_START_TIMEOUT=""
compute_timeouts() {
  STARTUP_TIMEOUT=$((4 * (2 * HELPER_TIMEOUT + 3 * STOP_TIMEOUT + 6) + 60))
  UNIT_START_TIMEOUT=$((STARTUP_TIMEOUT + 60))
}
SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage() {
  cat <<'EOF'
deploynew.sh - production-local screen -> systemd changeover for the Asteroid station

SYNOPSIS
  deploynew.sh check    REQUIRED-INPUTS [options]            read-only preflight
  deploynew.sh apply    REQUIRED-INPUTS --confirm HOST [options]
  deploynew.sh rollback --confirm HOST [options]            back to the old screen launch
  deploynew.sh status   [options]
  deploynew.sh help

REQUIRED INPUTS (check, apply; you supply the production-built artefacts)
  --release-bin PATH       production-built native executable (ELF)
  --release-sha256 HEX     its expected SHA-256 (from your release record)
  --readiness PATH         production readiness helper (called with pre|post)
  --readiness-sha256 HEX   its expected SHA-256
No production ELF or readiness helper ships in this repository; nothing is
substituted. Rehearsal artefacts must not be passed here.

APPLY AND ROLLBACK GATES
  Run as root on host b612.asteroid.radio. --confirm must equal that host name.
  Nothing overrides the host check for apply or rollback. Run from a session that
  is not the old screen (it is refused when it is an ancestor of this script),
  and preferably under a persistent terminal, since SIGHUP is ignored after
  the old station is stopped.

OPTIONS
  --confirm HOST           exact production host name (apply, rollback)
  --expect-host NAME       check only: validate a different host (testing)
  --supervisor PATH        default: station-supervisor beside this script
  --supervisor-sha256 HEX  optional pin for the supervisor
  --env-file PATH          systemd EnvironmentFile (mode 0600, root or account
                           owned); default: derived from the old process's
                           environment, allowlisted names only. Supply
                           ICECAST_ADMIN_PASSWORD (and optionally
                           ICECAST_ADMIN_USER) here if absent from the old environment.
  --account NAME           station account (default asteroid)
  --workdir DIR            station root / old cwd (default /home/asteroid/SourceCode/lisp/asteroid)
  --old-exe PATH           old executable (default WORKDIR/asteroid)
  --old-sha256 HEX         expected old digest (default: inventory value)
  --helper-timeout N       readiness helper limit in seconds (default 20); a helper
                           that ignores SIGTERM is killed 5 s later
  --app-port N             default 8080       --slynk-port N  default 4009
  --no-slynk               skip the Slynk port check and pass --slynk-disabled to the
                           supervisor; the station executable still controls whether
                           it starts Slynk
  --screen-name NAME       name for rollback screen if none is recoverable
  --unit-name NAME         default asteroid-station.service; rollback uses the saved
                           name and refuses a different one
  --unit-dir DIR           default /etc/systemd/system
  --release-dir DIR        default /usr/local/lib/asteroid
  --state-dir DIR          default /var/lib/asteroid-deploy
  --enable                 apply: also enable the unit for boot (default: not)
  --no-auto-rollback       apply: leave the failure state for the operator
  --assets-manifest FILE   optional sha256sum list, verified relative to WORKDIR
  -h, --help

EXAMPLE
  sudo ./deploynew.sh check --release-bin /srv/rel/asteroid \
      --release-sha256 <hex> --readiness /srv/rel/ready-helper --readiness-sha256 <hex>
  sudo ./deploynew.sh apply <same inputs> --confirm b612.asteroid.radio
  sudo ./deploynew.sh rollback --confirm b612.asteroid.radio

WHAT IT DOES
  check/apply first verify the single old process (exact executable, digest,
  account, cwd, argv, bash <- screen ancestry, sole owner of the app port, HTTP
  station identity), the release artefacts, the station root, the readiness
  helper, the generated unit, and HAProxy status (an inactive HAProxy gives a
  warning and does not block apply). apply then stages the
  release immutably, preserves the old executable and private launch context
  under the state dir, installs the unit (not enabled unless --enable), stops
  exactly the verified screen, starts the unit, and verifies unit, process,
  listener and the HTTP identity of the new station. Handled cutover failures
  trigger screen rollback unless you pass --no-auto-rollback. An interruption can
  require a manual rollback. A boot-enablement failure leaves the verified
  station running.
  check is advisory: it takes no lock, ignores the saved deployment phase, and
  skips the account and readiness checks when not run as root or the account.
  rollback acts only on the saved unit and launch context, is safe to repeat, and
  accepts an already-restored old station only after verifying its process
  identity and that it alone owns the application port.
  It never touches Docker, Compose, the database, haproxy, or any other unit,
  and never reboots. Secrets are never put on a command line or in a log.
EOF
}

say()  { printf '%s deploynew: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; [ -z "${LOGFILE:-}" ] || printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOGFILE" 2>/dev/null || true; }
ok()   { say "ok: $*"; }
warn() { say "warning: $*"; }
die()  { say "REFUSED: $*"; exit 1; }

# ---- embedded helpers (python3; no secret ever on argv) --------------------
PYLIB=$(cat <<'PY'
import http.client, json, os, pwd, re, shlex, sys
ALLOW = os.environ.get("DN_ALLOW", "").split()
REQUIRED = ("ASTEROID_DB_NAME", "ASTEROID_DB_PASSWORD", "ASTEROID_DB_USER")

def quote(v):
    return '"' + v.replace("\\", "\\\\").replace('"', '\\"') + '"'

def parse_env(path):
    out = {}
    for n, line in enumerate(open(path, encoding="utf-8").read().splitlines(), 1):
        s = line.strip()
        if not s or s[0] in "#;":
            continue
        m = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)=(.*)', s)
        if not m:
            raise SystemExit("env-file-line-%d-unparsable" % n)
        k, v = m.groups()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
            if s[len(k) + 1] == '"':
                v = re.sub(r'\\(.)', r'\1', v)
        out[k] = v
    return out

def mkenv(pid, out):
    raw = open("/proc/%s/environ" % pid, "rb").read().split(b"\0")
    env = {}
    for item in raw:
        if b"=" in item:
            k, v = item.split(b"=", 1)
            env[k.decode("utf-8", "replace")] = v
    sel = {k: env[k] for k in ALLOW if k in env}
    miss = [k for k in REQUIRED if k not in sel]
    if miss:
        print("missing-env-names " + " ".join(miss), file=sys.stderr); return 1
    lines = []
    for k in sorted(sel):
        try:
            v = sel[k].decode("utf-8")
        except UnicodeDecodeError:
            print("env-value-not-utf8 " + k, file=sys.stderr); return 1
        if "\n" in v or "\r" in v:
            print("env-value-multiline " + k, file=sys.stderr); return 1
        lines.append("%s=%s\n" % (k, quote(v)))
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write("".join(lines)); f.flush(); os.fsync(f.fileno())
    print("env-names " + " ".join(sorted(sel)))
    return 0

def envnames(path):
    env = parse_env(path)
    miss = [k for k in REQUIRED if k not in env]
    if miss:
        print("missing-env-names " + " ".join(miss), file=sys.stderr); return 1
    print("env-names " + " ".join(sorted(env)))
    return 0

def drop(pw):
    if os.geteuid() == pw.pw_uid:
        return
    if os.geteuid() == 0:
        os.initgroups(pw.pw_name, pw.pw_gid); os.setgid(pw.pw_gid); os.setuid(pw.pw_uid)
    else:
        raise SystemExit("cannot-assume-account")

def run(a):
    acct, wd, envfile = a[0:3]
    i, extra = 3, {}
    while a[i] != "--":
        k, v = a[i].split("=", 1); extra[k] = v; i += 1
    cmd = a[i + 1:]
    pw = pwd.getpwnam(acct)
    env = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "HOME": pw.pw_dir, "LANG": "C.UTF-8"}
    if envfile != "-":
        env.update(parse_env(envfile))
    env.update(extra)
    drop(pw); os.chdir(wd)
    os.execvpe(cmd[0], cmd, env)

def relaunch(acct, wd, rawenv, name, cmdrel):
    pw = pwd.getpwnam(acct)
    env = {}
    for item in open(rawenv, "rb").read().split(b"\0"):
        if b"=" in item:
            k, v = item.split(b"=", 1)
            env[k.decode("utf-8", "surrogateescape")] = v.decode("utf-8", "surrogateescape")
    for k in ("STY", "WINDOW", "TERMCAP"):
        env.pop(k, None)
    drop(pw); os.chdir(wd)
    os.execve("/usr/bin/screen", ["screen", "-dmS", name, "/bin/bash", "-c", shlex.quote(cmdrel) + "; exec /bin/bash"], env)

def identity(port):
    # Contract captured in the 2026-12-28 rehearsal: HTTP 200 JSON, optionally wrapped as {status,message,data}.
    try:
        c = http.client.HTTPConnection("127.0.0.1", int(port), timeout=5)
        c.request("GET", "/api/asteroid/status", headers={"Accept": "application/json"})
        r = c.getresponse(); status = r.status; body = r.read(65537); ctype = r.getheader("Content-Type", "")
        c.close()
    except (OSError, http.client.HTTPException) as e:
        print("station-unreachable " + type(e).__name__); return 2
    if status != 200:
        print("station-http-status %d" % status); return 75
    bad = (len(body) > 65536 or "json" not in ctype.lower())
    doc = None
    if not bad:
        try:
            doc = json.loads(body)
        except ValueError:
            bad = True
    if not bad and isinstance(doc, dict) and "data" in doc:
        doc = doc["data"] if doc.get("status") == 200 else None
    np = doc.get("now-playing") if isinstance(doc, dict) else None
    if bad or not (isinstance(doc, dict) and doc.get("server") == "asteroid-radio" and doc.get("status") == "running"
                   and isinstance(doc.get("version"), str) and type(doc.get("uptime")) is int
                   and type(doc.get("listeners")) is int and isinstance(np, dict)
                   and isinstance(doc.get("stream-url"), str)):
        print("station-identity-mismatch"); return 78
    print("station-identity-ok uptime=%d" % doc["uptime"]); return 0

cmd, args = sys.argv[1], sys.argv[2:]
sys.exit({"mkenv": lambda: mkenv(*args), "envnames": lambda: envnames(*args), "run": lambda: run(args),
          "relaunch": lambda: relaunch(*args), "identity": lambda: identity(*args)}[cmd]() or 0)
PY
)
py() { DN_ALLOW="$ENV_ALLOWLIST" python3 -c "$PYLIB" "$@"; }

# ---- /proc helpers ----------------------------------------------------------
PS_STATE="" PS_PPID="" PS_START="" PS_COMM=""
proc_stat() { # pid; sets PS_*; fails when absent or zombie
  local s rest
  { s=$(<"/proc/$1/stat"); } 2>/dev/null || return 1
  PS_COMM=${s#*(}; PS_COMM=${PS_COMM%)*}
  rest=${s##*) }
  # shellcheck disable=SC2086 # intentional word splitting of numeric stat fields
  set -- $rest
  PS_STATE=$1; PS_PPID=$2; PS_START=${20}
  case "$PS_STATE" in Z|X) return 1;; esac
}
proc_uids() { awk '/^Uid:/{print $2" "$3" "$4" "$5}' "/proc/$1/status" 2>/dev/null; }
proc_children() { # pid -> child pids, one per line
  local d p
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    if proc_stat "$p" && [ "$PS_PPID" = "$1" ]; then echo "$p"; fi
  done
}
sha_of() { sha256sum "$1" | awk '{print $1}'; }
exe_digest() { sha256sum "/proc/$1/exe" 2>/dev/null | awk '{print $1}'; }
valid_hex() { [[ ${1:-} =~ ^[0-9a-f]{64}$ ]]; }
valid_path() { [[ ${1:-} =~ ^/[A-Za-z0-9._/+@-]+$ ]]; }
listener_pids() { # port -> pids owning a listener (empty if none); exit 3 if owner hidden
  local out line
  out=$(ss -H -ltnp "sport = :$1") || return 2
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [[ $line =~ pid=([0-9]+) ]]; then
      local rest=$line
      while [[ $rest =~ pid=([0-9]+)(.*) ]]; do echo "${BASH_REMATCH[1]}"; rest=${BASH_REMATCH[2]}; done
    else
      return 3
    fi
  done <<<"$out" | sort -u
}
port_check() { # port -> 0 free, 1 bound, 2 inspection failed (never treated as free)
  local out
  out=$(ss -H -ltn "sport = :$1" 2>/dev/null) || return 2
  [ -z "$out" ]
}

# ---- old-process verification ----------------------------------------------
OLD_PID="" OLD_START="" SCREEN_PID="" BASH_PID="" SCREEN_NAME_ORIG=""
SCREEN_START="" BASH_START="" FALLBACK_EXE=""
verify_old() { # expected_exe expected_sha [expected_argv0] -> sets OLD_*, SCREEN_*; dies on any mismatch
  local want_exe=$1 want_sha=$2 d p exe found=() uids cwd args name i
  local want_argv0=${3:-./$(basename "$1")}
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    exe=$(readlink "$d/exe" 2>/dev/null) || continue
    if [ "$exe" = "$want_exe (deleted)" ]; then die "old executable is deleted but still running (pid $p)"; fi
    [ "$exe" = "$want_exe" ] && found+=("$p")
  done
  [ "${#found[@]}" -ge 1 ] || die "no process runs $want_exe (nothing to replace, or /proc not readable: run as root)"
  [ "${#found[@]}" -eq 1 ] || die "${#found[@]} processes run $want_exe; expected exactly one"
  OLD_PID=${found[0]}
  proc_stat "$OLD_PID" || die "old process $OLD_PID vanished"
  OLD_START=$PS_START
  uids=$(proc_uids "$OLD_PID")
  [ "$uids" = "$ACCOUNT_UID $ACCOUNT_UID $ACCOUNT_UID $ACCOUNT_UID" ] || die "old process uids ($uids) are not all $ACCOUNT_UID ($ACCOUNT)"
  cwd=$(readlink "/proc/$OLD_PID/cwd" 2>/dev/null) || die "cannot read old process cwd"
  [ "$cwd" = "$WORKDIR" ] || die "old process cwd $cwd differs from $WORKDIR"
  [ "$(exe_digest "$OLD_PID")" = "$want_sha" ] || die "old executable digest differs from $want_sha"
  mapfile -d '' -t args <"/proc/$OLD_PID/cmdline"
  [ "${#args[@]}" -eq 1 ] && [ "${args[0]}" = "$want_argv0" ] || die "old argv is not exactly $want_argv0"
  BASH_PID=$PS_PPID
  proc_stat "$BASH_PID" || die "old parent vanished"
  BASH_START=$PS_START
  [ "$PS_COMM" = bash ] || die "old parent is '$PS_COMM', expected bash"
  [ "$(proc_uids "$BASH_PID" | cut -d' ' -f1)" = "$ACCOUNT_UID" ] || die "bash parent not owned by $ACCOUNT"
  SCREEN_PID=$PS_PPID
  proc_stat "$SCREEN_PID" || die "screen parent vanished"
  SCREEN_START=$PS_START
  case "$PS_COMM" in screen|SCREEN) ;; *) die "bash parent is '$PS_COMM', expected screen";; esac
  [ "$(readlink -f "/proc/$SCREEN_PID/exe" 2>/dev/null)" = "$(readlink -f /usr/bin/screen)" ] || die "screen executable is not /usr/bin/screen"
  [ "$(proc_uids "$SCREEN_PID" | cut -d' ' -f1)" = "$ACCOUNT_UID" ] || die "screen not owned by $ACCOUNT"
  [ "$(proc_children "$SCREEN_PID" | wc -l)" -eq 1 ] || die "screen $SCREEN_PID has other windows; refusing to quit it"
  [ "$(proc_children "$BASH_PID" | wc -l)" -eq 1 ] || die "bash $BASH_PID has other children; refusing"
  SCREEN_NAME_ORIG=""
  mapfile -d '' -t args <"/proc/$SCREEN_PID/cmdline"
  for ((i = 0; i < ${#args[@]}; i++)); do
    if [[ ${args[i]} =~ ^-[A-Za-z]*S$ ]] && [ $((i + 1)) -lt "${#args[@]}" ]; then name=${args[i+1]}; SCREEN_NAME_ORIG=$name; fi
  done
  [[ -z $SCREEN_NAME_ORIG || $SCREEN_NAME_ORIG =~ ^[A-Za-z0-9._-]+$ ]] || die "unusual screen session name"
  ok "old station pid $OLD_PID <- bash $BASH_PID <- screen $SCREEN_PID (name '${SCREEN_NAME_ORIG:-unnamed}'), uid $ACCOUNT_UID, cwd $WORKDIR, digest ${want_sha:0:12}"
}
check_listener_owner() { # port, allowed pid
  local owners
  owners=$(listener_pids "$1") || { [ $? -eq 3 ] && die "listener owner on port $1 not visible (run as root)"; die "ss failed"; }
  [ -n "$owners" ] || die "nothing listens on port $1; the old station is not serving"
  [ "$owners" = "$2" ] || die "port $1 is held by pid(s) $(echo "$owners" | tr '\n' ' '), not only $2"
}

# ---- state ------------------------------------------------------------------
declare -A ST=()
state_load() {
  ST=()
  [ -f "$STATE_DIR/state" ] || return 1
  local k v
  while IFS='=' read -r k v; do [ -n "$k" ] && ST[$k]=$v; done <"$STATE_DIR/state"
}
state_save() { # key=value ...
  local kv tmp k
  local -A prev=()
  for k in "${!ST[@]}"; do prev[$k]=${ST[$k]}; done
  for kv in "$@"; do ST[${kv%%=*}]=${kv#*=}; done
  _state_revert() { ST=(); for k in "${!prev[@]}"; do ST[$k]=${prev[$k]}; done; }
  tmp=$(mktemp "$STATE_DIR/.state.XXXXXX") || { _state_revert; return 1; }
  if ! for k in "${!ST[@]}"; do printf '%s=%s\n' "$k" "${ST[$k]}"; done | sort >"$tmp"; then rm -f "$tmp"; _state_revert; return 1; fi
  mv -f "$tmp" "$STATE_DIR/state" || { rm -f "$tmp"; _state_revert; return 1; }
}
phase() { state_save "phase=$1" "updated=$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1; say "phase: $1"; }

# ---- argument parsing -------------------------------------------------------
CMD=${1:-help}
case "$CMD" in -h|--help|help) usage; exit 0;; check|apply|rollback|status) shift;; *) usage >&2; die "unknown command '$CMD'";; esac
ACCOUNT=$DEFAULT_ACCOUNT WORKDIR=$DEFAULT_WORKDIR OLD_EXE="" OLD_SHA=$DEFAULT_OLD_SHA256
REL_BIN="" REL_SHA="" READY="" READY_SHA="" SUP="$SELF_DIR/station-supervisor" SUP_SHA="" ENV_FILE=""
APP_PORT=8080 SLYNK_PORT=4009 SLYNK=1 SCREEN_NAME="asteroid" UNIT="asteroid-station.service"
UNIT_DIR=/etc/systemd/system RELEASE_ROOT=/usr/local/lib/asteroid STATE_DIR=/var/lib/asteroid-deploy ENABLE=0 AUTO_RB=1
CONFIRM="" EXPECT_HOST="" ASSETS_MANIFEST=""
declare -A GIVEN=()
need_arg() { [ "$#" -ge 2 ] || die "option $1 needs a value"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --release-bin) need_arg "$@"; REL_BIN=$2; shift 2;;
    --release-sha256) need_arg "$@"; REL_SHA=$2; shift 2;;
    --readiness) need_arg "$@"; READY=$2; shift 2;;
    --readiness-sha256) need_arg "$@"; READY_SHA=$2; shift 2;;
    --supervisor) need_arg "$@"; SUP=$2; shift 2;;
    --supervisor-sha256) need_arg "$@"; SUP_SHA=$2; shift 2;;
    --env-file) need_arg "$@"; ENV_FILE=$2; shift 2;;
    --account) need_arg "$@"; ACCOUNT=$2; GIVEN[account]=1; shift 2;;
    --workdir) need_arg "$@"; WORKDIR=$2; GIVEN[workdir]=1; shift 2;;
    --old-exe) need_arg "$@"; OLD_EXE=$2; GIVEN[old_exe]=1; shift 2;;
    --helper-timeout) need_arg "$@"; HELPER_TIMEOUT=$2; shift 2;;
    --old-sha256) need_arg "$@"; OLD_SHA=$2; shift 2;;
    --app-port) need_arg "$@"; APP_PORT=$2; GIVEN[app_port]=1; shift 2;;
    --slynk-port) need_arg "$@"; SLYNK_PORT=$2; shift 2;;
    --no-slynk) SLYNK=0; shift;;
    --screen-name) need_arg "$@"; SCREEN_NAME=$2; GIVEN[screen_name]=1; shift 2;;
    --unit-name) need_arg "$@"; UNIT=$2; GIVEN[unit]=1; shift 2;;
    --unit-dir) need_arg "$@"; UNIT_DIR=$2; shift 2;;
    --release-dir) need_arg "$@"; RELEASE_ROOT=$2; GIVEN[release_root]=1; shift 2;;
    --state-dir) need_arg "$@"; STATE_DIR=$2; shift 2;;
    --enable) ENABLE=1; shift;;
    --no-auto-rollback) AUTO_RB=0; shift;;
    --confirm) need_arg "$@"; CONFIRM=$2; shift 2;;
    --expect-host) need_arg "$@"; EXPECT_HOST=$2; shift 2;;
    --assets-manifest) need_arg "$@"; ASSETS_MANIFEST=$2; shift 2;;
    -h|--help) usage; exit 0;;
    *) die "unknown option '$1' (see help)";;
  esac
done
[ -n "$OLD_EXE" ] || OLD_EXE="$WORKDIR/asteroid"
[[ $HELPER_TIMEOUT =~ ^[1-9][0-9]{0,3}$ ]] || die "--helper-timeout must be a positive integer"
compute_timeouts
UNIT_NAME=${UNIT%.service}

# ---- gates ------------------------------------------------------------------
host_ok() { # expected
  local h f
  h=$(hostname 2>/dev/null || true); f=$(hostname -f 2>/dev/null || true)
  [ "$h" = "$1" ] || [ "$f" = "$1" ]
}
if [ "$CMD" = apply ] || [ "$CMD" = rollback ]; then
  [ -z "$EXPECT_HOST" ] || die "--expect-host is only valid for check; $CMD is fixed to $PRODUCTION_HOST"
  host_ok "$PRODUCTION_HOST" || die "this host is not $PRODUCTION_HOST; $CMD refused"
  [ "$CONFIRM" = "$PRODUCTION_HOST" ] || die "pass --confirm $PRODUCTION_HOST to $CMD"
  [ "$(id -u)" -eq 0 ] || die "$CMD must run as root"
else
  host_ok "${EXPECT_HOST:-$PRODUCTION_HOST}" || die "this host is not ${EXPECT_HOST:-$PRODUCTION_HOST}; refusing (check validates b612 only unless --expect-host is given)"
fi
[[ $APP_PORT =~ ^[0-9]+$ && $SLYNK_PORT =~ ^[0-9]+$ ]] || die "ports must be numeric"
[[ $UNIT =~ ^[A-Za-z0-9@_.-]+\.service$ ]] || die "--unit-name must look like NAME.service"
UNIT_NAME=${UNIT%.service}
[[ $ACCOUNT =~ ^[a-z_][a-z0-9_-]*$ ]] || die "invalid account name"
[[ $SCREEN_NAME =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid screen name"
for t in python3 ss sha256sum systemctl; do command -v "$t" >/dev/null || die "required tool missing: $t"; done
# rollback takes the account from the saved state instead.
ACCOUNT_UID=$(id -u "$ACCOUNT" 2>/dev/null) || { [ "$CMD" = rollback ] || die "account $ACCOUNT does not exist"; ACCOUNT_UID=""; }
ACCOUNT_GROUP=$(id -gn "$ACCOUNT" 2>/dev/null || true)
ACCOUNT_HOME=$(getent passwd "$ACCOUNT" | cut -d: -f6 || true)
for v in WORKDIR OLD_EXE RELEASE_ROOT STATE_DIR UNIT_DIR; do valid_path "${!v}" || die "$v must be an absolute path of [A-Za-z0-9._/+@-]"; done
valid_hex "$OLD_SHA" || die "--old-sha256 must be 64 lowercase hex"

TMPD=""
UNIT_STAGE=""
cleanup_tmp() {
  if [ -n "$TMPD" ]; then rm -rf -- "$TMPD"; fi
  if [ -n "$UNIT_STAGE" ]; then rm -rf -- "$UNIT_STAGE"; fi
}
LOGFILE=""

# ---- preflight (read-only) ---------------------------------------------------
require_release_inputs() {
  [ -n "$REL_BIN" ] && [ -n "$REL_SHA" ] && [ -n "$READY" ] && [ -n "$READY_SHA" ] ||
    die "required: --release-bin --release-sha256 --readiness --readiness-sha256 (production-built; none ships in the repository)"
  if ! valid_hex "$REL_SHA" || ! valid_hex "$READY_SHA"; then die "release digests must be 64 lowercase hex"; fi
  [ -z "$SUP_SHA" ] || valid_hex "$SUP_SHA" || die "--supervisor-sha256 must be 64 lowercase hex"
  for f in "$REL_BIN" "$READY" "$SUP"; do [ -f "$f" ] && [ ! -L "$f" ] || die "not a regular file (symlinks refused): $f"; done
}
elf_machine() { od -An -tx1 -j18 -N2 "$1" | tr -d ' \n'; }
preflight() {
  require_release_inputs
  TMPD=$(mktemp -d /tmp/deploynew.XXXXXX); trap cleanup_tmp EXIT
  [ "$(sha_of "$REL_BIN")" = "$REL_SHA" ] || die "release executable digest differs from --release-sha256"
  [ "$REL_SHA" != "$OLD_SHA" ] || die "release digest equals the running old executable; nothing to deploy"
  [ "$(head -c4 "$REL_BIN" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] || die "release executable is not a native ELF"
  [ "$(elf_machine "$REL_BIN")" = "$(elf_machine "$OLD_EXE")" ] || die "release ELF machine type differs from the old executable"
  [ "$(sha_of "$READY")" = "$READY_SHA" ] || die "readiness helper digest differs from --readiness-sha256"
  [ -x "$READY" ] || die "readiness helper is not executable"
  [ -z "$SUP_SHA" ] || [ "$(sha_of "$SUP")" = "$SUP_SHA" ] || die "supervisor digest differs from --supervisor-sha256"
  python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$SUP" || die "supervisor does not parse"
  python3 "$SUP" --help >/dev/null 2>&1 || die "supervisor --help failed"
  ok "release ${REL_SHA:0:12}, readiness ${READY_SHA:0:12}, supervisor $(sha_of "$SUP" | cut -c1-12) verified"

  verify_old "$OLD_EXE" "$OLD_SHA"
  check_listener_owner "$APP_PORT" "$OLD_PID"
  ok "port $APP_PORT is held only by the old station"
  if [ "$SLYNK" = 1 ]; then
    local so
    so=$(listener_pids "$SLYNK_PORT") || so="?"
    [ -z "$so" ] || [ "$so" = "$OLD_PID" ] || die "slynk port $SLYNK_PORT is held by other process(es)"
  fi
  py identity "$APP_PORT" >/dev/null || die "old station fails its HTTP identity check on port $APP_PORT"
  ok "old station answers /api/asteroid/status with the station identity"

  [ -d "$WORKDIR/template" ] && [ -d "$WORKDIR/static" ] || die "$WORKDIR lacks template/ or static/ (the station root)"
  if [ -n "$ASSETS_MANIFEST" ]; then
    [ -f "$ASSETS_MANIFEST" ] || die "assets manifest not found"
    (cd "$WORKDIR" && sha256sum --quiet -c "$ASSETS_MANIFEST") >/dev/null || die "station assets differ from the manifest"
    ok "station assets match $ASSETS_MANIFEST"
  fi
  # Environment: the unit consumes a private env file; never printed.
  TMPENV="$TMPD/station.env"
  if [ -n "$ENV_FILE" ]; then
    [ -f "$ENV_FILE" ] && [ ! -L "$ENV_FILE" ] || die "--env-file must be a regular file"
    [ "$(stat -c '%a' "$ENV_FILE")" = 600 ] || die "--env-file must be mode 0600"
    case "$(stat -c '%u' "$ENV_FILE")" in 0|"$ACCOUNT_UID") ;; *) die "--env-file must be owned by root or $ACCOUNT";; esac
    py envnames "$ENV_FILE" >"$TMPD/names" || die "env file lacks required names"
    cp -- "$ENV_FILE" "$TMPENV"
  else
    py mkenv "$OLD_PID" "$TMPENV" >"$TMPD/names" || die "cannot derive the environment from the old process (run as root)"
  fi
  ok "$(cat "$TMPD/names") (values withheld)"

  haproxy_state=$(systemctl is-active haproxy.service 2>/dev/null || true)
  if [ "$haproxy_state" = active ]; then ok "haproxy.service is active (not touched)"; else warn "haproxy.service is '$haproxy_state' (not touched)"; fi

  if [ "$(id -u)" -eq 0 ] || [ "$(id -u)" -eq "$ACCOUNT_UID" ]; then
    py run "$ACCOUNT" "$WORKDIR" "-" -- test -r "$WORKDIR/template" || die "account $ACCOUNT cannot read the station root"
    if ! py run "$ACCOUNT" "$WORKDIR" "$TMPENV" STATION_CHILD_PID=0 STATION_ATTEMPT=0 "STATION_CANDIDATE_DIGEST=$REL_SHA" -- timeout -k "$HELPER_KILL_GRACE" "$HELPER_TIMEOUT" "$READY" pre >"$TMPD/ready.out" 2>&1; then
      die "readiness helper 'pre' failed or timed out (limit ${HELPER_TIMEOUT}s plus ${HELPER_KILL_GRACE}s kill grace) as $ACCOUNT; output withheld, rerun it by hand"
    fi
    ok "readiness helper 'pre' exits 0 as $ACCOUNT"
  else
    warn "SKIPPED (not root): account exec/readiness-pre checks; apply runs them as root"
  fi
  render_unit "$TMPD/$UNIT" "$TMPD/station.env"
  if systemd-analyze verify "$TMPD/$UNIT" >"$TMPD/verify.out" 2>&1; then ok "generated unit passes systemd-analyze verify"
  else
    # verify reports missing staged paths until staging; accept only that class.
    if [ -n "$(grep -vE 'Command .* (is not executable|not found)|No such file|Failed to (load|open)|EnvironmentFile' "$TMPD/verify.out" || true)" ]; then
      sed 's/^/  /' "$TMPD/verify.out" >&2; die "generated unit fails systemd-analyze verify"
    fi
    warn "unit verify limited to paths not yet staged (rechecked in apply after staging)"
  fi
}

REL_DIR="" REL_EXE="" REL_READY="" REL_SUP=""
set_release_paths() {
  REL_DIR="$RELEASE_ROOT/${REL_SHA:0:12}"
  REL_EXE="$REL_DIR/asteroid"; REL_READY="$REL_DIR/readiness"; REL_SUP="$REL_DIR/station-supervisor"
}
render_unit() { # outfile envfile
  set_release_paths
  local slynk="--slynk-disabled" args
  [ "$SLYNK" = 0 ] || slynk="--slynk-enabled --slynk-port $SLYNK_PORT"
  args="--runtime-dir /run/$UNIT_NAME --candidate $REL_EXE --readiness $REL_READY --legacy-executable $OLD_EXE --app-port $APP_PORT $slynk --helper-timeout $HELPER_TIMEOUT --stop-timeout $STOP_TIMEOUT --startup-timeout $STARTUP_TIMEOUT"
  cat >"$1" <<EOF
# Managed by deploynew.sh; replaced atomically on apply.
[Unit]
Description=Asteroid Radio station (supervised, release ${REL_SHA:0:12})
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=simple
User=$ACCOUNT
Group=$ACCOUNT_GROUP
WorkingDirectory=$WORKDIR
EnvironmentFile=$2
Environment=HOME=$ACCOUNT_HOME
RuntimeDirectory=$UNIT_NAME
RuntimeDirectoryMode=0700
ExecStart=$REL_SUP $args
ExecStartPost=$REL_SUP await-ready $args
Restart=no
KillMode=control-group
TimeoutStartSec=$UNIT_START_TIMEOUT
TimeoutStopSec=30
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
EOF
}

# ---- staging ----------------------------------------------------------------
stage_file() { # src dst sha
  if [ -e "$2" ]; then [ "$(sha_of "$2")" = "$3" ] || die "$2 exists with a different digest; refusing to overwrite"; return 0; fi
  local tmp
  tmp=$(mktemp "$(dirname "$2")/.stage.XXXXXX")
  install -m 0755 -o root -g root "$1" "$tmp"
  [ "$(sha_of "$tmp")" = "$3" ] || { rm -f "$tmp"; die "staged copy of $1 does not match its digest"; }
  mv -T "$tmp" "$2"
}
stage_all() {
  set_release_paths
  install -d -m 0755 -o root -g root "$RELEASE_ROOT" "$REL_DIR"
  stage_file "$REL_BIN" "$REL_EXE" "$REL_SHA"
  stage_file "$READY" "$REL_READY" "$READY_SHA"
  stage_file "$SUP" "$REL_SUP" "$(sha_of "$SUP")"
  py run "$ACCOUNT" "$WORKDIR" "-" -- test -x "$REL_EXE" || die "account $ACCOUNT cannot execute $REL_EXE"
  ok "release staged read-only under $REL_DIR"
  # Private rollback context: preserved executable and the old process environment.
  local tmp
  # An existing preserved copy stays in place until a verified replacement is renamed over it.
  if [ ! -f "$STATE_DIR/old-asteroid" ] || [ "$(sha_of "$STATE_DIR/old-asteroid")" != "$OLD_SHA" ]; then
    tmp=$(mktemp "$STATE_DIR/.old.XXXXXX") || die "cannot create a temporary file in $STATE_DIR"
    cat "/proc/$OLD_PID/exe" >"$tmp" || { rm -f "$tmp"; die "cannot copy the old executable"; }
    chmod 0555 "$tmp"
    [ "$(sha_of "$tmp")" = "$OLD_SHA" ] || { rm -f "$tmp"; die "preserved old executable digest mismatch"; }
    mv -T "$tmp" "$STATE_DIR/old-asteroid" || { rm -f "$tmp"; die "cannot preserve the old executable"; }
  fi
  tmp=$(mktemp "$STATE_DIR/.env.XXXXXX") || die "cannot create a temporary file in $STATE_DIR"
  { cat "/proc/$OLD_PID/environ" >"$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$STATE_DIR/old-environ"; } || { rm -f "$tmp"; die "cannot preserve the old launch environment"; }
  proc_stat "$OLD_PID" && [ "$PS_START" = "$OLD_START" ] || die "old process changed during staging"
  if ! install -m 0600 -o root -g root "$TMPENV" "$STATE_DIR/station.env.new" || ! mv -f "$STATE_DIR/station.env.new" "$STATE_DIR/station.env"; then die "cannot write $STATE_DIR/station.env"; fi
  ok "old executable and private launch context preserved in $STATE_DIR (0600/0700)"
}
install_unit() {
  local path=$UNIT_DIR/$UNIT tmp
  local first active
  if [ -e "$path" ]; then
    IFS= read -r first <"$path" || true
    [[ $first == *"Managed by deploynew.sh"* ]] || die "$path exists and is not managed by this script"
    active=$(systemctl is-active "$UNIT" 2>/dev/null || true)
    case "$active" in inactive|unknown) ;; *) die "$UNIT is already $active; use rollback or status";; esac
  fi
  # Stage under the real basename in a private directory on the same filesystem:
  # systemd-analyze rejects dot-prefixed temporary names, and rename(2) must stay atomic.
  tmp=$(mktemp -d "$UNIT_DIR/.deploynew-stage.XXXXXX") || die "cannot create a staging directory in $UNIT_DIR"
  UNIT_STAGE=$tmp
  render_unit "$tmp/$UNIT" "$STATE_DIR/station.env" || die "cannot render the unit"
  chmod 0644 "$tmp/$UNIT" || die "cannot chmod the staged unit"
  if ! systemd-analyze verify "$tmp/$UNIT" >"$tmp/verify.out" 2>&1; then
    sed 's/^/  /' "$tmp/verify.out" >&2
    die "unit fails systemd-analyze verify after staging"
  fi
  mv -T "$tmp/$UNIT" "$path" || die "cannot install $path"
  rm -rf -- "$tmp"; UNIT_STAGE=""
  systemctl daemon-reload || die "systemctl daemon-reload failed"
  [ "$(systemctl show -p LoadState --value "$UNIT")" = loaded ] || die "systemd did not load $UNIT"
  [ "$(systemctl show -p FragmentPath --value "$UNIT")" = "$path" ] || die "unit fragment path differs"
  ok "unit $UNIT installed and loaded (not enabled, not started)"
}

# ---- stopping, starting, verifying -----------------------------------------
wait_gone() { # pid start seconds
  local i
  for ((i = 0; i < $3 * 2; i++)); do
    if ! proc_stat "$1" || [ "$PS_START" != "$2" ]; then return 0; fi
    sleep 0.5
  done
  return 1
}
stop_old() {
  proc_stat "$OLD_PID" && [ "$PS_START" = "$OLD_START" ] || die "old process changed before stop"
  proc_stat "$SCREEN_PID" && [ "$PS_START" = "$SCREEN_START" ] || die "old screen changed before stop"
  local screen_start=$SCREEN_START
  say "stopping exactly screen $SCREEN_PID (old pid $OLD_PID)"
  runuser -u "$ACCOUNT" -- screen -S "$SCREEN_PID${SCREEN_NAME_ORIG:+.$SCREEN_NAME_ORIG}" -X quit >/dev/null 2>&1 || warn "screen -X quit returned non-zero; escalating to SIGTERM"
  if ! wait_gone "$OLD_PID" "$OLD_START" 20; then
    if proc_stat "$OLD_PID" && [ "$PS_START" = "$OLD_START" ]; then kill -TERM "$OLD_PID" || warn "SIGTERM to $OLD_PID failed"; fi
    wait_gone "$OLD_PID" "$OLD_START" 20 || die "old station did not stop (pid $OLD_PID still running); no SIGKILL is used"
  fi
  wait_gone "$SCREEN_PID" "$screen_start" 10 || die "screen $SCREEN_PID still alive after the station stopped"
  local i pc=1
  for ((i = 0; i < 40; i++)); do
    pc=0; port_check "$APP_PORT" || pc=$?
    [ "$pc" = 1 ] || break
    sleep 0.5
  done
  case $pc in
    0) ;;
    2) die "cannot inspect port $APP_PORT (ss failed); not treating it as free";;
    *) die "port $APP_PORT still bound after stopping the old station";;
  esac
  ok "old station and its screen are gone; port $APP_PORT is free"
}
wait_identity() { # port seconds
  local i out rc=2
  for ((i = 0; i < $2; i++)); do
    out=$(py identity "$1") && rc=0 || rc=$?
    case $rc in 0) ok "$out"; return 0;; 78) say "$out"; return 78;; esac
    sleep 1
  done
  say "last result: $out"; return 1
}
verify_new() {
  local st sub mp nr res child kids
  st=$(systemctl show -p ActiveState --value "$UNIT"); sub=$(systemctl show -p SubState --value "$UNIT")
  mp=$(systemctl show -p MainPID --value "$UNIT"); nr=$(systemctl show -p NRestarts --value "$UNIT")
  res=$(systemctl show -p Result --value "$UNIT")
  [ "$st" = active ] && [ "$sub" = running ] && [ "$res" = success ] && [ "$nr" = 0 ] && [ "${mp:-0}" -gt 1 ] || { say "unit state $st/$sub result=$res restarts=$nr mainpid=$mp"; return 1; }
  kids=$(proc_children "$mp")
  [ "$(echo "$kids" | grep -c .)" -eq 1 ] || { say "supervisor $mp has $(echo "$kids" | grep -c .) children, expected 1"; return 1; }
  child=$kids
  [ "$(readlink "/proc/$child/exe")" = "$REL_EXE" ] || { say "child executable is not $REL_EXE"; return 1; }
  [ "$(exe_digest "$child")" = "$REL_SHA" ] || { say "child digest differs"; return 1; }
  [ "$(proc_uids "$child")" = "$ACCOUNT_UID $ACCOUNT_UID $ACCOUNT_UID $ACCOUNT_UID" ] || { say "child uid differs"; return 1; }
  [ "$(readlink "/proc/$child/cwd")" = "$WORKDIR" ] || { say "child cwd differs"; return 1; }
  [ "$(listener_pids "$APP_PORT")" = "$child" ] || { say "port $APP_PORT is not held solely by child $child"; return 1; }
  ok "unit active/running, supervisor $mp -> child $child (release digest, uid, cwd, port $APP_PORT verified)"
  wait_identity "$APP_PORT" 120
}

# Looks for a running old station that passes full identity checks and alone owns
# the application port. Prints "pid start screen-pid screen-start bash-pid" on success.
# The probe runs in a subshell with logging off so a non-match leaves no record.
find_restored() { # sets RB_EXE, RB_ARGV0 and OLD_*/SCREEN_*/BASH_*
  local c vars
  for c in "${ST[old_exe]}|${ST[old_argv0]}" "$FALLBACK_EXE|$FALLBACK_EXE"; do
    [ -e "${c%%|*}" ] || continue
    vars=$( (LOGFILE=""; verify_old "${c%%|*}" "${ST[old_sha]}" "${c#*|}" && check_listener_owner "$APP_PORT" "$OLD_PID" &&
             echo "$OLD_PID $OLD_START $SCREEN_PID $SCREEN_START $BASH_PID") 2>/dev/null ) || continue
    # shellcheck disable=SC2034 # RB_EXE/RB_ARGV0 are read by do_rollback
    RB_EXE=${c%%|*} RB_ARGV0=${c#*|}
    read -r OLD_PID OLD_START SCREEN_PID SCREEN_START BASH_PID <<<"$vars"
    return 0
  done
  return 1
}

do_rollback() { # reason
  trap '' INT TERM HUP
  say "ROLLBACK to the old screen launch (unit $UNIT): $1"
  # Callers invoke this inside an `if`/`||` context where set -e is off: every step is checked explicitly.
  phase rolling-back || return 1
  local active i p held=0 pc=0 other=0 cmdrel restored=0 tmp fdir
  active=$(systemctl is-active "$UNIT" 2>/dev/null || true)
  case "$active" in
    inactive|unknown) ;;
    *) if ! systemctl stop "$UNIT"; then
         active=$(systemctl is-active "$UNIT" 2>/dev/null || true)
         case "$active" in inactive|unknown|failed) warn "systemctl stop failed but unit is $active";; *) say "systemctl stop $UNIT failed; unit is $active"; phase needs-operator; return 1;; esac
       fi;;
  esac
  systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
  if [ "${ST[enabled_by_script]:-0}" = 1 ]; then
    if ! systemctl disable "$UNIT" >/dev/null 2>&1; then say "systemctl disable $UNIT failed; boot enablement remains"; phase needs-operator; return 1; fi
    state_save enabled_by_script=0 || { say "unit disabled but the state file could not be updated"; return 1; }
  fi
  for ((i = 0; i < 60; i++)); do
    held=0
    for p in /proc/[0-9]*; do
      if [ "$(readlink "$p/exe" 2>/dev/null)" = "${ST[release_exe]:-/nonexistent}" ]; then held=1; fi
    done
    pc=0; port_check "$APP_PORT" || pc=$?
    if [ "$held" = 0 ]; then
      if [ "$pc" = 2 ]; then say "cannot inspect port $APP_PORT (ss failed); refusing to treat it as free"; phase needs-operator; return 1; fi
      [ "$pc" = 0 ] && break
      if find_restored; then restored=1; break; fi
      # A listener that is neither the new station nor a verified old station will not clear by itself.
      other=$((other + 1)); [ "$other" -lt 6 ] || break
    fi
    sleep 0.5
  done
  if [ "$held" != 0 ] || { [ "$pc" != 0 ] && [ "$restored" = 0 ]; }; then
    say "new station or another process still holds port $APP_PORT; operator action needed"; phase needs-operator; return 1
  fi
  if [ "$restored" = 1 ]; then
    ok "a verified old station already owns port $APP_PORT (pid $OLD_PID); no second launch"
  else
    RB_EXE=${ST[old_exe]} RB_ARGV0=${ST[old_argv0]}
    if [ "$(sha_of "$RB_EXE" 2>/dev/null)" != "${ST[old_sha]}" ]; then
      # The station account cannot enter the private state dir, so the fallback is a
      # root-owned, world-readable executable under the release root; it holds no secrets.
      warn "original executable changed or is missing; using the preserved copy at $FALLBACK_EXE"
      RB_EXE=$FALLBACK_EXE RB_ARGV0=$FALLBACK_EXE
      if [ ! -f "$FALLBACK_EXE" ] || [ "$(sha_of "$FALLBACK_EXE" 2>/dev/null)" != "${ST[old_sha]}" ]; then
        [ "$(sha_of "$STATE_DIR/old-asteroid" 2>/dev/null)" = "${ST[old_sha]}" ] || { say "preserved copy in $STATE_DIR is bad"; phase needs-operator; return 1; }
        fdir=$(dirname "$FALLBACK_EXE")
        install -d -m 0755 -o root -g root "$RELEASE_ROOT" "$fdir" || { say "cannot create $fdir"; phase needs-operator; return 1; }
        tmp=$(mktemp "$fdir/.stage.XXXXXX") || { say "cannot stage the fallback executable"; phase needs-operator; return 1; }
        if ! install -m 0755 -o root -g root "$STATE_DIR/old-asteroid" "$tmp" || [ "$(sha_of "$tmp")" != "${ST[old_sha]}" ] || ! mv -T "$tmp" "$FALLBACK_EXE"; then
          rm -f "$tmp"; say "cannot install the fallback executable"; phase needs-operator; return 1
        fi
      fi
    fi
    cmdrel=$RB_ARGV0
    # 9>&-: the restored screen must not inherit the deployment lock.
    py relaunch "$ACCOUNT" "$WORKDIR" "$STATE_DIR/old-environ" "${ST[screen_name]}" "$cmdrel" 9>&- || { say "screen relaunch failed"; phase needs-operator; return 1; }
    for ((i = 0; i < 40; i++)); do
      if find_restored; then restored=1; break; fi
      sleep 0.5
    done
    if [ "$restored" != 1 ]; then say "restored process failed identity or port-ownership verification"; phase needs-operator; return 1; fi
  fi
  wait_identity "$APP_PORT" 120 || { say "restored old station is not answering"; phase needs-operator; return 1; }
  find_restored || { say "restored station no longer passes identity and port-ownership checks"; phase needs-operator; return 1; }
  phase rolled-back || return 1
  ok "rolled back: old station restored under screen $SCREEN_PID (pid $OLD_PID owns port $APP_PORT)"
}

load_for_rollback() {
  local k
  state_load || die "no deployment state in $STATE_DIR; nothing to roll back"
  for k in old_exe old_sha workdir account app_port screen_name release_exe phase unit; do [ -n "${ST[$k]:-}" ] || die "state is missing $k"; done
  # Command-line selections must agree with the saved deployment.
  local -A flag=([account]=ACCOUNT [workdir]=WORKDIR [old_exe]=OLD_EXE [app_port]=APP_PORT [unit]=UNIT [release_root]=RELEASE_ROOT [screen_name]=SCREEN_NAME)
  for k in "${!flag[@]}"; do
    [ -z "${GIVEN[$k]:-}" ] || [ "${!flag[$k]}" = "${ST[$k]:-}" ] || die "--${k//_/-} differs from the saved deployment (${ST[$k]:-unset}); rollback uses the saved value"
  done
  OLD_EXE=${ST[old_exe]} OLD_SHA=${ST[old_sha]} WORKDIR=${ST[workdir]} ACCOUNT=${ST[account]} APP_PORT=${ST[app_port]} UNIT=${ST[unit]}
  RELEASE_ROOT=${ST[release_root]:-$RELEASE_ROOT}
  [ -n "${ST[old_argv0]:-}" ] || ST[old_argv0]="./$(basename "$OLD_EXE")"
  [[ $UNIT =~ ^[A-Za-z0-9@_.-]+\.service$ ]] || die "saved unit name is invalid"
  UNIT_NAME=${UNIT%.service}
  [[ ${ST[screen_name]} =~ ^[A-Za-z0-9._-]+$ ]] && [[ $APP_PORT =~ ^[0-9]+$ ]] && [[ $ACCOUNT =~ ^[a-z_][a-z0-9_-]*$ ]] || die "saved state holds an invalid value"
  for k in WORKDIR OLD_EXE RELEASE_ROOT; do valid_path "${!k}" || die "saved $k is not a safe absolute path"; done
  valid_path "${ST[release_exe]}" || die "saved release_exe is not a safe absolute path"
  valid_hex "$OLD_SHA" || die "saved old digest is invalid"
  ACCOUNT_UID=$(id -u "$ACCOUNT") || die "account $ACCOUNT from state does not exist"
  [ -f "$STATE_DIR/old-environ" ] && [ -f "$STATE_DIR/old-asteroid" ] || die "preserved launch context is missing"
  FALLBACK_EXE="$RELEASE_ROOT/rollback-${OLD_SHA:0:12}/asteroid"
}

take_lock() {
  # Check an existing directory before install -d can silently change its mode.
  [ -e "$STATE_DIR" ] || install -d -m 0700 "$STATE_DIR" || die "cannot create $STATE_DIR"
  [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] && [ "$(stat -c '%a %u' "$STATE_DIR")" = "700 $EUID" ] ||
    die "$STATE_DIR must be a real directory, mode 0700, owned by the user running this script (it holds the launch environment)"
  LOGFILE="$STATE_DIR/deploynew.log"
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || die "another deploynew.sh run holds $STATE_DIR/lock"
}
refuse_inside_old_session() {
  local p=$$
  while [ "$p" -gt 1 ]; do
    if [ "$p" = "$SCREEN_PID" ] || [ "$p" = "$BASH_PID" ] || [ "$p" = "$OLD_PID" ]; then
      die "this script runs inside the old screen session (pid $p); start it from another login"
    fi
    proc_stat "$p" || break; p=$PS_PPID
  done
}

# ---- commands -------------------------------------------------------------------
cmd_check() {
  preflight
  say "Preflight finished. Check any warnings or skipped checks. The station and unit were not changed."
}
cmd_apply() {
  take_lock
  trap cleanup_tmp EXIT
  if state_load; then
    case "${ST[phase]:-}" in
      staged|rolled-back|"") ;;
      complete) die "already deployed (phase complete); use rollback, or status";;
      *) die "unfinished previous run (phase ${ST[phase]}); run 'rollback' or inspect $STATE_DIR before retrying";;
    esac
  fi
  preflight
  refuse_inside_old_session
  trap '' HUP
  state_save "workdir=$WORKDIR" "account=$ACCOUNT" "old_exe=$OLD_EXE" "old_sha=$OLD_SHA" "app_port=$APP_PORT" \
    "old_argv0=./$(basename "$OLD_EXE")" "release_root=$RELEASE_ROOT" "unit_dir=$UNIT_DIR" \
    "screen_name=${SCREEN_NAME_ORIG:-$SCREEN_NAME}" "release_exe=$(set_release_paths; echo "$REL_EXE")" "release_sha=$REL_SHA" \
    "unit=$UNIT" "old_pid=$OLD_PID" "old_start=$OLD_START" "screen_pid=$SCREEN_PID" "screen_start=$SCREEN_START" \
    "bash_pid=$BASH_PID" "bash_start=$BASH_START" "enabled_by_script=0" "boot_prior=" || die "cannot write deployment state in $STATE_DIR"
  FALLBACK_EXE="$RELEASE_ROOT/rollback-${OLD_SHA:0:12}/asteroid"
  stage_all
  install_unit
  phase staged || die "cannot record phase staged"
  # Final identity: the process, bash, and screen must be those recorded during staging.
  local s_pid=$OLD_PID s_start=$OLD_START s_scr=$SCREEN_PID s_scrst=$SCREEN_START s_bash=$BASH_PID s_bashst=$BASH_START
  verify_old "$OLD_EXE" "$OLD_SHA"
  [ "$OLD_PID $OLD_START $SCREEN_PID $SCREEN_START $BASH_PID $BASH_START" = "$s_pid $s_start $s_scr $s_scrst $s_bash $s_bashst" ] ||
    die "the old process or its screen changed since staging; nothing was stopped (rerun apply)"
  check_listener_owner "$APP_PORT" "$OLD_PID"
  phase stopping-old || die "cannot record phase stopping-old; nothing was stopped"
  local failed=0 why=""
  if ! (stop_old); then failed=1; why="old station did not stop cleanly"; fi
  if [ "$failed" = 0 ]; then
    if ! phase old-stopped || ! phase starting-new; then failed=1; why="cannot record state"; fi
  fi
  if [ "$failed" = 0 ]; then
    if ! systemctl start "$UNIT" 9>&-; then failed=1; why="systemctl start $UNIT failed"; fi
  fi
  if [ "$failed" = 0 ]; then
    if verify_new; then
      local enable_rc=0
      local enable_msg="" boot_now
      if [ "$ENABLE" = 1 ]; then
        local prior
        prior=$(systemctl is-enabled "$UNIT" 2>/dev/null || true)
        if [ "$prior" = enabled ]; then
          state_save "boot_prior=enabled" || true
          enable_msg="$UNIT was already enabled for boot before this run; left as found and rollback will not disable it"
        elif systemctl enable "$UNIT" >/dev/null 2>&1; then
          if state_save "boot_prior=${prior:-unknown}" enabled_by_script=1; then
            enable_msg="enabled for boot by this run (rollback will disable it)"
          elif systemctl disable "$UNIT" >/dev/null 2>&1; then
            enable_msg="boot enablement was undone because this run could not record it; the unit is NOT enabled for boot"
            enable_rc=1
          else
            enable_msg="the unit IS enabled for boot but this run could not record that; rollback will not disable it, so run: systemctl disable $UNIT"
            enable_rc=1
          fi
        else
          enable_msg="systemctl enable failed"
          enable_rc=1
        fi
      fi
      boot_now=$(systemctl is-enabled "$UNIT" 2>/dev/null || true)
      if ! phase complete; then
        die "station verified and running, but the state file could not be updated (still phase $(cat "$STATE_DIR/state" 2>/dev/null | sed -n 's/^phase=//p')); boot state: ${boot_now:-unknown}. ${enable_msg} Inspect $STATE_DIR before any retry; roll back with: $0 rollback --confirm $PRODUCTION_HOST"
      fi
      if [ "$enable_rc" != 0 ]; then
        state_save enable_failed=1 || true
        die "DEPLOYED and running (phase complete), but --enable did not complete: $enable_msg. Boot state now: ${boot_now:-unknown}. Roll back with: $0 rollback --confirm $PRODUCTION_HOST"
      fi
      ok "DEPLOYED: release ${REL_SHA:0:12} under $UNIT. Boot state: ${boot_now:-unknown}${enable_msg:+; $enable_msg}. Roll back with: $0 rollback --confirm $PRODUCTION_HOST"
      return 0
    fi
    failed=1; why="new station failed verification"
  fi
  # Failure. If the old station is still alive, nothing was lost.
  if [ "${ST[phase]}" = stopping-old ] && proc_stat "$OLD_PID" && [ "$PS_START" = "$OLD_START" ]; then
    phase staged; die "$why; the old station still runs, nothing else changed"
  fi
  say "FAILED: $why"
  if [ "$AUTO_RB" = 1 ]; then do_rollback "$why" || die "automatic rollback failed; phase needs-operator. Old context: $STATE_DIR"; die "$why; old station restored by rollback"
  else phase needs-operator; die "$why; auto rollback disabled. Run: $0 rollback --confirm $PRODUCTION_HOST"; fi
}
cmd_rollback() {
  take_lock
  load_for_rollback
  # Safe to repeat: an already-restored station is verified, not relaunched.
  do_rollback "operator request" || die "rollback did not complete; phase $(sed -n 's/^phase=//p' "$STATE_DIR/state" 2>/dev/null). Old context: $STATE_DIR"
}
cmd_status() {
  if [ -f "$STATE_DIR/state" ]; then sed -e '/^$/d' "$STATE_DIR/state"; else echo "no deployment state in $STATE_DIR"; fi
  if state_load 2>/dev/null && [ -z "${GIVEN[unit]:-}" ] && [ -n "${ST[unit]:-}" ]; then UNIT=${ST[unit]}; fi
  systemctl show -p LoadState,ActiveState,SubState,MainPID,UnitFileState "$UNIT" 2>/dev/null || true
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then "cmd_$CMD"; fi
