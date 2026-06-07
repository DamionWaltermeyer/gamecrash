#!/usr/bin/env bash
# gamecrash installer — Pop!_OS / Ubuntu 22.04+
#
# Looks for source files in the same directory as this script. If
# gamecrash-trace.bt is missing, the embedded copy below is used.
# Accepts canonical names or '-v2' / '-v3' suffixed variants.
#
# Run as root from anywhere:
#     sudo ./install.sh

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo $0" >&2
    exit 1
fi

SRC="$(cd "$(dirname "$0")" && pwd)"
BIN=/usr/local/bin
SVC=/etc/systemd/system
DOC=/usr/local/share/doc/gamecrash
LOGROTATE=/etc/logrotate.d

# ----------------------------------------------------------------------
# Embedded fallback for gamecrash-trace.bt
# Wrapped in a quoted heredoc so bash doesn't try to parse the body.
# ----------------------------------------------------------------------
emit_embedded_bpftrace() {
    cat <<'__GAMECRASH_TRACE_BT__'
#!/usr/bin/env bpftrace
/*
 * gamecrash-trace.bt — low-overhead crash precursor instrumentation
 *
 * Vendor-neutral edition. All probes here are universal to mainline
 * Linux and do not depend on any specific GPU driver being loaded.
 *
 * GPU-vendor-specific telemetry is handled outside bpftrace:
 *   - NVIDIA proprietary driver: NVRM Xid watcher in gamecrash-collector
 *   - AMD (amdgpu): add the amdgpu kprobes below only if amdgpu is loaded
 */

BEGIN {
    printf("# gamecrash-trace started %s\n", strftime("%F %T", nsecs));
    @t0 = nsecs;
}

/* GPU: vendor-neutral DRM scheduler tracepoint */
tracepoint:drm:drm_sched_job {
    @drm_jobs[comm] = count();
}

/* Memory: pressure precursors and OOM */
tracepoint:vmscan:mm_vmscan_direct_reclaim_begin {
    @reclaim[comm] = count();
}

tracepoint:oom:mark_victim {
    time("%H:%M:%S ");
    printf("!! OOM_KILL pid=%d\n", args->pid);
}

tracepoint:exceptions:page_fault_user {
    @user_faults[comm] = count();
}

/* Scheduler: runqueue latency */
tracepoint:sched:sched_wakeup {
    @wake[args->pid] = nsecs;
}

tracepoint:sched:sched_wakeup_new {
    @wake[args->pid] = nsecs;
}

tracepoint:sched:sched_switch
/@wake[args->next_pid]/
{
    $delta_us = (nsecs - @wake[args->next_pid]) / 1000;
    @runqlat_us = hist($delta_us);
    if ($delta_us > 50000) {
        time("%H:%M:%S ");
        printf("!! STALL runq=%dms pid=%d comm=%s\n",
               $delta_us / 1000, args->next_pid, args->next_comm);
    }
    delete(@wake[args->next_pid]);
}

/* Block I/O latency */
tracepoint:block:block_rq_issue {
    @io_start[args->dev, args->sector] = nsecs;
}

tracepoint:block:block_rq_complete
/@io_start[args->dev, args->sector]/
{
    $delta_us = (nsecs - @io_start[args->dev, args->sector]) / 1000;
    @iolat_us = hist($delta_us);
    if ($delta_us > 250000) {
        time("%H:%M:%S ");
        printf("!! SLOW_IO %dms dev=%d\n", $delta_us / 1000, args->dev);
    }
    delete(@io_start[args->dev, args->sector]);
}

/* Process death */
tracepoint:sched:sched_process_exit {
    if (args->prio < 100) {
        time("%H:%M:%S ");
        printf("EXIT pid=%d comm=%s prio=%d\n",
               args->pid, args->comm, args->prio);
    }
}

/* Periodic histogram dump */
interval:s:15 {
    printf("\n# snapshot t=+%ds\n", (nsecs - @t0) / 1000000000);
    print(@runqlat_us);
    print(@iolat_us);
    print(@reclaim);
    print(@drm_jobs);
    print(@user_faults);
    clear(@runqlat_us);
    clear(@iolat_us);
    clear(@reclaim);
    clear(@drm_jobs);
    clear(@user_faults);
}

END {
    printf("# gamecrash-trace ended\n");
}
__GAMECRASH_TRACE_BT__
}

