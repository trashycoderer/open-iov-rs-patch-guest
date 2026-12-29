//! Verus-verified isolation invariants for opt-in Host Video Output (Option D).
//!
//! All functions in this module are `#![no_std]`, `#![forbid(unsafe_code)]`,
//! panic-free, and verified with zero `assume`/`admit`/`external_body`:
//!
//! 1. **Hybrid BAR0 page classification (`classify_hybrid_bar0_page`)**:
//!    Strictly limits direct physical GPU MMIO pass-through to the documented
//!    `NV_PDISP`/`NV_UDISP` aperture `[0x0061_0000, 0x0070_0000)`. Proves no
//!    direct-display page ever overlaps PMC, PBUS, PCFG, PFB/MMU/NISO, GSP,
//!    WPR2, PRAMIN (`0x0070_0000..0x0080_0000`), Usermode, FUSE, SEC2, FSP,
//!    or VF/INTR/Doorbell registers.
//! 2. **Linux 7.5+ huge-PMD 4 KiB PTE guard (`hybrid_bar0_needs_4k_guard`)**:
//!    Proves every `DirectPhysDisplay` page lies strictly inside the 2 MiB
//!    guard span `[0x0060_0000, 0x0080_0000)` so `vmap_pfn` cannot promote
//!    neighbouring PRAMIN or non-display registers into a 2 MiB direct PMD.
//! 3. **Host `FbHeap` slice confinement (`relocate_host_display_fb_offset`)**:
//!    Allocates host video VRAM via a dedicated [`HOST_VIDEO_VM_ID`] disjoint
//!    from all guest VM IDs (`1..=255`) and proves every relocated display
//!    surface / ISO DMA range `[phys, phys + len)` stays wholly inside the
//!    host's `VramSlice` and strictly disjoint from every guest VM slice.
//! 4. **Host-only display RM class & control allowlist**:
//!    Proves every host-forwarded display alloc class is denied to guest VMs
//!    by [`crate::allowlist::spec_classify_alloc_class`] and no host display
//!    control overlaps board-wide clock/fan/power controls.
#![allow(missing_docs)]
#![allow(clippy::cast_lossless, clippy::manual_range_contains)]

#[allow(clippy::wildcard_imports, unused_imports)]
use crate::allowlist::*;
#[allow(clippy::wildcard_imports, unused_imports)]
use crate::arch::*;
#[allow(clippy::wildcard_imports, unused_imports)]
use crate::rpc_med::*;
#[allow(clippy::wildcard_imports, unused_imports)]
use crate::types::*;
use vstd::prelude::*;

verus! {

/// Reserved `FbHeap` owner VM ID for the host-video slice (non-zero, strictly
/// disjoint from all guest VM IDs `1..=255`).
pub const HOST_VIDEO_VM_ID: u32 = 0xffff_0001u32;

/// Minimum host display VRAM slice size (`64 MiB`, 2 MiB aligned).
pub const HOST_VIDEO_MIN_VRAM_BYTES: u64 = 64u64 * 1024u64 * 1024u64;

/// Physical display MMIO pass-through start (`NV_PDISP` base, 4 KiB aligned).
pub const HOST_VIDEO_PDISP_BASE: u32 = 0x0061_0000u32;
/// Physical display MMIO pass-through end (`NV_UDISP` end, exclusive; PRAMIN starts here).
pub const HOST_VIDEO_PDISP_END: u32 = 0x0070_0000u32;

/// 2 MiB-aligned Linux 7.5+ `vmap_pfn` 4 KiB PTE guard window covering `NV_PDISP`/`NV_UDISP`.
pub const HOST_VIDEO_VMM_4K_GUARD_BASE: u32 = 0x0060_0000u32;
/// Exclusive end of the 2 MiB 4 KiB PTE guard window (`0x0080_0000`).
pub const HOST_VIDEO_VMM_4K_GUARD_END: u32 = 0x0080_0000u32;

/// Hybrid BAR0 mapping disposition for a single 4 KiB BAR0 page.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HybridBar0PageKind {
    /// Backed by host-isolated shadow RAM (no direct physical MMIO access).
    ShadowRam,
    /// Mapped directly to physical GPU `NV_PDISP`/`NV_UDISP` MMIO (`[0x610000, 0x700000)`).
    DirectPhysDisplay,
    /// Shadow RAM page armed with a `kmmio`/reg trap for mediation (GSP/SEC2/FSP/VF/doorbells).
    TrappedKmmio,
    /// Offset lies outside the virtual BAR0 aperture (`>= bar0_size`).
    OutOfBounds,
}

