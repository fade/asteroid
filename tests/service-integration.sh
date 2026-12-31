#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# Run only inside an explicitly authorised disposable Linux VM, as root:
#   sh tests/service-integration.sh tracer
#
# Required absolute paths:
#   ASTEROID_TRACER_SCOPE        verifier's JSON authorisation and VM identity
#   ASTEROID_TRACER_BUILD_RECORD build owner's JSON candidate provenance
#   ASTEROID_TRACER_CANDIDATE    fresh saved executable, never a wrapper
#   ASTEROID_TRACER_ENVIRONMENT private KEY=value file, not shell code
#   ASTEROID_TRACER_EVIDENCE    existing private evidence directory
#
# Scope JSON schema 1:
#   authorization, expires_utc (ISO 8601 UTC), machine_id, boot_id,
#   disposable=true, isolated_network=true, private_dependencies=true,
#   manager="local-system", root, evidence_directory, environment_sha256,
#   service_user, journal_namespace ("asteroid-tracer-" plus 16 lowercase hex),
#   runtime {work, home, config, cache, data}, allowed_writes (absolute paths),
#   readiness_capture, readiness_sha256, readiness_utc, canaries (nonempty list).
# Allowed writes are in-place content updates only. Pre-create those files;
# links, renames, creates, unlinks, and metadata changes invalidate the run.
# The digest-pinned verifier readiness JSON (schema 1) binds machine_id, boot_id,
# environment_sha256 and captured_utc (= readiness_utc) to a vm_type and a
# storage_source (dedicated ext4/XFS guest block device mounted at root).
# It attests private_storage=true and network_interfaces=["lo"]. Its dependencies
# object has postgresql, icecast and liquidsoap entries: endpoint (127.0.0.1:port),
# protocol (postgresql, http-icecast, liquidsoap-command), outcome="ready",
# private=true and captured_utc. Use real protocol checks, not TCP connects.
# The verifier owns dependency setup and the already active journal namespace.
# This harness does not substitute TCP connects for protocol readiness.
#
# Build record JSON schema 1:
#   fresh_build=true, saved_image_paths_private=true, saved_environment_sha256,
#   source_baseline,
#   source_tree, source_files {relative path: SHA-256}, build_directory,
#   build_inputs (nonempty object), candidate, candidate_sha256, built_utc,
#   rollback, rollback_sha256, rollback_recipe, rollback_recipe_sha256.
# source_files must name at least the six paths the tracer requires; list every
# source or script path that went into the executable to make the record a complete
# build inventory. Build in a fresh
# isolated copy: build-asteroid.lisp saves "./asteroid" and calls -main without
# arguments. There is no supported CLI readiness or no-start flag to invoke.
# Radiance database settings are saved at build time, so the build must use the
# same private environment file and private Radiance configuration as the run.
#
# Python >=3.11 uses only its standard library. Commands have fixed local targets and
# bounded waits. Evidence is private and redacted; no environment file is copied.
# Exit 2 means refusal, 1 means failed observation, and 0 means tracer assertions
# passed. Passing this check does not establish station readiness or shutdown.

set -eu

if [ "$#" -ne 1 ] || [ "$1" != tracer ]; then
  printf '%s\n' 'usage: sh tests/service-integration.sh tracer' >&2
  exit 2
fi

# Refuse before invoking any external command or creating any file.
if [ -z "${ASTEROID_TRACER_SCOPE:-}" ] ||
   [ -z "${ASTEROID_TRACER_BUILD_RECORD:-}" ] ||
   [ -z "${ASTEROID_TRACER_CANDIDATE:-}" ] ||
   [ -z "${ASTEROID_TRACER_ENVIRONMENT:-}" ] ||
   [ -z "${ASTEROID_TRACER_EVIDENCE:-}" ]; then
  printf '%s\n' 'REFUSED: explicit disposable scope, build, candidate, environment, and evidence paths required' >&2
  exit 2
fi

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
exec python3 -I - "$0" <<'PY'
import ctypes
import datetime
import fcntl
import hashlib
import json
import os
import pathlib
import pwd
import re
import signal
import socket
import stat
import struct
import subprocess
import sys
import time
import uuid


class Refusal(Exception):
    pass


def require(test, message):
    if not test:
        raise Refusal(message)


def path(value):
    require(isinstance(value, str) and re.fullmatch(r"/[A-Za-z0-9_./-]+", value),
            "paths must be absolute and contain only plain pathname characters")
    p = pathlib.Path(value)
    require(str(p) == value and ".." not in p.parts and p.resolve() == p,
            "paths must be canonical, without symlinks")
    require(p.exists(), "a required input path is absent")
    return p


