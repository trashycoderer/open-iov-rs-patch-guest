# Host Video Output Design & Architecture Analysis (`open-iov-rs`)

> **Status:** Design & feasibility analysis (no runtime behavior changed).
> **Scope:** Driving physical HDMI/DisplayPort outputs on a single-GPU host while `vgpu_rs` owns PCI function `0000:xx:00.0` and serves VFIO-mdev slices to guest VMs.

---

## 1. Problem Statement

On a single-GPU workstation or homelab server:
- Binding `0000:xx:00.0` to `vgpu_rs` unbinds the host's native `nvidia.ko` + `nvidia_drm.ko` + `nvidia-modeset.ko` drivers.
- Physical HDMI/DisplayPort connectors attached to that GPU go dark (or remain frozen on the pre-unbind EFI framebuffer).
- `vgpu_rs` intentionally blocks guest VMs from accessing physical display MMIO (`NV_PDISP` `0x610000..0x69ffff`, `NV_UDISP` `0x640000..0x6fffff`) and display RM classes (`0x0073` `NV04_DISPLAY_COMMON`, `0xc570..0xcb7e` EVO/NVD display classes) because display controllers are non-virtualizable single-owner hardware with direct ISO DMA engines into VRAM.

The goal is to determine how — and whether — `open-iov-rs` should support host physical video output **without compromising our core security and verification invariants**.

---

## 2. Non-Negotiable Baseline Invariants (`open-iov-rs`)

Any host-video mechanism considered for `open-iov-rs` MUST preserve:
1. **Formal Verification Soundness:** Zero new `assume`/`admit`/`external_body` escapes in Verus (`core/src/*`) and zero regressions in Kani bounded model checks.
2. **TCB Surface & `panic-never`:** `85/85` `TCB_SYMS` panic-free on both `x86_64` and `aarch64`, and `ELF AUDIT PASS` (zero test/experimental hooks compiled into production `vgpu_rs.ko` when disabled).
3. **Multi-Tenant VRAM & BAR1 Isolation:** The host display scanout engine (ISO DMA, cursor surface, LUT, EVO/NVD core/window channels) MUST be strictly confined to a **host-owned `FbHeap` slice**. A host display bug or compositor crash must never read or alias guest VRAM slices, and a guest VM must never program or view host display state.
4. **Dual-Gating for Experimental Features:** Any kernel-level host display or host-acceleration feature MUST be **dual-gated** — compile-time gate (`CONFIG_VGPU_RS_HOST_VIDEO=n` by default for strict production builds) AND load-time opt-in (`host_video=0` by default), with zero changes to the Verus-verified baseline mdev path when disabled.

---

## 3. Architecture Comparison (4 Candidate Approaches)

| Option | Simultaneous Host Display + vGPU VMs? | Unmodified Stock Host `nvidia.ko`? | Host Kernel TCB Impact | Kernel Maintenance Burden | Recommended Priority |
|---|---|---|---|---|---|
| **A. Secondary Output / iGPU + Compartment VM + Looking Glass** | **Yes** | N/A (host uses iGPU; VM runs stock guest driver) | **Zero** | **Lowest** (works today on every kernel) | **Now (Baseline)** |
| **B. Time-Sliced PF Ownership (`nvidia.ko` ↔ `vgpu_rs` Handoff)** | No (exclusive modes) | **Yes** (native when 0 mdevs) | **Zero** | **Low** (userspace helper) | **Phase 0 (Optional helper)** |
| **C. Host KMS-Only Scanout (`vgpu_rs_drm`) OR `auxiliary_bus` Paravirtual Client** | **Yes** | No (KMS-only driver or patched `open-gpu-kernel-modules`) | **Low–Medium** (slice-confined host client, no kprobes/kmmio) | **Medium** (standard Linux DRM/auxiliary APIs) | **Phase 1–2 (Lowest-TCB native path)** |
| **D. Software PCI Root Bridge + Hybrid BAR0 (`kretprobe` + `kmmio`)** *(proven live in `open-iov` C v1.0.5–1.0.11)* | **Yes** | **Yes** (stock `nvidia.ko` + `nvidia-modeset.ko` + `nvidia-drm.ko`) | **High** (`pci_create_root_bus`, `kretprobe(__ioremap_caller)`, `kmmio`, display RPC forwarding) | **Medium–High** (tracks Linux MM/vmap/PCI/kmmio internals across kernels, e.g., Linux 7.5 huge-vmap PMD fix) | **Phase 2 Alternative (Best UX if unmodified host `nvidia.ko` is required)** |