# ----------------------------------------------------------------------
# Source-file resolution: accept canonical or suffixed names.
# ----------------------------------------------------------------------
resolve() {
    local name="$1" stem ext suf
    if [[ -f "$SRC/$name" ]]; then echo "$SRC/$name"; return; fi
    for suf in -v2 -v3 -final; do
        if [[ -f "$SRC/${name}${suf}" ]]; then echo "$SRC/${name}${suf}"; return; fi
    done
    if [[ "$name" == *.* ]]; then
        stem="${name%.*}"; ext="${name##*.}"
        for suf in -v2 -v3 -final; do
            if [[ -f "$SRC/${stem}${suf}.${ext}" ]]; then
                echo "$SRC/${stem}${suf}.${ext}"; return
            fi
        done
    fi
    echo ""
}

COLLECTOR=$(resolve gamecrash-collector)
REPORT=$(resolve gamecrash-report)
EVALUATE=$(resolve gamecrash-evaluate)
SERVICE=$(resolve gamecrash.service)
LOGROTATE_CONF=$(resolve gamecrash.logrotate)
TRACE_BT=$(resolve gamecrash-trace.bt)
README=$(resolve README.md)
SECURITY_MD=$(resolve SECURITY.md)

missing=0
for var in COLLECTOR REPORT SERVICE LOGROTATE_CONF; do
    if [[ -z "${!var}" ]]; then
        echo "ERROR: cannot find source file for $var in $SRC" >&2
        echo "       (looked for canonical name and -v2/-v3/-final variants)" >&2
        missing=1
    fi
done
[[ $missing -eq 1 ]] && exit 1

EMBEDDED_BT_TMP=""
if [[ -z "$TRACE_BT" ]]; then
    echo "==> gamecrash-trace.bt not found in $SRC; using embedded copy"
    EMBEDDED_BT_TMP="$(mktemp -t gamecrash-trace.XXXXXX.bt)"
    chmod 0644 "$EMBEDDED_BT_TMP"
    emit_embedded_bpftrace > "$EMBEDDED_BT_TMP"
    if [[ ! -s "$EMBEDDED_BT_TMP" ]]; then
        echo "ERROR: embedded gamecrash-trace.bt emission failed" >&2
        rm -f "$EMBEDDED_BT_TMP"
        exit 1
    fi
    TRACE_BT="$EMBEDDED_BT_TMP"
    trap 'rm -f "$EMBEDDED_BT_TMP"' EXIT
fi

echo "==> Resolved source files:"
echo "    collector:   $COLLECTOR"
echo "    report:      $REPORT"
echo "    service:     $SERVICE"
echo "    logrotate:   $LOGROTATE_CONF"
echo "    trace.bt:    $TRACE_BT"
[[ -n "$README"      ]] && echo "    README.md:   $README"
[[ -n "$SECURITY_MD" ]] && echo "    SECURITY.md: $SECURITY_MD"

# ----------------------------------------------------------------------
# Dependencies
# ----------------------------------------------------------------------
echo "==> Installing apt dependencies"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq

KERNEL_TOOLS_PKG="linux-tools-$(uname -r)"
if ! apt-cache show "$KERNEL_TOOLS_PKG" >/dev/null 2>&1; then
    echo "   $KERNEL_TOOLS_PKG not in cache; falling back to linux-tools-generic"
    KERNEL_TOOLS_PKG="linux-tools-generic"
fi

apt-get install -y \
    bpftrace \
    python3 \
    atop \
    logrotate \
    linux-tools-common "$KERNEL_TOOLS_PKG" \
    mesa-utils \
    lm-sensors \
    pciutils