def below(p, root):
    return p != root and root in p.parents


def private_file(p):
    s = p.stat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid == 0 and s.st_nlink == 1
            and not s.st_mode & 0o077, "input files must be private root-owned regular files")
    require(s.st_size <= 1048576, "input record exceeds one MiB")


def protected_parents(p):
    for parent in p.parents:
        s = parent.stat()
        require(s.st_uid == 0 and not s.st_mode & 0o022,
                "protected inputs must have root-owned, non-writable parent directories")


def read_json(p):
    private_file(p)
    with p.open(encoding="utf-8") as f:
        value = json.load(f)
    require(isinstance(value, dict) and value.get("schema") == 1,
            "unsupported JSON record schema")
    return value


def digest(p):
    with p.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def matches(p, expected):
    require(isinstance(expected, str) and re.fullmatch(r"[0-9a-f]{64}", expected),
            "missing SHA-256 identity")
    require(digest(p) == expected, "file SHA-256 identity mismatch")


def utc(value):
    require(isinstance(value, str) and value.endswith("Z"), "UTC timestamp required")
    return datetime.datetime.fromisoformat(value[:-1] + "+00:00").timestamp()


def now_utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z")


def recent(value, seconds):
    age = time.time() - utc(value)
    require(0 <= age <= seconds, "stale or future-dated qualification")


COMMAND_ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C.UTF-8"}
SYSTEMCTL = ["systemctl", "--system", "--no-ask-password", "--no-pager"]
captures = []
secrets = []


def redact(text):
    for secret in sorted(set(secrets), key=len, reverse=True):
        text = text.replace(secret, "[REDACTED]")
    return text


def reason(error):
    return str(error) if isinstance(error, Refusal) else type(error).__name__


def sanitized(value):
    if isinstance(value, str):
        return redact(value)
    if isinstance(value, dict):
        return {redact(k): sanitized(v) for k, v in value.items()}
    if isinstance(value, list):
        return [sanitized(v) for v in value]
    return value


def command(args, seconds=5):
    start = time.monotonic()
    try:
        result = subprocess.run(args, env=COMMAND_ENV, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=seconds, check=False)
    except subprocess.TimeoutExpired:
        captures.append({"argv": sanitized(args), "utc": now_utc(), "exit": None,
                         "elapsed_seconds": time.monotonic() - start, "timeout": True})
        raise Refusal("a bounded local command timed out") from None
    require(len(result.stdout) + len(result.stderr) <= 8388608,
            "command output exceeds eight MiB")
    out = result.stdout.decode("utf-8")
    captures.append({"argv": sanitized(args), "exit": result.returncode, "utc": now_utc(),
                     "elapsed_seconds": time.monotonic() - start})
    if args[0] == "journalctl":
        require(not result.stderr, "journal command returned diagnostic output")
    return result.returncode, out


def show(unit, properties):
    rc, out = command(SYSTEMCTL + ["show", unit] +
                      ["--property=" + name for name in properties])
    values = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
    require(rc == 0 or (rc == 1 and values.get("LoadState") == "not-found"),
            "local unit inspection failed")
    return values


def walk_error(error):
    raise error


def snapshot(roots):
    result = {}
    total = 0
    for root in roots:
        for directory, dirs, files in os.walk(root, onerror=walk_error, followlinks=False):
            for name in dirs + files:
                p = pathlib.Path(directory) / name
                s = p.lstat()
                require(not stat.S_ISLNK(s.st_mode), "runtime tree contains a symlink")
                if stat.S_ISDIR(s.st_mode):
                    continue
                require(stat.S_ISREG(s.st_mode), "runtime tree contains a special file")
                require(s.st_nlink == 1, "runtime file has hard-link aliases")
                total += s.st_size
                require(len(result) < 10000 and total <= 536870912,
                        "runtime inventory exceeds its bound")
                result[str(p)] = {"sha256": digest(p), "size": s.st_size,
                                  "mode": stat.S_IMODE(s.st_mode)}
    return result