### Detailed Trade-Offs

#### Option A — Secondary Display Adapter (iGPU / Low-Profile GPU) + Compartment VM + Looking Glass
- **How it works:** The host console/Wayland session drives an integrated GPU (Intel/AMD/BMC) or an inexpensive secondary display GPU; the NVIDIA PF stays dedicated to `vgpu_rs`. A local desktop VM (Windows or Linux) receives a `vgpu_rs` slice and streams zero-copy frames via Looking Glass KVMFR + `ich9-intel-hda` / SPICE audio.
- **Why it wins as the zero-TCB baseline:** Zero additional host kernel attack surface, zero conflict with GSP-RM display ownership, works identically across Turing/Ampere/Ada/Blackwell/GB10.

#### Option B — Time-Sliced PF Ownership (Native Host ↔ Headless vGPU Mode)
- **How it works:** When zero mdevs exist, a small host helper script unbinds `vgpu_rs` and binds `nvidia` + `nvidia_drm` + `nvidia_modeset` so the workstation behaves like a native single-GPU Linux desktop with physical HDMI/DP output. When VMs launch, the script stops the local display manager, unbinds `nvidia*`, binds `vgpu_rs`, and creates mdevs.
- **Limitation:** Does not provide simultaneous local physical display while VMs are active.

#### Option C — Host KMS-Only Scanout (`vgpu_rs_drm`) or `auxiliary_bus` Paravirtual Transport
- **Minimal KMS-Only Host Scanout (`vgpu_rs_drm`, dual-gated):**
  - Instead of loading a second full `nvidia.ko` stack on the host, `vgpu_rs` allocates a small host-owned `FbHeap` slice (e.g. 64–128 MiB, disjoint from all guest slices) and exposes a tiny Linux DRM/KMS atomic modesetting device (`/dev/dri/cardX`) using GSP-RM's own display RPCs (`0x0073` `NV04_DISPLAY_COMMON`, `0xc570..0xcb7e` EVO/NVD core + window channels) strictly bound to that host slice.
  - **Key advantage:** Gives the host a native physical HDMI/DP console and Wayland/X11 scanout — AND allows direct zero-copy scanout of a chosen VM's shared framebuffer — **without** kprobes, `kmmio`, synthetic PCI bridges, or loading `nvidia.ko` on the host.
- **Paravirtual Virtual Accelerator Bus (`auxiliary_bus`):**
  - If full host-side CUDA/Vulkan/OpenGL acceleration is desired without `kprobes`/`kmmio`, a small patch to NVIDIA's `open-gpu-kernel-modules` can route host `nvidia.ko` BAR0/doorbell/GSP-RPC calls over a Linux `auxiliary_bus` device exported by `vgpu_rs`, funneling every register write through the same Verus-verified Rust mediation layer.
  - **Trade-off:** Requires shipping a patched `open-gpu-kernel-modules` build on the host (unlike Option D, which works with stock distro `nvidia.ko`).

