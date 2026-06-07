# gamecrash — Security Notes

## Threat model

gamecrash runs as root, traces kernel events, and writes to disk. The
relevant adversaries on a personal gaming box:

1. **An unprivileged local user account** (e.g. a kid's account on the
   family PC, an SSH guest, a service account).
2. **A compromised process running as the gaming user** — a Wine prefix
   that loaded malicious code, a browser exploit, a game with a vuln in
   its anti-cheat. These run with the user's privileges and have full
   access to world-writable directories.

Remote attackers without prior code execution are out of scope; the
service does not open any network sockets.

## What v2 fixes vs v1

| # | Severity | Issue | Fix |
|---|----------|-------|-----|
| 1 | High | `/dev/shm/gamecrash/` could be pre-created as an attacker-owned dir with `live.tmp` symlinked to `/etc/shadow`; root's `write_text()` would follow the symlink and truncate the target. | Dropped `/dev/shm` entirely. State now lives in `/run/gamecrash/` via systemd `RuntimeDirectory=`, created at every service start with mode 0700 root:root. |
| 2 | High | Same attack on default `/tmp/gamecrash-report-*` output paths in the report tool. | Default output moved to `/var/log/gamecrash/reports/` (root-owned, 0700). `/tmp` is no longer touched. |
| 3 | High | `Path("/tmp/pstore-copy-{ts}").mkdir(exist_ok=True)` accepted attacker-pre-created dirs for staging sensitive pstore contents. | Uses `tempfile.mkdtemp(dir=REPORTS_DIR, ...)` — random name, secure parent, mode 0700 by default. |
| 4 | Medium | `/var/log/gamecrash/` grew without bound. | Two layers: (a) logrotate config at `/etc/logrotate.d/gamecrash` (weekly, 4 rotations, 50M cap); (b) in-process safety-net rotation in the collector (max 200 dumps, 30 day max age, checked every 10 min). |
| 5 | Medium | Dumps written with default umask perms (typically world-readable). | All file writes go through `secure_write_atomic()` which sets mode 0600 explicitly. |
| 6 | Medium | `install.sh` did `sed -i` on `/etc/systemd/journald.conf` with no backup. | Now creates a timestamped backup before editing, and skips edits that are already in place. |
| 7 | Low | `bash -c f"atop -r {latest} ..."` had latent shell-injection if `/var/log/atop/` ever became writable to non-root. | Replaced all `bash -c` pipelines with a `run_pipeline()` helper that uses proper argv lists. |
| 8 | Low | systemd unit had minimal hardening. | Added `PrivateTmp=yes`, `ProtectHome=yes`, `ProtectSystem=full`, `LockPersonality`, `RestrictRealtime`, `RestrictNamespaces`, `RestrictSUIDSGID`, `SystemCallArchitectures=native`, `ProtectHostname`, `ProtectClock`. |
| 9 | Low | Trigger threads were spawned before checking cooldown, so cascading failures spawned and discarded many threads. | Cooldown check moved into `dump_trigger()` (with its own lock) before the thread is created. |
| 10 | Low | `re.match(r"!!\s*(\S+)", line)` accepted arbitrary non-whitespace as a trigger label. In theory a process could rename itself to inject a fake trigger via the `comm=` field. | Trigger parsing now requires `^!! [A-Z_]+` *and* the label must be in a whitelist (`KNOWN_TRIGGERS`). |

## Defense-in-depth additions

Even though running as root makes most of these no-ops, they limit the
blast radius if `bpftrace` or the collector ever has a vuln:

- `verify_secure_dir()` runs at startup. If `/run/gamecrash` or
  `/var/log/gamecrash` somehow has wrong ownership, mode, or has been
  replaced with a symlink, the collector refuses to start with a
  loud `FATAL:` message instead of operating in an unsafe state.
- All writes use `tempfile.mkstemp()` + `os.rename()`, so even if a
  directory permission regression sneaks in, the write itself does
  not follow symlinks.
- Trigger dump filenames go through a strict allowlist plus character
  substitution plus length clamp.
- Symlinks in input directories are skipped on read (defensive).

## Residual risk

These remain by design:

- **Running as root.** Required for BPF and dmesg/pstore access on
  most kernels. Cannot be eliminated without significant rework.
- **bpftrace itself is privileged code** loaded into the kernel.
  A bug in bpftrace or in our `.bt` script could in principle cause
  trouble. The script is short and uses only well-known tracepoints.
- **Reports may contain mildly sensitive information** (process names,
  paths, memory state, hardware IDs). Files are mode 0600 — root-only
  — but if you share a bundle externally, review the contents first.
- **NVIDIA proprietary driver remains opaque** to our tracing; the
  report tool only sees what it logs to dmesg.

## How to verify the hardening works

After install, with the service running:

```bash
# Should be 0700, root:root, no symlinks anywhere in the chain
sudo ls -lad /run/gamecrash /var/log/gamecrash /var/log/gamecrash/reports

# Try the prepositioning attack (as a normal user) — must fail
ln -s /etc/shadow /run/gamecrash/live.tmp 2>&1   # EACCES (perm denied)

# Verify dump file modes
sudo ls -l /var/log/gamecrash/*.log | head      # should all be -rw-------

# Verify the systemd hardening is in effect
systemd-analyze security gamecrash.service
```

`systemd-analyze security` will give a score; you should see most
hardening rules check off "✓".