class WriteMonitor:
    """Allow only content changes at pre-existing, unaliased runtime paths."""
    header = struct.Struct("=iIII")
    # MODIFY, ATTRIB, CLOSE_WRITE, MOVED_FROM/TO, CREATE, DELETE, DELETE/MOVE_SELF
    mutations = 0x00000FCE
    invalid = 0x0000EC00  # self changes, unmount, overflow, ignored
    content = 0x0000000A  # modify, close_write

    def __init__(self, roots, allowed):
        libc = ctypes.CDLL(None, use_errno=True)
        require(hasattr(libc, "inotify_init1") and hasattr(libc, "inotify_add_watch"),
                "runtime write monitor unavailable")
        self.fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
        require(self.fd >= 0, "runtime write monitor unavailable")
        self.dirs = {}
        self.allowed = set(allowed)
        self.count = 0
        self.file_watches = set()
        try:
            pending = list(roots)
            while pending:
                directory = pending.pop()
                wd = libc.inotify_add_watch(self.fd, os.fsencode(directory),
                                            self.mutations | 0x03000000)
                require(wd >= 0 and wd not in self.dirs and len(self.dirs) < 10000,
                        "runtime directory watch incomplete")
                self.dirs[wd] = directory
                with os.scandir(directory) as entries:
                    for entry in entries:
                        s = entry.stat(follow_symlinks=False)
                        if stat.S_ISDIR(s.st_mode):
                            pending.append(pathlib.Path(entry.path))
                            continue
                        require(stat.S_ISREG(s.st_mode) and s.st_nlink == 1,
                                "runtime file must be regular and unaliased")
                        # A link made in another directory changes the inode, but
                        # need not produce an event on this file's parent watch.
                        wd_file = libc.inotify_add_watch(self.fd, os.fsencode(entry.path),
                                                         0x02000004)  # nofollow, attrib
                        require(wd_file >= 0 and wd_file not in self.file_watches
                                and len(self.file_watches) < 10000, "runtime file watch incomplete")
                        self.file_watches.add(wd_file)
        except BaseException:
            os.close(self.fd)
            raise

    def drain(self):
        while True:
            try:
                data = os.read(self.fd, 65536)
            except BlockingIOError:
                return
            require(data, "write monitor closed unexpectedly")
            i = 0
            while i < len(data):
                wd, mask, _, size = self.header.unpack_from(data, i)
                i += self.header.size
                name = os.fsdecode(data[i:i + size].rstrip(b"\0"))
                i += size
                self.count += 1
                require(wd not in self.file_watches, "runtime inode metadata or link count changed")
                require(i <= len(data) and self.count <= 100000 and wd in self.dirs
                        and not mask & (self.invalid | 0x40000000) and name,
                        "runtime monitor incomplete or directory topology changed")
                require(not mask & ~self.content, "runtime file topology or metadata changed")
                require(str(self.dirs[wd] / name) in self.allowed,
                        "unexpected runtime file mutation")


def no_default_route():
    for line in pathlib.Path("/proc/net/route").read_text().splitlines()[1:]:
        fields = line.split()
        require(not (len(fields) >= 4 and fields[1] == "00000000"
                     and int(fields[3], 16) & 1), "guest has an IPv4 default route")
    for line in pathlib.Path("/proc/net/ipv6_route").read_text().splitlines():
        fields = line.split()
        require(not (len(fields) >= 10 and fields[0] == "0" * 32 and fields[1] == "00"
                      and fields[-1] != "lo"), "guest has an IPv6 default route")


def qualify(record, scope, root):
    require(all(record.get(k) == scope[k] for k in
                ("machine_id", "boot_id", "environment_sha256"))
            and record.get("captured_utc") == scope["readiness_utc"],
            "readiness capture does not identify this boot, environment and time")
    recent(record["captured_utc"], 300)
    rc, vm = command(["systemd-detect-virt", "--vm"])
    require(rc == 0 and vm.strip() not in ("", "none")
            and record.get("vm_type") == vm.strip(), "guest VM qualification differs")
    rc, container = command(["systemd-detect-virt", "--container"])
    require(rc == 1 and container.strip() == "none", "container isolation is not a VM")
    require(record.get("network_interfaces") == ["lo"]
            and {name for _, name in socket.if_nameindex()} == {"lo"},
            "guest network must contain only loopback")
    rc, mounts = command(["findmnt", "--raw", "--noheadings", "--submounts",
                          "--mountpoint", str(root), "--output", "TARGET,SOURCE,FSTYPE,FSROOT"])
    fields = mounts.split()
    require(rc == 0 and len(fields) == 4 and fields[0] == str(root)
            and fields[1] == record.get("storage_source") and fields[1].startswith("/dev/")
            and fields[2] in ("ext4", "xfs") and fields[3] == "/"
            and record.get("private_storage") is True,
            "private guest storage mount qualification differs")
    return dependency_deadline(record)


