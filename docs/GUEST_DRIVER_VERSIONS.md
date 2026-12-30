# Guest driver versions

A guest no longer has to run the driver release that matches the host GSP
firmware. The host keeps its firmware (`570.144`, or `580.178.04` on GB10); the
guest installs its own driver from one of the supported branches.

| Guest driver | Status |
| :--- | :--- |
| Same as host firmware (`570.144`, Windows `572.83`; `580.178.04` on GB10) | Native path, unchanged |
| Linux `570.86.15` – `590.48.01` (branches 570, 575, 580, 590) | Translated. Unit-tested against tables for 61 published releases. On an RTX 3070, `580.173.02` runs `nvidia-smi` with working temperature and power readings. `580.196.11` passes `scripts/guest-gpu-test.sh` for CUDA, OpenGL, Vulkan, NVENC and NVDEC. CUDA managed memory does **not** work: the host delivers no GPU page faults to guests, and prefetching it can stop CUDA until the guest reboots |
| Windows 571–594 | Uses the closest Linux release's ABI. `572.83` and `580.88` work: on an RTX 3070 with Windows 11 25H2, `580.88` starts after a normal boot and passes a CUDA kernel (64M values) and 100 Direct3D 11 frames. In one of six test runs, shortly after a restart, Direct3D hung until Windows reset the engine (`0x141`). Other versions are untested |
| `595` – `619` | Refused: NVIDIA changed the RPC queue format |
| `620` and newer (such as Windows `621.47`) | Not translated by the tables. Runs on the native path, where upstream resizes three known commands. Upstream suggests `621.47` Linux guests, but records **no hardware run**; refused on GB10 |
| Older than `570` | Refused |

A release that is not in the tables uses the closest older one.

## Trying it

1. Build and load the module as usual. No host option is needed.
2. In the guest, remove the old NVIDIA driver, install the new one (for example
   `580.126.09`) and reboot the guest.
3. On the host, check which path was chosen:

   ```bash
   dmesg | grep "guest driver"
   # vgpu_rs[vm1]: guest driver 580.126.09: translated ABI (map 16)
   ```

4. In the guest, run `nvidia-smi` and then a CUDA or Vulkan workload.

If something fails, include these host lines in the report. They name the
command the guest needed:

```bash
dmesg | grep vgpu_rs | grep -v allowlist
```

If the guest repeats `unexpected WPR2 already up`, look for `guest boot ignored` on
the host. An earlier fault locked the VM or the GPU, and the guest cannot recover by
itself: shut the VM down, reload `vgpu_rs` (or reboot the host) and start it again.

### Recording sensor commands

`log_ctrl` writes every guest RM control to the host log, with the parameters of the
thermal and power ones. Turn it on only while `nvidia-smi` runs:

```bash
echo 1 > /sys/module/vgpu_rs/parameters/log_ctrl
# run nvidia-smi in the guest
echo 0 > /sys/module/vgpu_rs/parameters/log_ctrl
journalctl -k --since "5 minutes ago" | grep "ctrl re" > sensors.txt
```

Recordings from a 580 guest and a `570.144` guest on the same card can be compared.

## How it works

The guest driver talks to GSP firmware through RPCs that carry raw C structs, and
those structs change between branches. For example, R575 grew the `GSP_RM_CONTROL`
header from 24 to 40 bytes, and R580 grew the static-info reply from 1656 to 1792
bytes.

```text
guest driver ──► guest_abi (guest → host) ──► RPC mediator ──► host GSP firmware
             ◄── guest_abi (host → guest) ◄──              ◄──
```

- The guest reports its version in `SET_GUEST_SYSTEM_INFO`, before any request
  whose layout differs. That selects the map.
- Translation runs *before* the mediator, so its allow-lists, handle checks and
  address checks still see only the host layout they were written for.
- Commands are matched by name. NVIDIA reuses internal command numbers:
  `0x20800a7a` is a different command in R570 and R580.
- A command that is missing from the host branch's headers is answered
  `NV_ERR_NOT_SUPPORTED` in the module and never forwarded. The thermal query is an
  exception: R570 has it but does not publish it, so the firmware gets to answer. Two
  power tables are the other one, see [Known limits](#known-limits).
- Newer guests register GPU events that older firmware does not have, such as
  `GPU_RC_RESET` (197, new in R575). The module accepts those itself. The firmware never
  sends them, but refusing one makes the Windows driver give up during startup.
- Windows 580.88 sends `0x2081010d`, an unpublished command without parameters. Older
  firmware does not have it and the driver treats a refusal as a failed start, so the
  module answers it with success.
- Windows 580.88 also writes page-table entries and copies through them within one GPFIFO
  batch. The module submits such a batch in two parts, so that the mirrored page tables
  are up to date before the second one runs.
- R575+ guests may write framebuffer memory through one map made of 2 MiB pages. A page
  that contains a channel instance block is split, so that only the 4 KiB block is
  read-only and the guest can still write next to it.
- Fields that exist only in the guest are dropped, and fields that exist only on
  the host are sent as zero. [`GUEST_ABI_REPORT.md`](GUEST_ABI_REPORT.md) lists
  every difference.

## Known limits

- Power readings are translated for `580.x` guests on `570.144` firmware only, verified
  with `580.173.02` on an RTX 3070. NVIDIA does not publish the two power tables
  (`0x2080a612`, `0x2080a618`), so their layouts come from recorded replies, partly
  documented by the MIT-licensed [nvdriver](https://github.com/nvdriver/nvdriver)
  project. Fields the recordings do not settle read as zero or "none" in the guest. Other
  branches may still show `ERR!`; see [Recording sensor commands](#recording-sensor-commands).
- Changing the board's power limit from a guest stays blocked: it affects every VM.
- Upstream now refuses privileged diagnostic, BINAPI and I2C commands from guests.
  Recorded 570 and 580 guests send a few that used to succeed: `0x20810108`,
  `0x208f1105` and `0x402c0101`, plus `0x20810107` from 580.196.11 only. They now get
  `NOT_SUPPORTED`. With `580.196.11` on an RTX 3070 this broke nothing that
  `scripts/guest-gpu-test.sh` checks: 19 passed, 2 skipped, and only managed memory
  failed, as before. The guest's kernel log shows
  `GspRmAlloc failed: ... hClass=0x0000208f` when programs start; that is this block
  and is harmless.
- The guest gets the features of the **host** firmware. A newer guest driver does
  not add features that need newer firmware.
- Some query commands take a list of item numbers. A newer guest can ask for an
  item that older firmware does not know, and the firmware may then fail the whole
  query. This has not been checked on hardware.
- Commands whose parameters are FINN-serialized cannot be translated by layout. If
  the layout changed, they are refused.
- The four new C exports are in the `panic-never` gate (`TCB_SYMS`) but have no
  Kani harness.

## Regenerating the tables

`hw/src/guest_abi_tables.rs` is generated from NVIDIA's open-gpu-kernel-modules
headers with clang. It holds only IDs, offsets and sizes.

```bash
pip install libclang
tools/gen_guest_abi.sh /path/to/work-dir
```

To support a new release in the 570–590 branches, rerun the script.