/// Pure spec: 4 KiB page-aligned floor of `offset`.
pub open spec fn spec_bar0_page_floor(offset: u32) -> u32 {
    offset & !0xfffu32
}

/// Pure spec: exact hybrid BAR0 classification for a BAR0 byte offset.
pub open spec fn spec_classify_hybrid_bar0_page(
    offset: u32,
    bar0_size: u32,
    is_v3: bool,
) -> HybridBar0PageKind {
    if bar0_size < 0x0100_0000u32 || offset >= bar0_size {
        HybridBar0PageKind::OutOfBounds
    } else {
        let p = spec_bar0_page_floor(offset);
        if p >= HOST_VIDEO_PDISP_BASE && p < HOST_VIDEO_PDISP_END {
            HybridBar0PageKind::DirectPhysDisplay
        } else if p == 0x0000_1000u32
            || (is_v3 && p == 0x0010_f000u32)
            || (p >= 0x0011_0000u32 && p < 0x0011_2000u32)
            || p == 0x0081_0000u32
            || (p >= 0x0084_0000u32 && p < 0x0084_2000u32)
            || (is_v3 && p == 0x008f_2000u32)
            || (p >= 0x00b8_0000u32 && p < 0x00b8_4000u32)
            || p == 0x00bb_0000u32
        {
            HybridBar0PageKind::TrappedKmmio
        } else {
            HybridBar0PageKind::ShadowRam
        }
    }
}

/// Runtime classifier for hybrid BAR0 pages (`Option D`).
pub fn classify_hybrid_bar0_page(
    offset: u32,
    bar0_size: u32,
    is_v3: bool,
) -> (r: HybridBar0PageKind)
    ensures
        r == spec_classify_hybrid_bar0_page(offset, bar0_size, is_v3),
{
    if bar0_size < 0x0100_0000u32 || offset >= bar0_size {
        return HybridBar0PageKind::OutOfBounds;
    }
    let p = offset & !0xfffu32;
    if p >= HOST_VIDEO_PDISP_BASE && p < HOST_VIDEO_PDISP_END {
        HybridBar0PageKind::DirectPhysDisplay
    } else if p == 0x0000_1000u32
        || (is_v3 && p == 0x0010_f000u32)
        || (p >= 0x0011_0000u32 && p < 0x0011_2000u32)
        || p == 0x0081_0000u32
        || (p >= 0x0084_0000u32 && p < 0x0084_2000u32)
        || (is_v3 && p == 0x008f_2000u32)
        || (p >= 0x00b8_0000u32 && p < 0x00b8_4000u32)
        || p == 0x00bb_0000u32
    {
        HybridBar0PageKind::TrappedKmmio
    } else {
        HybridBar0PageKind::ShadowRam
    }
}

/// Pure spec: whether `offset` lies in the 2 MiB guard window `[0x600000, 0x800000)`
/// that must retain 4 KiB PTEs (never promoted to a 2 MiB huge PMD in `vmap_pfn`).
pub open spec fn spec_hybrid_bar0_needs_4k_guard(offset: u32) -> bool {
    let p = spec_bar0_page_floor(offset);
    p >= HOST_VIDEO_VMM_4K_GUARD_BASE && p < HOST_VIDEO_VMM_4K_GUARD_END
}

/// Runtime check for the Linux 7.5+ huge-PMD 4 KiB PTE guard window.
pub fn hybrid_bar0_needs_4k_guard(offset: u32) -> (r: bool)
    ensures
        r == spec_hybrid_bar0_needs_4k_guard(offset),
{
    let p = offset & !0xfffu32;
    p >= HOST_VIDEO_VMM_4K_GUARD_BASE && p < HOST_VIDEO_VMM_4K_GUARD_END
}