if ! command -v bpftrace >/dev/null; then
    echo "ERROR: bpftrace not available after install. Cannot continue." >&2
    exit 1
fi

# ----------------------------------------------------------------------
# Install files
# ----------------------------------------------------------------------
echo "==> Installing binaries to $BIN"
install -o root -g root -m 0755 "$COLLECTOR"  "$BIN/gamecrash-collector"
install -o root -g root -m 0755 "$REPORT"     "$BIN/gamecrash-report"
[[ -n "$EVALUATE" ]] && install -o root -g root -m 0755 "$EVALUATE" "$BIN/gamecrash-evaluate"
install -o root -g root -m 0644 "$TRACE_BT"   "$BIN/gamecrash-trace.bt"

echo "==> Installing systemd unit"
install -o root -g root -m 0644 "$SERVICE" "$SVC/gamecrash.service"
systemctl daemon-reload

echo "==> Installing logrotate config"
install -o root -g root -m 0644 "$LOGROTATE_CONF" "$LOGROTATE/gamecrash"

echo "==> Installing docs"
mkdir -p "$DOC"
[[ -n "$README"      ]] && install -m 0644 "$README"      "$DOC/README.md"
[[ -n "$SECURITY_MD" ]] && install -m 0644 "$SECURITY_MD" "$DOC/SECURITY.md"

# ----------------------------------------------------------------------
# System config
# ----------------------------------------------------------------------
echo "==> Ensuring pstore is mounted (kernel last-words across reboot)"
if [[ -d /sys/fs/pstore ]]; then
    if ! mountpoint -q /sys/fs/pstore; then
        mount -t pstore pstore /sys/fs/pstore 2>/dev/null || \
            echo "   (could not mount pstore — kernel may lack CONFIG_PSTORE_*)"
    fi
    echo "   /sys/fs/pstore ready"
else
    echo "   /sys/fs/pstore does not exist — your kernel may need CONFIG_PSTORE"
fi

echo "==> Enabling persistent journald (so prev-boot logs survive)"
mkdir -p /var/log/journal
systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1 || true

JDCONF=/etc/systemd/journald.conf
if [[ -f "$JDCONF" ]]; then
    if ! ls "$JDCONF.gamecrash-backup-"* >/dev/null 2>&1; then
        BACKUP="$JDCONF.gamecrash-backup-$(date +%Y%m%d-%H%M%S)"
        cp -a "$JDCONF" "$BACKUP"
        echo "   backed up $JDCONF → $BACKUP"
    fi
    if ! grep -qE '^Storage=persistent' "$JDCONF"; then
        sed -i -E 's/^#?Storage=.*/Storage=persistent/' "$JDCONF"
    fi
    if ! grep -qE '^SystemMaxUse=500M' "$JDCONF"; then
        sed -i -E 's/^#?SystemMaxUse=.*/SystemMaxUse=500M/' "$JDCONF"
    fi
    systemctl restart systemd-journald
fi

echo "==> Enabling atop continuous binary logging"
systemctl enable --now atop.service 2>/dev/null || true
systemctl enable --now atopacct.service 2>/dev/null || true

echo
echo "============================================================"
echo " Install complete."
echo
echo " Start the tracer:"
echo "     sudo systemctl enable --now gamecrash.service"
echo
echo " Verify it's running and hardened:"
echo "     systemctl status gamecrash.service"
echo "     sudo journalctl -u gamecrash.service -f"
echo "     sudo ls -lad /run/gamecrash /var/log/gamecrash"
echo "     systemd-analyze security gamecrash.service"
echo
echo " After a crash and reboot, generate a report:"
echo "     sudo gamecrash-report --bundle"
echo "     # → /var/log/gamecrash/reports/gamecrash-report-*.md"
echo
echo " Or pull a full, annotated crash evaluation (says what to look at):"
echo "     sudo gamecrash-evaluate            # post-mortem of the last crash"
echo "     sudo gamecrash-evaluate --live     # run over SSH DURING a hang"
echo "============================================================"
