# gamecrash

Low-level crash & hang diagnostics for Linux gaming rigs (built and tested on
Pop!_OS / Ubuntu, NVIDIA + Proton). It runs continuously as a hardened systemd
service, keeps a rolling event ring in RAM, persists a dump when something goes
wrong, and survives a hard reboot so the evidence is waiting for you afterward.

Its headline capability is the case other tools miss: a **silent freeze** —
where the screen locks, the GPU goes idle, and *nothing* is written to the
kernel log because the deadlock is up in userspace (the game's render thread,
the proprietary GPU driver, or the compositor).

---

## What makes this different from existing GPU troubleshooting tools

Most GPU tools assume the failure announces itself — a kernel panic, a driver
`Xid`, a process that crashes and leaves a coredump. They also assume **you're
there to run them**. A hard lockup breaks both assumptions: there's often no
logged error, and you can't open a terminal to collect anything.

| Tool / approach | What it does | The gap gamecrash fills |
|---|---|---|
| `nvidia-smi`, `nvtop` | Live GPU monitor | Snapshot only; nothing persists, nothing survives a lockup, no pre-crash history |
| `nvidia-bug-report.sh` | Big one-shot collector | You run it *after* rebooting — it cannot capture the moment of the freeze or the stuck threads, which are already gone |
| MangoHud / GOverlay | Per-frame FPS/frametime overlay | In-process to the game, dies with it; no kernel/driver/system context; no persistence |
| `dmesg` / `journalctl` | Kernel log | A **silent userspace hang logs nothing** — the exact case here; and an in-dump dmesg is a frozen snapshot that misses anything after it |
| kdump / systemd-coredump / ABRT | Panic & coredump capture | A freeze is neither a panic nor a crash — no oops, no coredump, so these never fire |
| GreenWithEnvy / LACT / vendor panels | Tuning & monitoring | Not crash forensics |
| raw `bpftrace` / `perf` | Powerful kernel tracing | You must know what to trace, run it by hand, and it doesn't persist, survive reboot, or correlate with GPU state |

What gamecrash does that the above don't, in one place:

1. **Detects the silent hang.** A heuristic flags the precise signature of a
   userspace render/display deadlock — GPU idle (0% util, single‑digit watts)
   for several samples *while a game is alive and still holding gigabytes of
   VRAM* — and turns it into a real, captured event. This is the failure mode
   that leaves no kernel log line, and it's the reason this project exists.
2. **Is always on and survives the lockup.** A continuous in‑RAM ring holds the
   pre‑crash window, flushed to tmpfs every couple of seconds, persisted to disk
   on any trigger, and recoverable across reboot via pstore, persistent
   journald, and a startup "rescue" of the last pre‑reboot snapshot. You don't
   have to be present or remember to start anything.
3. **Correlates kernel + GPU + userspace on one timeline.** eBPF for the
   vendor‑neutral kernel paths (scheduler, block I/O, memory, DRM scheduler);
   userspace watchers for the proprietary NVIDIA stack that eBPF can't see;
   `nvidia-smi` sampling for GPU state; and per‑thread `wchan`/stacks of the
   stuck processes. Other tools each cover a single layer.
4. **Captures the volatile evidence a reboot destroys.** On a graphics‑hang
   trigger it snapshots the game's and compositor's per‑thread `wchan` and stack
   frames — which thread is blocked on what, *right then*. `nvidia-bug-report.sh`
   can't get this because by the time you run it the machine has rebooted.
5. **Reasons, not just collects.** `gamecrash-evaluate` distinguishes kernel
   panic vs logged GPU fault vs silent hang vs thermal/OOM, flags the
   stale‑dmesg trap, and tells you what to run next — it encodes the diagnostic
   playbook instead of leaving you a pile of logs.
6. **Hardened and low‑overhead.** Runs locked‑down under systemd, writes dumps
   atomically at mode 0600 with an allowlist of trigger types and no shell
   interpolation, and keeps its ring on tmpfs so it doesn't perturb the very
   latency it's measuring.