/// Theorem: Direct physical display MMIO never exposes PMC, PBUS, PCFG,
/// PFB/MMU/NISO, GSP, WPR2, PRAMIN, Usermode, FUSE, SEC2, FSP, or VF/INTR/Doorbell.
pub proof fn lemma_direct_display_never_exposes_sensitive_mmio(
    offset: u32,
    bar0_size: u32,
    is_v3: bool,
)
    requires
        spec_classify_hybrid_bar0_page(offset, bar0_size, is_v3)
            == HybridBar0PageKind::DirectPhysDisplay,
    ensures
        offset >= HOST_VIDEO_PDISP_BASE && offset < HOST_VIDEO_PDISP_END,
        // Never PMC/PBUS/PTIMER/PCFG/PFB/GSP/WPR2 (< 0x610000)
        offset >= 0x0020_0000u32,
        // Never PRAMIN ([0x700000, 0x800000)) or anything above (Usermode/FUSE/SEC2/FSP/VF)
        offset < 0x0070_0000u32,
        // Strictly covered by the 2 MiB 4 KiB-PTE guard window
        spec_hybrid_bar0_needs_4k_guard(offset),
{
    let p = offset & !0xfffu32;
    assert(offset >= 0x0061_0000u32 && offset < 0x0070_0000u32) by (bit_vector)
        requires
            p == (offset & !0xfffu32),
            p >= 0x0061_0000u32,
            p < 0x0070_0000u32;
}

/// Pure spec: validates a requested host display VRAM slice byte size against
/// `usable_bytes` (2 MiB aligned, `>= 64 MiB`, `<= usable_bytes`, `<= FB_MAX_ADDR`).
pub open spec fn spec_host_vram_size_ok(req_bytes: u64, usable_bytes: u64) -> bool {
    req_bytes >= HOST_VIDEO_MIN_VRAM_BYTES
        && (req_bytes & WIN_2M_MASK) == 0
        && req_bytes <= usable_bytes
        && req_bytes <= FB_MAX_ADDR
}

/// Runtime validator for `host_vram_mb` byte sizing.
pub fn validate_host_vram_size(req_bytes: u64, usable_bytes: u64) -> (r: Option<u64>)
    ensures
        r.is_some() <==> spec_host_vram_size_ok(req_bytes, usable_bytes),
        r matches Some(v) ==> v == req_bytes && (v % WIN_2M) == 0 && v >= HOST_VIDEO_MIN_VRAM_BYTES,
{
    if req_bytes < HOST_VIDEO_MIN_VRAM_BYTES
        || (req_bytes & WIN_2M_MASK) != 0
        || req_bytes > usable_bytes
        || req_bytes > FB_MAX_ADDR
    {
        return None;
    }
    proof {
        assert((req_bytes & WIN_2M_MASK) == 0 ==> (req_bytes % WIN_2M) == 0) by (bit_vector);
    }
    Some(req_bytes)
}

/// Pure spec: host-driver-relative FB range `[rel_off, rel_off + len)` fits
/// strictly inside `host_slice` (non-empty, overflow-free, valid 2 MiB slice).
pub open spec fn spec_host_display_surface_in_slice(
    host_slice: VramSlice,
    rel_off: u64,
    len: u64,
) -> bool {
    spec_slice_ok(host_slice)
        && len > 0
        && rel_off <= host_slice.size
        && len <= host_slice.size - rel_off
}

/// Validates and relocates a host display surface / ISO DMA offset `rel_off`
/// of length `len` into physical GPU FB space `[host_slice.base, host_slice.base + host_slice.size)`.
pub fn relocate_host_display_fb_offset(
    host_slice: VramSlice,
    rel_off: u64,
    len: u64,
) -> (r: Option<u64>)
    ensures
        r.is_some() <==> spec_host_display_surface_in_slice(host_slice, rel_off, len),
        r matches Some(phys) ==> (
            phys == host_slice.base + rel_off
                && phys >= host_slice.base
                && phys + len <= host_slice.base + host_slice.size
                && phys + len <= FB_MAX_ADDR
        ),
{
    if !slice_ok(host_slice) || len == 0 || rel_off > host_slice.size || len > host_slice.size - rel_off {
        return None;
    }
    Some(host_slice.base + rel_off)
}

/// Theorem: Any host display surface relocated within `host_slice` is strictly
/// disjoint from any disjoint guest `VramSlice` (e.g. from `FbHeap::lemma_slices_disjoint`).
pub proof fn lemma_host_display_disjoint_from_guest_slice(
    host_slice: VramSlice,
    guest_slice: VramSlice,
    rel_off: u64,
    len: u64,
    phys: u64,
)
    requires
        spec_host_display_surface_in_slice(host_slice, rel_off, len),
        spec_slice_ok(guest_slice),
        phys == host_slice.base + rel_off,
        (host_slice.base as int + host_slice.size as int <= guest_slice.base as int)
            || (guest_slice.base as int + guest_slice.size as int <= host_slice.base as int),
    ensures
        (phys as int + len as int <= guest_slice.base as int)
            || (guest_slice.base as int + guest_slice.size as int <= phys as int),
{
}

