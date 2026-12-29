//! Phase 1 unit tests for opt-in Host Video Output (Option D) isolation core.

use vgpu_core::allowlist::{Action, classify_alloc_class};
use vgpu_core::fbheap::{BlockState, FbHeap};
use vgpu_core::host_video::{
    HOST_VIDEO_MIN_VRAM_BYTES, HOST_VIDEO_PDISP_BASE, HOST_VIDEO_PDISP_END, HOST_VIDEO_VM_ID,
    HOST_VIDEO_VMM_4K_GUARD_BASE, HOST_VIDEO_VMM_4K_GUARD_END, HybridBar0PageKind,
    classify_hybrid_bar0_page, hybrid_bar0_needs_4k_guard, is_host_display_alloc_class,
    is_host_display_ctrl, relocate_host_display_fb_offset, validate_host_vram_size,
};
use vgpu_core::types::{Generation, OwnerKey, VmId, VramSlice, WIN_2M};

#[test]
fn hybrid_bar0_classifies_display_traps_shadow_and_oob() {
    let bar0_16m = 0x0100_0000u32; // 16 MiB (GA102)
    let bar0_64m = 0x0400_0000u32; // 64 MiB (GB202)

    // Direct physical display strictly limited to [0x610000, 0x700000)
    assert_eq!(
        classify_hybrid_bar0_page(HOST_VIDEO_PDISP_BASE, bar0_16m, false),
        HybridBar0PageKind::DirectPhysDisplay
    );
    assert_eq!(
        classify_hybrid_bar0_page(HOST_VIDEO_PDISP_END - 4, bar0_16m, false),
        HybridBar0PageKind::DirectPhysDisplay
    );
    assert!(hybrid_bar0_needs_4k_guard(HOST_VIDEO_PDISP_BASE));
    assert!(hybrid_bar0_needs_4k_guard(HOST_VIDEO_PDISP_END - 4));

    // Boundaries just outside display MUST NOT be direct physical MMIO
    assert_eq!(
        classify_hybrid_bar0_page(HOST_VIDEO_PDISP_BASE - 4, bar0_16m, false),
        HybridBar0PageKind::ShadowRam
    );
    assert_eq!(
        classify_hybrid_bar0_page(HOST_VIDEO_PDISP_END, bar0_16m, false), // PRAMIN start!
        HybridBar0PageKind::ShadowRam
    );
    assert!(hybrid_bar0_needs_4k_guard(HOST_VIDEO_VMM_4K_GUARD_BASE));
    assert!(hybrid_bar0_needs_4k_guard(HOST_VIDEO_PDISP_END));
    assert!(!hybrid_bar0_needs_4k_guard(HOST_VIDEO_VMM_4K_GUARD_END));

    // Sensitive trigger pages must be TrappedKmmio (never DirectPhysDisplay)
    for &off in &[
        0x0000_1700u32, // PBUS BAR0_WINDOW
        0x0011_0100u32, // GSP CPUCTL
        0x0011_1388u32, // GSP RISC-V CPUCTL
        0x0081_0090u32, // Usermode doorbell
        0x0084_0100u32, // SEC2 CPUCTL
        0x00b8_1640u32, // CPU_INTR trigger
        0x00b8_30b0u32, // MMU_INVALIDATE
        0x00bb_0090u32, // VF doorbell
    ] {
        assert_eq!(
            classify_hybrid_bar0_page(off, bar0_16m, false),
            HybridBar0PageKind::TrappedKmmio,
            "offset {off:#x} must be TrappedKmmio"
        );
    }

    // Blackwell v3-only trigger pages (XAL BAR0 window + FSP EMEM)
    assert_eq!(
        classify_hybrid_bar0_page(0x0010_fd40, bar0_16m, false),
        HybridBar0PageKind::ShadowRam
    );
    assert_eq!(
        classify_hybrid_bar0_page(0x0010_fd40, bar0_64m, true),
        HybridBar0PageKind::TrappedKmmio
    );
    assert_eq!(
        classify_hybrid_bar0_page(0x008f_2ac0, bar0_16m, false),
        HybridBar0PageKind::ShadowRam
    );
    assert_eq!(
        classify_hybrid_bar0_page(0x008f_2ac0, bar0_64m, true),
        HybridBar0PageKind::TrappedKmmio
    );

    // Out-of-bounds & undersized BAR0 fail closed
    assert_eq!(
        classify_hybrid_bar0_page(bar0_16m, bar0_16m, false),
        HybridBar0PageKind::OutOfBounds
    );
    assert_eq!(
        classify_hybrid_bar0_page(HOST_VIDEO_PDISP_BASE, 0x0080_0000, false),
        HybridBar0PageKind::OutOfBounds
    );
}