gamecrash is meant to **complement** the tools above — keep MangoHud and
`nvidia-smi` around — by covering the freeze they can't.

---

## How it works — three layers of crash survivability

1. **RAM ring.** `/run/gamecrash/live.log` holds ~50k recent event lines
   (systemd `RuntimeDirectory=`, tmpfs, 0700 root:root), flushed every ~2s.
   Negligible disk I/O during normal play.
2. **Trigger dumps.** On any noteworthy event — a `!!` line from the kernel
   trace, a GPU/DRM/stall message, or the silent‑hang heuristic — the whole
   ring plus point‑in‑time context (dmesg tail, PSI pressure, meminfo,
   `nvidia-smi`, and on a graphics hang the stuck threads' stacks) is written to
   `/var/log/gamecrash/*.log`.
3. **Across reboot.** A hard lockup is recovered from `/sys/fs/pstore` (kernel's
   last words, if it panicked), persistent `journalctl -k -b -1` (the previous
   boot's log), the periodic dumps, and — new in v3 — an automatic rescue, on
   the next boot, of the last snapshot written before the reboot into a
   protected `crashes/` directory that rotation never evicts.

---

## What it detects

- **Kernel‑visible stalls (vendor‑neutral, via eBPF):** runqueue latency
  ("stutter"), slow block I/O, memory reclaim/OOM, DRM‑scheduler submission
  gaps, and high‑priority process exits. Thresholds emit `!! STALL`,
  `!! SLOW_IO`, `!! OOM_KILL`, etc.
- **GPU & kernel driver messages (via the kernel‑log watcher):** NVRM `Xid`
  errors, DRM flip‑timeouts (`Flip event timeout on head N`),
  `nvidia-drm`/`amdgpu`/`i915` `*ERROR*` lines, and kernel stall watchdogs
  (soft lockup, RCU stall, `hung_task`).
- **Silent render/display hangs (the heuristic):** GPU idle while a game holds
  VRAM → `GPU_IDLE_HANG`, with userspace thread stacks attached.
- **Thermal:** GPU temperature crossing a threshold → `GPU_HOT`.

---

## Components

| File | Purpose |
|---|---|
| `gamecrash-trace.bt` | Vendor‑neutral bpftrace probes (scheduler / block I/O / memory / DRM scheduler). Per‑probe comments explain what & why. |
| `gamecrash-collector` | The daemon: RAM ring, kernel‑log watcher, nvidia‑smi sampler + silent‑hang heuristic, trigger dumps, rotation, pre‑reboot rescue. |
| `gamecrash-evaluate` | One‑shot analyzer: post‑mortem of the last crash **or** live capture of an ongoing hang. Self‑documenting (`-h` prints the full playbook). |
| `gamecrash-report` | Broad after‑crash archive: assembles every source into one markdown report (+ optional `tar.gz`). |
| `gamecrash.service` | Hardened systemd unit. |
| `gamecrash.logrotate` | logrotate policy for `/var/log/gamecrash/*.log`. |
| `install.sh` | Installer (bpftrace script also embedded as a fallback). |
| `SECURITY.md` | Threat model, hardening notes, verification commands. |

`gamecrash-evaluate` vs `gamecrash-report`: the **evaluator** is the opinionated
forensic tool you reach for first (it reasons about silent hangs and can capture
live state); the **report** is the kitchen‑sink archive you attach when asking
someone else for help.

---

## Install

```bash
sudo ./install.sh
sudo systemctl enable --now gamecrash.service
```

Verify it's running and hardened:

```bash
systemctl status gamecrash.service
sudo journalctl -u gamecrash.service -b | grep "silent-hang heuristic"   # confirms this build is live
systemd-analyze security gamecrash.service
```

To hot‑swap a new build without a full reinstall:

```bash
sudo install -m 0755 ./gamecrash-collector /usr/local/bin/gamecrash-collector
sudo install -m 0755 ./gamecrash-evaluate  /usr/local/bin/gamecrash-evaluate
sudo systemctl restart gamecrash.service
```

---

## Using it

**After a crash and reboot** — get an annotated verdict:

```bash
sudo gamecrash-evaluate            # finds the crash dump, explains what it shows
sudo gamecrash-evaluate --list     # boot history + dump inventory
```

**During a freeze** — run this over SSH from another machine (the kernel is
usually still alive even though the screen is frozen). This is the single most
valuable thing you can do to catch the cause:

```bash
sudo gamecrash-evaluate --live
```

**Full archive to share:**

```bash
sudo gamecrash-report --bundle     # → /var/log/gamecrash/reports/…
```

### Strongly recommended: enable full SysRq

So that, during a freeze, the kernel can dump every blocked thread's stack to
the log (`gamecrash-evaluate --live` will trigger it for you):

```bash
echo "kernel.sysrq=1" | sudo tee /etc/sysctl.d/99-sysrq.conf && sudo sysctl --system
```

---

## Configuration

Tune without editing code via environment (e.g. in a systemd drop‑in):

- `GAMECRASH_GAME_PATTERNS` — comma‑separated regexes for your game processes
  (e.g. `"Warhammer,Cyberpunk"`). Defaults target the Proton/Wine/Steam stack.
- `GAMECRASH_COMPOSITOR_PATTERNS` — regexes for your compositor (COSMIC, GNOME,
  KDE, sway, Hyprland, Xorg/Xwayland, … are covered by default).

Thresholds and retention live as constants at the top of `gamecrash-collector`:
the silent‑hang gate (`GPU_IDLE_POWER_W`, `GPU_IDLE_SAMPLES`,
`GPU_VRAM_HELD_MB`), the temperature trigger, the sample/flush intervals, and
the separate dump‑retention caps (`MAX_PERIODIC_DUMPS`, `MAX_EVENT_DUMPS`,
`MAX_CRASH_DUMPS` and their age limits — periodics and real triggers are aged
independently so routine baselines can never evict a real crash dump).

---

## Reading a crash (the short playbook)

A hard lockup is almost always one of four shapes; the tools above tell them
apart:

1. **Kernel panic** — `pstore` has files; the previous‑boot log ends mid‑oops.
2. **Logged GPU fault** — an `Xid`, flip‑timeout, or GPU reset in the log.
3. **Silent render hang** — *nothing* in the kernel log near the freeze, yet the
   GPU dropped to idle while the game still held VRAM. The deadlock is in
   userspace; check the captured thread stacks (`wchan`).
4. **Thermal / power / OOM** — GPU near throttle temp, a power excursion, or an
   OOM kill.

**The stale‑dmesg trap:** a dump's embedded `dmesg` is frozen at dump time. If
the freeze happened after the last dump, that dmesg is stale and won't contain
the cause — the window survives only in persistent journald
(`journalctl -k -b -1`). `gamecrash-evaluate` checks for this automatically and
prints a SILENT HANG verdict when it sees it.

---

## Requirements & limitations

- **Linux, root, and `bpftrace`** with a kernel exposing the standard
  tracepoints. The trace script self‑filters probes the running kernel lacks, so
  it won't abort on a missing tracepoint.
- **The silent‑hang heuristic needs `nvidia-smi`** (NVIDIA). On AMD/Intel you
  still get all the kernel‑side coverage (including DRM error/timeout and stall
  detection); an equivalent idle heuristic for those GPUs isn't implemented yet.
- `mesa-utils` (for `glxinfo`) and optionally `atop` and MangoHud enrich the
  report if present.
- This is a **diagnostic** aid, not a fix. It tells you *what* and *where*; the
  remedies for a userspace render hang are typically a GPU driver update, a
  different Proton/DXVK version, or a fullscreen‑mode change.

See `SECURITY.md` for the full threat model and verification steps.