/// Pure spec: exact NVIDIA OpenRM host-only display RM allocation classes:
/// `NV04_DISPLAY_COMMON` (`0x0073`), `NVC372_DISPLAY_SW` (`0xc372`), and
/// Turing/Ampere/Ada/Blackwell EVO/NVD display classes `0xc57x..=0xcb7x`
/// (`lo` in `{0x70, 0x71, 0x72, 0x73, 0x7a, 0x7b, 0x7d, 0x7e}` — strictly
/// excluding non-display `0xc574` `ReturnClient`).
pub open spec fn spec_is_host_display_alloc_class(class_id: u32) -> bool {
    if class_id == 0x0073u32 || class_id == 0xc372u32 {
        true
    } else if class_id > 0xffffu32 {
        false
    } else {
        let hi = class_id & 0xff00u32;
        let lo = class_id & 0x00ffu32;
        (hi >= 0xc500u32 && hi <= 0xcb00u32)
            && (lo == 0x0070u32
                || lo == 0x0071u32
                || lo == 0x0072u32
                || lo == 0x0073u32
                || lo == 0x007au32
                || lo == 0x007bu32
                || lo == 0x007du32
                || lo == 0x007eu32)
    }
}

/// Runtime allowlist for host-only display RM allocation classes.
pub fn is_host_display_alloc_class(class_id: u32) -> (r: bool)
    ensures
        r == spec_is_host_display_alloc_class(class_id),
{
    if class_id == 0x0073u32 || class_id == 0xc372u32 {
        return true;
    }
    if class_id > 0xffffu32 {
        return false;
    }
    let hi = class_id & 0xff00u32;
    let lo = class_id & 0x00ffu32;
    (hi >= 0xc500u32 && hi <= 0xcb00u32)
        && (lo == 0x0070u32
            || lo == 0x0071u32
            || lo == 0x0072u32
            || lo == 0x0073u32
            || lo == 0x007au32
            || lo == 0x007bu32
            || lo == 0x007du32
            || lo == 0x007eu32)
}

/// Theorem: Every host-only display allocation class is strictly DENIED to guest VMs
/// both in the static allowlist (`allowlist::spec_classify_alloc_class`) AND on the
/// live guest RPC mediation path (`arch::spec_profile_alloc_kind` across all profiles).
pub proof fn lemma_host_display_classes_denied_to_guests(
    profile: SupportedProfile,
    class_id: u32,
)
    requires
        spec_is_host_display_alloc_class(class_id),
    ensures
        crate::allowlist::spec_classify_alloc_class(class_id) == Action::Deny,
        crate::rpc_med::spec_classify_alloc_class(class_id) == AllocClassKind::DisplaylessReject,
        spec_profile_alloc_kind(Some(profile), class_id)
            == Some(AllocClassKind::DisplaylessReject),
{
    assert(
        class_id != 0x0080u32
            && class_id != 0x2080u32
            && class_id != 0x90f1u32
            && class_id != 0xa06cu32
            && class_id != 0x9067u32
            && class_id != 0xc56fu32
            && class_id != 0xc36fu32
            && class_id != 0xc7c0u32
            && class_id != 0xc7b5u32
            && class_id != 0x0040u32
            && class_id != 0x003eu32
            && class_id != 0x0070u32
            && class_id != 0x50a0u32
            && class_id != 0x0000u32
            && class_id != 0x0041u32
            && class_id != 0xc561u32
            && class_id != 0xc369u32
            && class_id != 0xc365u32
            && class_id != 0xc076u32
            && class_id != 0x0079u32
            && class_id != 0x007eu32
            && class_id != 0x0078u32
            && class_id != 0x00deu32
            && class_id != 0xc997u32
            && class_id != 0xc9c0u32
            && class_id != 0xc9b0u32
            && class_id != 0xc9b7u32
            && class_id != 0xc96fu32
            && class_id != 0xca6fu32
            && class_id != 0xc9b5u32
            && class_id != 0xcab5u32
            && class_id != 0xcd97u32
            && class_id != 0xce97u32
            && class_id != 0xcdc0u32
            && class_id != 0xcec0u32
            && class_id != 0xcdb0u32
            && class_id != 0xcfb0u32
            && class_id != 0xcfb7u32
    ) by (bit_vector)
        requires
            class_id == 0x0073u32
                || class_id == 0xc372u32
                || (class_id <= 0xffffu32
                    && (class_id & 0xff00u32) >= 0xc500u32
                    && (class_id & 0xff00u32) <= 0xcb00u32
                    && ((class_id & 0x00ffu32) == 0x0070u32
                        || (class_id & 0x00ffu32) == 0x0071u32
                        || (class_id & 0x00ffu32) == 0x0072u32
                        || (class_id & 0x00ffu32) == 0x0073u32
                        || (class_id & 0x00ffu32) == 0x007au32
                        || (class_id & 0x00ffu32) == 0x007bu32
                        || (class_id & 0x00ffu32) == 0x007du32
                        || (class_id & 0x00ffu32) == 0x007eu32));
}