#### Option D — Software PCI Root Bridge + Hybrid BAR0 (`open-iov` C `v1.0.5–1.0.11` Architecture)
- **Proven live across Turing (`TU104`), Ampere (`RTX 3090`), Ada (`RTX 4090`), and Blackwell (`RTX 5090`, 16 GiB ReBAR) on Linux 6.8 through unmodified Linux 7.5:**
  While an early October 2026 prototype backing a synthetic PCI BAR directly with System RAM failed (because `ioremap()` rejects System RAM), `open-iov` C (`v1.0.5–1.0.11`) solved every blocker using standard mainline kernel APIs with **zero kernel patches** and **zero `nvidia.ko` patches**:
  1. **Software PCI Host Bridge (`vmd.c` pattern, domain `0x8000`):** Exposes a virtual PCI VGA device (`8000:00:00.0`) using `pci_alloc_host_bridge()` + `pci_scan_root_bus_bridge()`, allocating an unclaimed non-RAM PCI MMIO window (`allocate_resource()`) for virtual `BAR0` and carving child `BAR1`/`BAR3` slices directly from the real PF (`request_resource()`).
  2. **Hybrid BAR0 Redirector (`vmap_pfn` + `kretprobe(__ioremap_caller)` + `kmmio`):** Redirects host `nvidia.ko` `ioremap` of virtual `BAR0` to a pre-built `hybrid_bar0_vmap` where `[0x610000..0x700000)` (`NV_PDISP`/`NV_UDISP`) maps directly to real physical GPU BAR0 device MMIO while all non-display pages (GSP, SEC2, PMC, WPR2, PFIFO) map to an isolated `bar0_shadow` RAM buffer. On `x86_64`, `kmmio` traps the 5 trigger windows (GSP/SEC2/VF/UFLUSH/UMODE); on `aarch64`, `osDevWriteReg032`/`osDevReadReg032` probes handle port-style registers.
  3. **Genuine Hardirq MSI Delivery:** `pci_msi_create_irq_domain()` / `msi_create_parent_irq_domain()` + `irq_work` → `generic_handle_irq()` so stock `nvidia.ko`'s ISR passes `_osVerifyInterrupts()` natively.
  4. **Bounds-Checked Display RPC Forwarding + Low-Jitter `vgsp-disp` (`v1.0.11`):** Forwards host display allocations (`0x0073`, `0xc570..0xcb7e`) and controls (`NV0073_CTRL_*`, `NVC570..CB70_CTRL_*`, `NV2080_CTRL_CMD_DISP_*`) to physical GSP-RM with per-client handle translation and `+host_vram_pma_base` bounds-checked FB offsets; dedicated `vgsp-disp` kthread (`120–220 µs` active) + 2 MiB GDDR6 scanout floor + `PDISP_RG_DPCA` raster-beam fallback eliminates tearing and poll jitter (`>15 ms` display poll gaps `42 → 0`, max `1.0 ms`; 164.6 TFLOP/s aggregate Host+Guest on RTX 5090).