def dependency_deadline(record):
    oldest = utc(record["captured_utc"])
    for service, port, protocol in (("postgresql", 5432, "postgresql"),
                                    ("icecast", 8000, "http-icecast"),
                                    ("liquidsoap", 1234, "liquidsoap-command")):
        row = record["dependencies"][service]
        require(row["endpoint"] == f"127.0.0.1:{port}" and row["protocol"] == protocol
                and row["private"] is True and row["outcome"] == "ready",
                "private dependency protocol qualification differs")
        recent(row["captured_utc"], 300)
        require(utc(row["captured_utc"]) <= utc(record["captured_utc"]),
                "dependency observation postdates readiness capture")
        oldest = min(oldest, utc(row["captured_utc"]))
    return oldest + 300


def validate():
    require(os.geteuid() == 0, "run only as root in the authorised disposable VM")
    inputs = {key: path(os.environ[key]) for key in (
        "ASTEROID_TRACER_SCOPE", "ASTEROID_TRACER_BUILD_RECORD",
        "ASTEROID_TRACER_CANDIDATE", "ASTEROID_TRACER_ENVIRONMENT",
        "ASTEROID_TRACER_EVIDENCE")}
    scope = read_json(inputs["ASTEROID_TRACER_SCOPE"])
    build = read_json(inputs["ASTEROID_TRACER_BUILD_RECORD"])
    for key in ("ASTEROID_TRACER_SCOPE", "ASTEROID_TRACER_BUILD_RECORD",
                "ASTEROID_TRACER_ENVIRONMENT", "ASTEROID_TRACER_CANDIDATE"):
        protected_parents(inputs[key])
    require(scope.get("authorization") and scope.get("manager") == "local-system",
            "explicit local disposable-manager authorisation required")
    require(all(scope.get(key) is True for key in (
        "disposable", "isolated_network", "private_dependencies")),
        "disposable network and private dependency qualification required")
    require(time.time() < utc(scope["expires_utc"]), "disposable authorisation expired")
    require(scope["machine_id"] == pathlib.Path("/etc/machine-id").read_text().strip()
            and scope["boot_id"] == pathlib.Path("/proc/sys/kernel/random/boot_id")
            .read_text().strip(), "VM machine or boot identity mismatch")
    no_default_route()
    root = path(scope["root"])
    require(root.is_dir() and len(root.parts) >= 4 and
            not any(root == pathlib.Path(p) for p in ("/", "/home", "/var", "/srv"))
            and not any(root == pathlib.Path(p) or below(root, pathlib.Path(p))
                        for p in ("/tmp", "/var/tmp")),
            "a dedicated disposable root is required")
    evidence = inputs["ASTEROID_TRACER_EVIDENCE"]
    require(evidence == path(scope["evidence_directory"]) and below(evidence, root),
            "evidence directory is not within the authorised root")
    require(evidence.is_dir() and evidence.stat().st_uid == 0
            and not evidence.stat().st_mode & 0o077, "evidence directory must be private")
    protected_parents(evidence / "capture")
    env_file = inputs["ASTEROID_TRACER_ENVIRONMENT"]
    private_file(env_file)
    matches(env_file, scope["environment_sha256"])
    canaries = scope["canaries"]
    require(isinstance(canaries, list) and canaries and
            all(isinstance(s, str) and 16 <= len(s) <= 256 for s in canaries),
            "explicit synthetic canaries required")
    secrets.extend(canaries)
    environment = {}
    permitted = {"ASTEROID_DB_HOST", "ASTEROID_DB_PORT", "ASTEROID_DB_NAME",
                 "ASTEROID_DB_USER", "ASTEROID_DB_PASSWORD", "STATION_URL",
                 "ASTEROID_STREAM_URL", "ASTEROID_DEBUG"}
    for line in env_file.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        key, separator, value = line.partition("=")
        require(separator and key in permitted and key not in environment
                and value and re.fullmatch(r"[A-Za-z0-9_:/.,@+-]+", value),
                "environment must contain unique allowlisted plain KEY=value entries")
        environment[key] = value
    require(environment.get("ASTEROID_DB_HOST") == "127.0.0.1"
            and environment.get("ASTEROID_DB_PORT") == "5432",
            "both database clients must use the private local PostgreSQL port")
    require(all(environment.get(k) for k in (
        "ASTEROID_DB_NAME", "ASTEROID_DB_USER", "ASTEROID_DB_PASSWORD")),
        "explicit private database identity required")
    require(environment.get("STATION_URL") == "http://127.0.0.1:8080"
            and environment.get("ASTEROID_STREAM_URL") == "http://127.0.0.1:8000"
            and environment.get("ASTEROID_DEBUG") == "nil",
            "only fixed loopback HTTP endpoints and disabled debugger are permitted")
    require(len(environment["ASTEROID_DB_PASSWORD"]) >= 16,
            "a distinct disposable database password is required")
    require(environment["ASTEROID_DB_PASSWORD"] in canaries,
            "canaries must include the actual disposable database password")
    secrets.append(environment["ASTEROID_DB_PASSWORD"])
    readiness = path(scope["readiness_capture"])
    require(below(readiness, evidence), "readiness capture must be in the evidence directory")
    private_file(readiness)
    require(readiness.stat().st_size > 0, "empty dependency qualification")
    matches(readiness, scope["readiness_sha256"])
    protected_parents(readiness)
    ready_until = qualify(read_json(readiness), scope, root)
    namespace = scope["journal_namespace"]
    require(re.fullmatch(r"asteroid-tracer-[0-9a-f]{16}", namespace),
            "a dedicated test journal namespace is required")
    rc, _ = command(SYSTEMCTL + ["is-active", "systemd-journald@" + namespace + ".service"])
    require(rc == 0, "verifier must qualify and activate the private journal namespace first")
    account = pwd.getpwnam(scope["service_user"])
    require(account.pw_uid > 0 and account.pw_gid > 0, "service account must be unprivileged")
    runtime = {key: path(scope["runtime"][key])
               for key in ("work", "home", "config", "cache", "data")}
    roots = list(runtime.values())
    require(len(set(roots)) == len(roots)
            and all(p.is_dir() and below(p, root) and p.stat().st_uid == account.pw_uid
                    and not p.stat().st_mode & 0o022 for p in roots)
            and not any(below(a, b) for a in roots for b in roots if a != b),
            "runtime directories must be separate private service-owned trees")
    require(not any(below(evidence, p) or below(p, evidence) for p in roots),
            "evidence and runtime trees must be separate")
    allowed = scope["allowed_writes"]
    require(isinstance(allowed, list) and all(
        isinstance(s, str) and any(below(pathlib.Path(s), p) for p in roots)
        and not re.search(r"(?i)(?:\.log(?:\.|$)|cl-cron)", s) for s in allowed),
        "allowed writes must be explicit runtime files, never log files")
    candidate = inputs["ASTEROID_TRACER_CANDIDATE"]
    require(build.get("fresh_build") is True and build.get("saved_image_paths_private") is True
            and isinstance(build.get("build_inputs"), dict) and build["build_inputs"],
            "fresh isolated build provenance required")
    require(build["saved_environment_sha256"] == scope["environment_sha256"],
            "saved database configuration must use the qualified private build environment")
    require(re.fullmatch(r"[0-9a-f]{40}", build["source_baseline"]),
            "source baseline identity required")
    require(candidate == path(build["candidate"]) and below(candidate, root),
            "candidate path does not match the build record")
    build_dir = path(build["build_directory"])
    source = path(build["source_tree"])
    require(below(build_dir, root) and (source == build_dir or below(source, build_dir))
            and not any(candidate == p or below(candidate, p)
                        or source == p or below(source, p) or below(p, source) for p in roots),
            "candidate and isolated build paths must be outside writable runtime trees")
    recent(build["built_utc"], 86400)
    s = candidate.stat()
    require(stat.S_ISREG(s.st_mode) and s.st_uid == 0 and s.st_nlink == 1
            and s.st_mode & 0o111 and not s.st_mode & 0o222,
            "candidate must be a read-only root-owned executable")
    with candidate.open("rb") as f:
        require(f.read(4) == b"\x7fELF", "candidate must be an actual ELF executable")
    matches(candidate, build["candidate_sha256"])
    files = build["source_files"]
    required = {"operational-events.lisp", "asteroid.asd", "asteroid.lisp",
                "asteroid-tests.asd", "tests/operational-events.lisp",
                "tests/service-integration.sh"}
    require(isinstance(files, dict) and required <= files.keys(),
            "complete changed-source digest set required")
    for name, sha in files.items():
        require(isinstance(name, str) and not pathlib.Path(name).is_absolute()
                and ".." not in pathlib.Path(name).parts, "invalid source-relative path")
        matches(path(str(source / name)), sha)
    matches(path(str(pathlib.Path(sys.argv[1]).resolve())),
            files["tests/service-integration.sh"])
    rollback = path(build["rollback"])
    recipe = path(build["rollback_recipe"])
    protected_parents(rollback)
    protected_parents(recipe)
    require(below(rollback, root) and below(recipe, root) and rollback != candidate
            and not os.path.samefile(rollback, candidate)
            and not any(rollback == p or below(rollback, p) or recipe == p or below(recipe, p)
                        for p in roots)
            and rollback.stat().st_uid == 0 and recipe.stat().st_uid == 0
            and not rollback.stat().st_mode & 0o222
            and not recipe.stat().st_mode & 0o222, "distinct read-only rollback inputs required")
    matches(rollback, build["rollback_sha256"])
    matches(recipe, build["rollback_recipe_sha256"])
    # Refuse occupied station ports; do not inspect or terminate their owners.
    for port in (8080, 4009):
        with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as listener:
            listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            listener.bind(("::", port))
    return inputs, scope, build, runtime, account, environment, ready_until