/// Pure spec: host-only display RM control commands (`NV0073_CTRL_*`,
/// `NVC372_CTRL_*`, and EVO/NVD display class prefix controls).
pub open spec fn spec_is_host_display_ctrl(cmd: u32) -> bool {
    let cls = cmd >> 16;
    spec_is_host_display_alloc_class(cls)
}

/// Runtime allowlist for host-only display RM control commands.
pub fn is_host_display_ctrl(cmd: u32) -> (r: bool)
    ensures
        r == spec_is_host_display_ctrl(cmd),
{
    is_host_display_alloc_class(cmd >> 16)
}

/// Theorem: Every host-only display control command is rejected locally on the live
/// guest RPC path (`CtrlLocalAction::DisplaylessNotSupported`) and never overlaps
/// `NV2080` board-wide clock/fan/power controls.
pub proof fn lemma_host_display_ctrls_never_nv2080(cmd: u32)
    requires
        spec_is_host_display_ctrl(cmd),
    ensures
        (cmd >> 16) != 0x2080u32,
        spec_classify_ctrl_local(cmd) == CtrlLocalAction::DisplaylessNotSupported,
{
    let cls = cmd >> 16;
    assert(cls != 0x2080u32) by (bit_vector)
        requires
            cls == 0x0073u32
                || cls == 0xc372u32
                || (cls <= 0xffffu32
                    && (cls & 0xff00u32) >= 0xc500u32
                    && (cls & 0xff00u32) <= 0xcb00u32
                    && ((cls & 0x00ffu32) == 0x0070u32
                        || (cls & 0x00ffu32) == 0x0071u32
                        || (cls & 0x00ffu32) == 0x0072u32
                        || (cls & 0x00ffu32) == 0x0073u32
                        || (cls & 0x00ffu32) == 0x007au32
                        || (cls & 0x00ffu32) == 0x007bu32
                        || (cls & 0x00ffu32) == 0x007du32
                        || (cls & 0x00ffu32) == 0x007eu32));
}

/// Theorem: `HOST_VIDEO_VM_ID` is non-zero and disjoint from every guest VM ID `1..=255`.
pub proof fn lemma_host_video_vm_id_disjoint_from_guests(guest_vm_id: u32)
    requires
        1u32 <= guest_vm_id && guest_vm_id <= 255u32,
    ensures
        HOST_VIDEO_VM_ID != 0u32,
        HOST_VIDEO_VM_ID != guest_vm_id,
{
}

/// Theorem: `PAGE_4K` divides `HOST_VIDEO_PDISP_BASE`, `HOST_VIDEO_PDISP_END`,
/// `HOST_VIDEO_VMM_4K_GUARD_BASE`, and `HOST_VIDEO_VMM_4K_GUARD_END`.
pub proof fn lemma_host_video_bar0_windows_aligned()
    ensures
        (HOST_VIDEO_PDISP_BASE as u64 % PAGE_4K) == 0,
        (HOST_VIDEO_PDISP_END as u64 % PAGE_4K) == 0,
        (HOST_VIDEO_VMM_4K_GUARD_BASE as u64 % WIN_2M) == 0,
        (HOST_VIDEO_VMM_4K_GUARD_END as u64 % WIN_2M) == 0,
{
}

} // verus!