- **Security & maintenance trade-offs for `open-iov-rs`:**
  - **Pros:** Unmatched single-GPU workstation UX — stock distro `nvidia.ko` + `nvidia-drm.ko` + Xorg/Wayland/CUDA/Vulkan run natively on real HDMI/DP simultaneously with KVM VMs, with zero kernel or NVIDIA driver patches.
  - **Cons:** Significantly larger host kernel TCB (`kprobes`/`kretprobe`, `kmmio`, synthetic PCI root bus, custom `dma_ops`, display ISO/scanout RPC mediation) and ongoing kernel-version tracking (e.g., Linux 7.5's `vmap_pages_range_batched()` 2 MiB huge-PMD promotion required seeding `[0x600000..0x800000)` to preserve 4 KiB PTEs). In `open-iov-rs`, this MUST remain **strictly dual-gated** (compile-time opt-in + `host_video=1` runtime opt-in + `elf-audit` verification that default production builds contain zero `kprobe`/`kmmio`/host-video symbols) and keep all host VRAM/BAR1/display-surface bounds checks inside the Verus-verified Rust core.

---

## 4. Recommended Phased Roadmap

1. **Phase 0 (Shipped / Immediate):**
   - Document Option A (iGPU/secondary GPU + Looking Glass + [`docs/GUEST_AUDIO.md`](GUEST_AUDIO.md)) as the zero-TCB production workflow.
   - Optionally add a clean userspace `vgpu-mode-switch.sh` helper for Option B (clean unbind/rebind between native `nvidia_drm` and `vgpu_rs`).
2. **Phase 1 (Host Display Feasibility — Dual-Gated):**
   - Prototype host-only GSP display queries (`NV0073_CTRL_CMD_SYSTEM_GET_CAPS` / connector EDID & hotplug probe + bounds-checked host `FbHeap` scanout slice) under `d->host_client` behind `CONFIG_VGPU_RS_HOST_VIDEO` + `host_video=1` on RTX 3090 (GA102) and RTX 5090 (GB202).
   - **Go/No-Go Gate:** Zero impact on guest 3D/CUDA latency, zero GSP preempt stalls during modeset, `elf-audit` confirms 0 leaked host-video symbols in default builds, and 100% Verus `FbHeap` confinement of scanout surfaces to a dedicated host slice.
3. **Phase 2 (Choose Native Host Display Path):**
   - **If unmodified stock host `nvidia.ko` + desktop + CUDA is the priority:** Implement a clean-room, dual-gated **Option D** (`hybrid_bar0` + software PCI root bridge + dedicated `vgsp-disp` kthread), routing all host BAR0/display-offset/VRAM checks through our Verus-verified Rust core.
   - **If minimal host TCB (zero `kprobes`/`kmmio`) is the priority:** Implement **Option C** (`vgpu_rs_drm` KMS-only scanout for physical HDMI/DP console + zero-copy VM framebuffer flip).

---

## 5. Implementation Status (Dual-Gated Opt-In Option D)

- **Default production build (`make -C kmod modules` -> `vgpu_rs.ko`):** Option A headless default. `kmod/vgpu_rs_hv_optin.c` is excluded from Kbuild and DKMS packaging (`packaging/dkms/stage-sources.sh`), and `make -C kmod elf-audit` enforces zero `vgpu_hv_optin_*`, `register_kprobe`, `register_kretprobe`, `register_kmmio_probe`, `pci_alloc_host_bridge`, `vmap_pfn`, `msi_create_parent_irq_domain`, or `host_video*` symbols/parameters/strings in `vgpu_rs.ko`.
- **Opt-in host-video build (`make -C kmod host-video-modules` -> `vgpu_rs_host_video.ko`):**
  - Remains completely inert when loaded with default `host_video=0`.
  - When explicitly enabled (`insmod vgpu_rs_host_video.ko bdf=... boot_gsp=1 hazard_ack=1 host_video=1 host_vram_mb=256`):
    - **Phase 1:** Reserves a disjoint Verus `FbHeap` host display slice (`VGPU_HV_VM_ID=0xffff0001`) before `mdev_register_parent()`, physically CE-scrubbed on LIFO teardown.
    - **Phase 2:** Constructs the Verus-classified 16 MiB Hybrid BAR0 (`vmap` shadow RAM + surgical x86_64 4 KiB PTE remap of strictly the 240 `NV_PDISP`/`NV_UDISP` pages in `[0x610000, 0x700000)` with verified `PG_LEVEL_4K` boundary guards across `[0x600000, 0x800000)`, zero x86 PAT conflicts, and zero uniprocessor `mmiotrace` dependency), arms x86_64 `kretprobe(__ioremap_caller)` / `kprobe(iounmap)` redirection, attaches a software hardirq MSI parent IRQ domain (`msi_create_parent_irq_domain` + `irq_work` -> `generic_handle_irq`), and registers virtual PCI root bridge `8000:00:00.0` (holding `driver_override="vgpu_rs_hv_hold"` by default unless `host_video_autoprobe=1`).
    - **Phase 3:** Launches the dedicated `vgpu-disp` kthread enforcing Verus `vgpu_host_video_allow_disp_rpc_v1` and `vgpu_host_video_relocate_fb_v1` on every host display RPC and framebuffer surface, verified by an init-time live self-check.