def verify_journal_value(value):
    if isinstance(value, dict):
        for key, item in value.items():
            verify_journal_value(key)
            verify_journal_value(item)
    elif isinstance(value, list):
        if all(type(n) is int and 0 <= n <= 255 for n in value):
            raw = bytes(value)
            require(not any(s.encode() in raw for s in secrets),
                    "credential or canary in binary journal field")
        else:
            for item in value:
                verify_journal_value(item)
    elif isinstance(value, str):
        require(not any(s in value for s in secrets), "credential or canary in journal field")


def summarize_journal(records):
    require(records is not None, "no complete post-stop invocation query")
    nonmatching = {"journal_stream": 0, "other_transport": 0}
    events = []
    for row in records:
        if re.search(r"(?:^| )event=station\.starting(?: |$)", row["MESSAGE"]):
            events.append(row)
        else:
            category = "journal_stream" if row.get("_TRANSPORT") == "stdout" else "other_transport"
            nonmatching[category] += 1
    return events, {"final_query_row_count": len(records), "nonmatching_rows": nonmatching,
                    "actual_event_count": len(events),
                    "observation": "record-present" if events else "missing-record"}


def execute(inputs, scope, build, runtime, account, environment, ready_until):
    unit = "asteroid-tracer-" + uuid.uuid4().hex + ".service"
    description = "Asteroid disposable tracer " + unit[:-8]
    namespace = scope["journal_namespace"]
    lock = os.open(inputs["ASTEROID_TRACER_EVIDENCE"] / "tracer.lock",
                   os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    evidence = inputs["ASTEROID_TRACER_EVIDENCE"] / unit[:-8]
    evidence.mkdir(mode=0o700)
    start = time.monotonic()
    result = {"status": "failed", "started_utc": now_utc(), "unit": unit,
              "namespace": namespace, "host": socket.gethostname(),
              "machine_id": scope["machine_id"], "boot_id": scope["boot_id"],
              "authorization": scope["authorization"], "verifier_uid": os.geteuid(),
              "service_uid": account.pw_uid, "candidate": str(inputs["ASTEROID_TRACER_CANDIDATE"]),
              "candidate_sha256": build["candidate_sha256"],
              "source_baseline": build["source_baseline"], "source_files": build["source_files"],
              "build_record_sha256": digest(inputs["ASTEROID_TRACER_BUILD_RECORD"]),
              "scope_sha256": digest(inputs["ASTEROID_TRACER_SCOPE"]),
              "readiness_sha256": scope["readiness_sha256"],
              "expected_event_count": 1, "observation": "not-observed", "actual_event_count": None,
              "final_query_row_count": None, "nonmatching_rows": None}
    roots = list(runtime.values())
    monitor = None
    before = None
    invocation = None
    launched = False
    observed_pid = None
    records = None
    evidence_rows = []

    def journal():
        rc, text = command(["journalctl", "--namespace=" + namespace, "_SYSTEMD_UNIT=" + unit,
                            "_SYSTEMD_INVOCATION_ID=" + invocation,
                            "--output=json", "--all", "--no-pager", "--lines=5001"])
        require(rc == 0, "namespaced journal query failed")
        rows = [json.loads(line) for line in text.splitlines() if line]
        require(len(rows) <= 5000, "journal record bound exceeded; capture incomplete")
        for row in rows:
            require(isinstance(row, dict) and row.get("_SYSTEMD_UNIT") == unit
                    and row.get("_SYSTEMD_INVOCATION_ID") == invocation,
                    "journal row is outside the verified invocation")
            verify_journal_value(row)
            require(isinstance(row.get("MESSAGE"), str), "non-text journal message")
        return rows

    try:
        for args in (["systemctl", "--version"], ["journalctl", "--version"]):
            rc, text = command(args)
            version = re.match(r"systemd ([0-9]+)\b", text)
            require(rc == 0 and version, "version qualification failed")
            result[args[0] + "_version"] = version[1]
        require(show(unit, ("LoadState",)).get("LoadState") == "not-found",
                "generated test unit already exists")
        matches(inputs["ASTEROID_TRACER_CANDIDATE"], build["candidate_sha256"])
        matches(inputs["ASTEROID_TRACER_ENVIRONMENT"], scope["environment_sha256"])
        props = {
            "Description": description,
            "User": account.pw_name, "Group": str(account.pw_gid),
            "WorkingDirectory": str(runtime["work"]), "StandardInput": "null",
            "StandardOutput": "journal", "StandardError": "journal",
            "LogNamespace": namespace, "Restart": "no", "RuntimeMaxSec": "40s",
            "TimeoutStartSec": "10s", "TimeoutStopSec": "5s", "KillMode": "control-group",
            "NoNewPrivileges": "yes", "ProtectSystem": "strict", "ProtectHome": "read-only",
            "ReadWritePaths": " ".join(map(str, roots)), "UMask": "0077",
            "TemporaryFileSystem": "/tmp:ro /var/tmp:ro",
            "PrivateDevices": "yes", "InaccessiblePaths": "-/dev/shm -/dev/mqueue",
            "RestrictAddressFamilies": "AF_UNIX AF_INET AF_INET6",
            "IPAddressDeny": "any", "IPAddressAllow": "localhost",
            "UnsetEnvironment": "HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy",
        }
        environment.update({"HOME": str(runtime["home"]), "XDG_CONFIG_HOME": str(runtime["config"]),
                            "XDG_CACHE_HOME": str(runtime["cache"]),
                            "XDG_DATA_HOME": str(runtime["data"]),
                            "ASTEROID_ROOT": str(runtime["work"]), "ASTEROID_LOG_LEVEL": "info",
                            "PATH": COMMAND_ENV["PATH"], "LANG": "C.UTF-8",
                            "NO_PROXY": "127.0.0.1,localhost,::1"})
        args = ["systemd-run", "--system", "--no-ask-password",
                "--service-type=exec", "--unit=" + unit]
        args += ["--property=" + key + "=" + value for key, value in props.items()]
        # Do not put credentials in process arguments; pass the validated file.
        args += ["--property=EnvironmentFile=" + str(inputs["ASTEROID_TRACER_ENVIRONMENT"])]
        args += ["--setenv=" + key + "=" + value for key, value in environment.items()
                 if key not in ("ASTEROID_DB_PASSWORD", "ASTEROID_DB_USER", "ASTEROID_DB_NAME")]
        args += [str(inputs["ASTEROID_TRACER_CANDIDATE"])]
        monitor = WriteMonitor(roots, scope["allowed_writes"])
        before = snapshot(roots)
        monitor.drain()
        require(time.time() < min(ready_until, utc(scope["expires_utc"])),
                "qualification or authorisation expired before launch")
        # The generated UUID unit name is unique; cleanup after a timed-out start reply
        # acts only on a unit whose description matches and, when reported, whose
        # invocation ID matches.
        launched = True
        rc, _ = command(args, 10)
        require(rc == 0, "transient candidate unit was not accepted")
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            monitor.drain()
            properties = ("MainPID", "InvocationID", "ActiveState")
            state = show(unit, properties)
            if state.get("ActiveState") in ("failed", "inactive"):
                break
            if state.get("ActiveState") == "active":
                pid = int(state.get("MainPID", "0"))
                current = state.get("InvocationID", "")
                require(pid > 0 and re.fullmatch(r"[0-9a-f]{32}", current) and int(current, 16),
                        "active unit lacks a child invocation identity")
                require(invocation is None or (current, pid) == (invocation, observed_pid),
                        "candidate identity changed during observation")
                if invocation is None:
                    proc = pathlib.Path("/proc") / str(pid)
                    candidate = inputs["ASTEROID_TRACER_CANDIDATE"]
                    with (proc / "exe").open("rb") as f:
                        require(os.path.samestat(os.fstat(f.fileno()), candidate.stat())
                                and hashlib.file_digest(f, "sha256").hexdigest()
                                == build["candidate_sha256"], "running executable mismatch")
                    proc_stat = (proc / "stat").read_text()
                    require(int(proc_stat[proc_stat.rfind(")") + 2:].split()[4]) == 0,
                            "candidate has a controlling terminal")
                    require(show(unit, properties) == state and (proc / "exe").resolve() == candidate
                            and time.monotonic() < deadline, "candidate identity was not stable")
                    invocation, observed_pid = current, pid
                    result.update({"invocation_id": invocation, "child_pid": observed_pid,
                                   "child_executable_verified": True, "controlling_terminal": False})
                if any("event=station.starting" in r["MESSAGE"] for r in journal()):
                    break
            time.sleep(0.25)
        require(invocation and observed_pid, "running candidate child identity was not observed")
    except (Refusal, OSError, ValueError, KeyError, TypeError) as error:
        result["failure"] = reason(error)
    finally:
        if launched:
            try:
                state = show(unit, ("InvocationID", "LoadState", "Description"))
                if state.get("LoadState") != "not-found":
                    require(state.get("Description") == description,
                            "unit ownership marker differs; cleanup refused")
                    require(invocation is None or state.get("InvocationID") == invocation,
                            "unit invocation changed; cleanup refused")
                    rc, _ = command(SYSTEMCTL + ["stop", unit], 10)
                    require(rc == 0, "test unit stop failed")
                    state = show(unit, ("ActiveState", "LoadState"))
                    require(state.get("LoadState") == "not-found"
                            or state.get("ActiveState") in ("inactive", "failed"),
                            "test unit is still active")
                    if state.get("LoadState") != "not-found":
                        rc, _ = command(SYSTEMCTL + ["reset-failed", unit])
                        require(rc == 0, "test unit state cleanup failed")
                if invocation is not None:
                    rc, _ = command(["journalctl", "--namespace=" + namespace, "--sync"])
                    require(rc == 0, "namespaced journal synchronisation failed")
                    records = journal()
            except (Refusal, OSError, ValueError) as error:
                result["cleanup_failure"] = reason(error)
                result.setdefault("failure", reason(error))
        try:
            require(monitor is not None and before is not None, "runtime monitor unavailable")
            monitor.drain()
            after = snapshot(roots)
            changed = sorted(k for k in before.keys() | after.keys()
                             if before.get(k) != after.get(k))
            unexpected = [k for k in changed if k not in scope["allowed_writes"]]
            result.update({"file_mutations": monitor.count, "files_before": before, "files_after": after,
                           "changed_files": changed, "unexpected_files": unexpected})
            require(not unexpected, "unexpected file side effects, including possible file logs")
        except (Refusal, OSError, ValueError) as error:
            result.setdefault("failure", reason(error))
        finally:
            if monitor is not None:
                os.close(monitor.fd)
        try:
            events, summary = summarize_journal(records)
            result.update(summary)
            require(len(events) == 1, "expected exactly one startup event")
            event = events[0]
            require(event["MESSAGE"] ==
                    "severity=info component=station event=station.starting reason=startup",
                    "startup event fields or encoding differ")
            require(str(event.get("__REALTIME_TIMESTAMP", "")).isdigit(),
                    "journal timestamp is missing")
            require(event.get("_TRANSPORT") == "stdout" and event.get("_PID") == str(observed_pid),
                    "startup record is not attributed to the verified child journal stream")
            evidence_rows.append({k: event[k] for k in ("MESSAGE", "__REALTIME_TIMESTAMP",
                                  "_SYSTEMD_UNIT", "_SYSTEMD_INVOCATION_ID", "_PID", "_TRANSPORT")})
            require(not result.get("failure") and not result.get("cleanup_failure"),
                    "candidate or cleanup verification failed")
            result["status"] = "passed"
        except (Refusal, OSError, ValueError, KeyError) as error:
            result.setdefault("failure", reason(error))
        result["finished_utc"] = now_utc()
        result["elapsed_seconds"] = time.monotonic() - start
        for name, value in (("result.json", result), ("commands.json", captures),
                            ("journal.json", evidence_rows)):
            target = evidence / name
            with target.open("x", encoding="utf-8") as f:
                json.dump(sanitized(value), f, indent=2)
                f.write("\n")
            target.chmod(0o600)
        os.close(lock)
    print("PASS" if result["status"] == "passed" else "FAIL", redact(str(evidence)))
    return 0 if result["status"] == "passed" else 1


def interrupted(signum, frame):
    raise Refusal("tracer interrupted")


signal.signal(signal.SIGTERM, interrupted)
signal.signal(signal.SIGINT, interrupted)
try:
    require(sys.version_info >= (3, 11), "Python 3.11 or newer required")
    sys.exit(execute(*validate()))
except (Refusal, OSError, ValueError, KeyError, TypeError) as error:
    print("REFUSED:", redact(reason(error)), file=sys.stderr)
    sys.exit(2)
PY