#[test]
fn host_video_slice_fbheap_disjoint_and_surface_relocation() {
    // Size validation
    assert_eq!(validate_host_vram_size(0, 512 << 20), None);
    assert_eq!(validate_host_vram_size(32 << 20, 512 << 20), None); // < 64 MiB
    assert_eq!(validate_host_vram_size((64 << 20) + 4096, 512 << 20), None); // unaligned
    assert_eq!(validate_host_vram_size(512 << 20, 256 << 20), None); // > usable
    assert_eq!(
        validate_host_vram_size(HOST_VIDEO_MIN_VRAM_BYTES, 512 << 20),
        Some(HOST_VIDEO_MIN_VRAM_BYTES)
    );

    // Allocate host display slice + guest slice from the same Verus FbHeap
    let nblocks: usize = 128; // 256 MiB
    let fb_len = 128u64 * WIN_2M;
    let mut bstate = vec![BlockState::Reserved; nblocks];
    let mut bowner = vec![0u8; nblocks];
    let mut heap = FbHeap::init();
    assert_eq!(
        heap.build_from_usable_range(&mut bstate, &mut bowner, fb_len, WIN_2M, fb_len - WIN_2M),
        Ok(())
    );

    let ticket_res = heap.scrub_begin(&mut bstate, &mut bowner, 1, 96);
    assert!(ticket_res.is_ok());
    let Ok(ticket) = ticket_res else { return };
    let fence_res = heap.scrub_submit(ticket);
    assert!(fence_res.is_ok());
    let Ok(fence) = fence_res else { return };
    assert_eq!(
        heap.scrub_done(&mut bstate, &mut bowner, ticket, fence, 96, true, true),
        Ok(())
    );

    let host_owner = OwnerKey {
        vm: VmId(HOST_VIDEO_VM_ID),
        generation: Generation(1),
    };
    let guest_owner = OwnerKey {
        vm: VmId(1),
        generation: Generation(1),
    };

    let host_res = heap.alloc_slice(&mut bstate, &mut bowner, host_owner, 32);
    assert!(host_res.is_ok());
    let Ok(host_h) = host_res else { return };
    let guest_res = heap.alloc_slice(&mut bstate, &mut bowner, guest_owner, 32);
    assert!(guest_res.is_ok());
    let Ok(guest_h) = guest_res else { return };

    // Slices are strictly disjoint
    assert!(
        host_h.slice.base + host_h.slice.size <= guest_h.slice.base
            || guest_h.slice.base + guest_h.slice.size <= host_h.slice.base
    );

    // Valid display surface relocation lands strictly inside host slice
    let fb_opt = relocate_host_display_fb_offset(host_h.slice, 0x10_0000, 16 << 20);
    assert!(fb_opt.is_some());
    let Some(fb_surf) = fb_opt else { return };
    assert_eq!(fb_surf, host_h.slice.base + 0x10_0000);
    assert!(fb_surf >= host_h.slice.base);
    assert!(fb_surf + (16 << 20) <= host_h.slice.base + host_h.slice.size);

    // Boundary / overflow / zero-length / invalid slice fail closed
    assert_eq!(relocate_host_display_fb_offset(host_h.slice, 0, 0), None);
    assert_eq!(
        relocate_host_display_fb_offset(host_h.slice, host_h.slice.size, 4096),
        None
    );
    assert_eq!(
        relocate_host_display_fb_offset(host_h.slice, u64::MAX - 4095, 8192),
        None
    );
    assert_eq!(
        relocate_host_display_fb_offset(
            VramSlice {
                base: 0,
                size: HOST_VIDEO_MIN_VRAM_BYTES
            },
            0,
            4096
        ),
        None
    );
}

#[test]
fn host_display_classes_and_controls_disjoint_from_guests() {
    use vgpu_core::arch::{SupportedProfile, profile_classify_alloc_kind};
    use vgpu_core::rpc_med::{
        AllocClassKind, CtrlLocalAction, classify_alloc_class as classify_med_alloc,
        classify_ctrl_local,
    };

    let disp_classes = [
        0x0073u32, 0xc372, 0xc570, 0xc57d, 0xc57e, 0xc670, 0xc67d, 0xc770, 0xc870, 0xc970, 0xca70,
        0xcb70, 0xcb7e,
    ];
    let profiles = [
        SupportedProfile::Tu102Rtx2080Ti,
        SupportedProfile::Ga102Rtx3090,
        SupportedProfile::Ad102Rtx4090,
        SupportedProfile::Gb202Rtx5090,
        SupportedProfile::Gb10DgxSpark,
    ];
    for c in disp_classes {
        assert!(is_host_display_alloc_class(c), "class {c:#x} allowed for host display");
        assert_eq!(
            classify_alloc_class(c),
            Action::Deny,
            "display class {c:#x} must stay denied in static allowlist"
        );
        assert_eq!(
            classify_med_alloc(c),
            AllocClassKind::DisplaylessReject,
            "display class {c:#x} must be DisplaylessReject on live guest RPC path"
        );
        for p in profiles {
            assert_eq!(
                profile_classify_alloc_kind(Some(p), c),
                Some(AllocClassKind::DisplaylessReject),
                "display class {c:#x} must be DisplaylessReject for profile {p:?}"
            );
        }
        let cmd = (c << 16) | 0x0101;
        assert!(is_host_display_ctrl(cmd));
        assert_eq!(
            classify_ctrl_local(cmd),
            CtrlLocalAction::DisplaylessNotSupported,
            "display ctrl {cmd:#x} must be rejected locally on live guest RPC path"
        );
    }

    // 0xc574 (ReturnClient) is NOT a display class and MUST stay ReturnClient!
    assert!(!is_host_display_alloc_class(0xc574));
    assert_eq!(classify_med_alloc(0xc574), AllocClassKind::ReturnClient);

    // Non-display / board-wide power/clock/compute classes MUST be rejected
    for bad_cls in [0x0000u32, 0x0080, 0x2080, 0xc56f, 0xc574, 0xc7c0, 0xc7b5, 0xcbcb, 0x1_0073] {
        assert!(!is_host_display_alloc_class(bad_cls));
    }
    for bad_ctrl in [0x2080_1001u32, 0x2080_0501, 0x2080_2001, 0x0080_0292, 0xc56f_0101] {
        assert!(!is_host_display_ctrl(bad_ctrl));
    }
}
