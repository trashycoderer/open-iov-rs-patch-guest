#!/usr/bin/env bash
# Finds out how far a guest's NVIDIA driver got, from the host side.
#
#   vgpu-diagnose.sh start                  Start recording, then reproduce the problem
#   vgpu-diagnose.sh stop [vmid]            Stop, print a diagnosis and save a report file
#   vgpu-diagnose.sh report [vmid]          The same for this whole boot, without recording
#   vgpu-diagnose.sh analyze <log> [vmid]   Diagnose a saved kernel log
#
# vmid is the Proxmox VM number. Without it, the VM that used the vGPU last is checked.

set -euo pipefail

STATE=/run/vgpu-diagnose.start
PARAM=/sys/module/vgpu_rs/parameters/trace_guest
TRACE=/sys/kernel/debug/vgpu_rs/guest_trace

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

need_root() {
    [[ "${EUID}" -eq 0 ]] || die "Run this as root."
}

has() { grep -qE -- "$1" <<<"$2"; }

# Prints matching lines, at most $3 of the last ones.
show() {
    local hits
    hits="$(grep -E -- "$1" <<<"$2" | tail -n "${3:-5}" || true)"
    [[ -z "${hits}" ]] || sed 's/^/    /' <<<"${hits}"
}

# analyze <log file> <vmid or empty> <has the module got progress lines: 1/0/auto>
analyze() {
    local file="$1" vmid="$2" progress="$3"
    local log loaded created uuid vm session gpu_dead=0 earlier

    log="$(grep -E 'vgpu_rs' "${file}" || true)"
    [[ -n "${log}" ]] || { echo "RESULT: the log has no vgpu_rs lines. Is the module loaded?"; return; }

    # Only lines since the module was last loaded matter.
    loaded="$(awk '/PF BAR1 |CLEAN chip=/ && !hold {buf=""; hold=1} {buf=buf $0 "\n"} !/PF BAR1 |CLEAN chip=/ {hold=0} END {printf "%s", buf}' <<<"${log}")"

    echo "Host GPU"
    if has 'INIT_DONE PASS' "${loaded}"; then
        echo "  [ok]   GPU firmware started"
    else
        echo "  [??]   No firmware start (INIT_DONE PASS) in this log"
    fi
    if has 'host_rpc rc=-(110|131)|gpu_failed=1' "${loaded}"; then
        gpu_dead=1
        echo "  [FAIL] The GPU firmware stopped answering. Every VM fails until the host is rebooted."
        show 'host_rpc rc=-(110|131)|gpu_failed=1' "${loaded}" 4
    else
        echo "  [ok]   No GPU lockup"
    fi

    if [[ -n "${vmid}" ]]; then
        uuid="$(printf '00000000-0000-0000-0000-%012d' "$((10#${vmid}))")"
        created="$(grep -E "created mdev ${uuid} " <<<"${loaded}" | tail -n 1 || true)"
        [[ -n "${created}" ]] || { echo; echo "RESULT: VM ${vmid} did not get a vGPU since the module was loaded."; return; }
    else
        created="$(grep -E 'created mdev ' <<<"${loaded}" | tail -n 1 || true)"
        [[ -n "${created}" ]] || { echo; echo "RESULT: no VM was given a vGPU since the module was loaded."; return; }
    fi
    vm="$(sed -E 's/.*vgpu_rs\[(vm[0-9]+)\].*/\1/' <<<"${created}")"
    uuid="$(sed -E 's/.*created mdev ([0-9a-f-]+) .*/\1/' <<<"${created}")"

    # The last time this VM opened the card, up to when it closed it. Lines without a
    # VM number stay in, because blocked reads do not name the VM.
    session="$(awk -v vm="vgpu_rs[${vm}]:" -v id="created mdev ${uuid} " '
        index($0, vm) && /created mdev/ {on=0; seen=index($0, id) > 0; if (seen) buf=""}
        seen && index($0, vm) && /VFIO open/ {buf=""; on=1}
        on && (index($0, vm) || !/vgpu_rs\[vm/) {buf=buf $0 "\n"}
        on && index($0, vm) && /VFIO close/ {on=0}
        END {printf "%s", buf}' <<<"${loaded}")"

    echo
    echo "Guest ${vm} (${uuid})"
    if [[ -z "${session}" ]]; then
        echo "RESULT: the vGPU was created, but the VM never opened it. Check the VM's PCI device setting."
        return
    fi
    if [[ "${progress}" == auto ]]; then
        progress=0
        ! has 'guest driver progress:' "${loaded}" || progress=1
    fi

    if [[ "${progress}" == 1 ]]; then
        if has 'progress: first register read' "${session}"; then
            echo "  [ok]   The guest driver read the GPU"
        else
            echo "  [--]   The guest driver never read the GPU"
        fi
    fi
    if has 'guest Booter Load' "${session}"; then
        echo "  [ok]   The guest driver started its GPU firmware"
    else
        echo "  [--]   The guest driver did not start its GPU firmware"
    fi
    if has 'guest driver [0-9]' "${session}"; then
        echo "  [ok]   $(grep -E 'guest driver [0-9]' <<<"${session}" | tail -n 1 | sed -E 's/.*(guest driver [0-9])/\1/')"
    fi

    echo
    if [[ "${gpu_dead}" == 1 ]]; then
        echo "RESULT: the host GPU is locked up. Reboot the host before testing anything else."
        earlier="$(grep -nE 'host_rpc rc=-110' <<<"${loaded}" | head -n 1 | cut -d: -f1 || true)"
        if [[ -n "${earlier}" ]]; then
            echo "  Lines before the lockup:"
            head -n "${earlier}" <<<"${loaded}" | grep -vE 'blocked by allowlist|mirrored .*VAS' | tail -n 8 | sed 's/^/    /'
        fi
    elif has 'is not supported; use a' "${session}"; then
        echo "RESULT: this guest driver version is not supported."
        show 'is not supported; use a' "${session}" 1
    elif has 'guest boot (ignored|not started)' "${session}"; then
        echo "RESULT: the module refused to start the guest driver."
        show 'guest boot (ignored|not started)' "${session}" 2
    elif has 'guest driver [0-9]' "${session}"; then
        echo "RESULT: the guest driver is talking to the GPU. If something still fails, these lines may say why:"
        show 'MMU Fault|NOT_SUPPORTED|BLOCKED|quarantin|FAILED|rejected|denied' "${session}" 12
    elif has 'guest Booter Load' "${session}"; then
        echo "RESULT: the guest driver started its firmware, then stopped before naming its version."
        show '.' "$(grep -v 'blocked by allowlist' <<<"${session}")" 8
    elif has 'without GSP firmware|off=0x00820434' "${session}"; then
        echo "RESULT: the guest driver started without GSP firmware, which vGPU cannot support."
        echo "  On Windows, EnableGpuFirmware=1 is missing or in the wrong place."
        echo "  Run scripts/windows-guest-diagnose.ps1 in the VM, and see docs/WINDOWS_GUEST_BRINGUP.md."
    elif has 'first register read|blocked by allowlist' "${session}"; then
        echo "RESULT: the guest driver looked at the GPU, then gave up before starting its firmware."
        echo "  The end of the recording shows the last registers it read."
    elif [[ "${progress}" == 1 ]]; then
        echo "RESULT: no driver in the VM ever touched the GPU, so the failure is inside the guest."
        echo "  On Windows, run scripts/windows-guest-diagnose.ps1 in the VM."
    else
        echo "RESULT: nothing in this log shows the guest driver starting. This module version cannot"
        echo "  tell a driver that never started from one that gave up without a blocked read."
        echo "  On Windows, run scripts/windows-guest-diagnose.ps1 in the VM."
    fi
}

# Only settings that affect the GPU: no MAC addresses, names, disks or serial numbers.
vm_config() {
    command -v qm >/dev/null 2>&1 || return 0
    qm config "$1" 2>/dev/null |
        grep -E '^(bios|machine|cpu|cores|memory|balloon|ostype|vga|args|hostpci[0-9]+|efidisk0):' |
        sed -E 's/^(efidisk0:).*(pre-enrolled-keys=[01]).*/\1 \2/; s/^(efidisk0:) .*(size=).*/\1 present/' || true
}

write_report() {
    local vmid="$1" since="$2" out klog progress=0
    out="${PWD}/vgpu-report-$(date +%Y%m%d-%H%M%S).txt"
    klog="$(mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f '${klog}'" EXIT
    journalctl -k -b --no-hostname --no-pager -o short-iso >"${klog}"
    [[ ! -e "${PARAM}" ]] || progress=1

    {
        analyze "${klog}" "${vmid}" "${progress}"
        echo
        echo "==== System ===="
        uname -sr
        if [[ -r /etc/pve/.version ]] && command -v pveversion >/dev/null 2>&1; then pveversion; fi
        if [[ -d /sys/module/vgpu_rs ]]; then
            echo "module srcversion: $(cat /sys/module/vgpu_rs/srcversion 2>/dev/null || echo unknown)"
            grep -H . /sys/module/vgpu_rs/parameters/* 2>/dev/null | sed 's|.*/parameters/||' || true
        else
            echo "vgpu_rs is not loaded"
        fi
        lspci -nn -d 10de: 2>/dev/null || true
        if [[ -n "${vmid}" ]]; then
            echo
            echo "==== VM ${vmid} settings ===="
            vm_config "${vmid}"
        fi
        echo
        echo "==== Kernel log since ${since:-boot} ===="
        if [[ -n "${since}" ]]; then
            journalctl -k -b --no-hostname --no-pager -o short-iso --since "${since}"
        else
            cat "${klog}"
        fi | grep -E 'vgpu_rs|vfio|DMAR:.*(fault|Fault)|AMD-Vi:.*(fault|FAULT)|AER|Oops|BUG:|WARNING:|Call Trace|general protection|hung task|blocked for more|ignored (rd|wr)msr' |
            grep -v 'mirrored .*VAS' || true
        echo
        echo "==== Guest register recording ===="
        if [[ -r "${TRACE}" ]]; then
            cat "${TRACE}"
        else
            echo "Not available. This module version has no recorder, or debugfs is not mounted."
        fi
    } >"${out}"

    sed '/^==== System/,$d' "${out}"
    echo "Full report: ${out}"
}

cmd="${1:-}"
case "${cmd}" in
    start)
        need_root
        date '+%Y-%m-%d %H:%M:%S' >"${STATE}"
        if [[ -w "${PARAM}" ]]; then
            [[ ! -w "${TRACE}" ]] || echo clear >"${TRACE}"
            echo 1 >"${PARAM}"
            echo "Recording. Reproduce the problem, wait a minute, then run: $0 stop <vmid>"
        else
            echo "This vgpu_rs has no register recorder, so only the kernel log will be collected."
            echo "Reproduce the problem, wait a minute, then run: $0 stop <vmid>"
        fi
        ;;
    stop | report)
        need_root
        vmid="${2:-}"
        [[ -z "${vmid}" || "${vmid}" =~ ^[0-9]+$ ]] || die "The VM number must be a number, such as 112."
        since=""
        if [[ "${cmd}" == stop ]]; then
            [[ -r "${STATE}" ]] || die "Not recording. Run '$0 start' first, or '$0 report'."
            since="$(cat "${STATE}")"
            [[ ! -w "${PARAM}" ]] || echo 0 >"${PARAM}"
            rm -f "${STATE}"
        fi
        write_report "${vmid}" "${since}"
        ;;
    analyze)
        [[ -r "${2:-}" ]] || die "Usage: $0 analyze <log file> [vmid]"
        [[ -z "${3:-}" || "${3}" =~ ^[0-9]+$ ]] || die "The VM number must be a number, such as 112."
        analyze "$2" "${3:-}" auto
        ;;
    *)
        sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
        [[ "${cmd}" == -h || "${cmd}" == --help ]] || exit 1
        ;;
esac
