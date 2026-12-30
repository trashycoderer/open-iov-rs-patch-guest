//! Guest driver ABI translation: lets a guest run a different NVIDIA driver
//! release than the host GSP-RM firmware.
//!
//! The guest driver talks to GSP-RM through RPCs whose parameter blocks are raw
//! C structs, so their layout changes between driver branches. This module sits
//! *in front of* the RPC mediator: a guest request is rewritten into the host
//! firmware's ABI before [`crate::mdev_rpc`] sees it, and the reply is rewritten
//! back. Every allow-list and address check in the mediator therefore keeps
//! operating on exactly the command IDs and offsets it was written for.
//!
//! - Commands are matched by name (at table generation time), because NVIDIA
//!   reuses internal command IDs for unrelated operations.
//! - A command missing from the host branch's headers is answered
//!   `NV_ERR_NOT_SUPPORTED` locally and never forwarded, except the few that
//!   `tools/abi_emit.py` lists as merely unpublished.
//! - FINN-serialized parameters have no fixed layout; if the command changed
//!   they are refused rather than guessed.
//!
//! The tables in [`crate::guest_abi_tables`] are generated, see `tools/`.

use vgpu_core::arch::SupportedProfile;

use crate::guest_abi_tables::{ENTRIES, HOST_R570, HOST_R580, MAPS, SEGS};
use crate::mdev_rpc::{
    NV_ERR_GENERIC, NV_ERR_NOT_SUPPORTED, RPC_FN_GET_GSP_STATIC_INFO, RPC_FN_GSP_RM_ALLOC,
    RPC_FN_GSP_RM_CONTROL,
};
use crate::rpc_codec::{ALLOC_HDR_SIZE, read_le_u32};

/// `abi_id` of a guest whose driver already matches the host firmware ABI.
pub const ABI_NATIVE: u32 = 0;

/// Bytes shared by every version of the `GSP_RM_CONTROL` header
/// (`hClient, hObject, cmd, status, paramsSize, flags`).
const CTRL_HDR_COMMON: usize = 24;
/// `RMAPI_RPC_FLAGS_SERIALIZED` / `RMAPI_ALLOC_FLAGS_SERIALIZED`.
const FLAG_SERIALIZED: u32 = 1 << 1;
/// Offset and size of `guestDriverVersion` in `rpc_set_guest_system_info_v03_00`.
const SYSINFO_VERSION_OFF: usize = 24;
const SYSINFO_VERSION_LEN: usize = 256;

/// One copy rule between a guest and a host parameter block.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Seg {
    pub(crate) guest_off: u32,
    pub(crate) host_off: u32,
    pub(crate) guest_len: u32,
    pub(crate) host_len: u32,
    pub(crate) count: u16,
    pub(crate) guest_stride: u16,
    pub(crate) host_stride: u16,
}

/// Semantic handling beyond moving fields.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Fix {
    /// Field moves only.
    Map,
    /// Not in the host branch's headers.
    Reject,
    /// `INTERNAL_INTR_GET_KERNEL_TABLE`: engine index renumbering and
    /// subtree range <-> bitmask conversion.
    IntrTable,
    /// `INTERNAL_INIT_USER_SHARED_DATA`: `bInit` was added in R580.
    InitRusd,
    /// `PMGR_PWR_MONITOR_GET_INFO`: R580 has channel roles the host cannot fill.
    PwrMonitorInfo,
    /// `PMGR_PWR_POLICY_GET_INFO`: R580 has policy roles the host cannot fill.
    PwrPolicyInfo,
}

impl Fix {
    /// Guest bytes that index a table and must read `0xff` ("none") in a
    /// successful reply: left at zero they would name entry 0.
    fn absent_indices(self) -> core::ops::Range<usize> {
        match self {
            Self::PwrMonitorInfo => 0x12..0x18,
            Self::PwrPolicyInfo => 0x4a..0x57,
            _ => 0..0,
        }
    }
}

/// Translation of one RM control command or alloc class.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Entry {
    pub(crate) guest_id: u32,
    pub(crate) host_id: u32,
    pub(crate) guest_size: u32,
    pub(crate) host_size: u32,
    pub(crate) seg_start: u32,
    pub(crate) seg_len: u32,
    pub(crate) fix: Fix,
}

/// Layout of `NV2080_CTRL_INTERNAL_INTR_GET_KERNEL_TABLE_PARAMS` on both sides.
#[derive(Debug, Clone, Copy)]
pub(crate) struct IntrLayout {
    pub(crate) entries: u32,
    pub(crate) host_subtree: u32,
    pub(crate) guest_subtree: u32,
    pub(crate) host_mask: bool,
    pub(crate) guest_mask: bool,
    /// `(host MC_ENGINE_IDX, guest MC_ENGINE_IDX)` pairs that differ.
    pub(crate) engine_remap: &'static [(u16, u16)],
}

/// Complete translation for one (host firmware, guest driver) pair.
#[derive(Debug, Clone, Copy)]
pub(crate) struct AbiMap {
    pub(crate) host_ctrl_hdr: usize,
    pub(crate) guest_ctrl_hdr: usize,
    pub(crate) ctrl_start: usize,
    pub(crate) ctrl_len: usize,
    pub(crate) class_start: usize,
    pub(crate) class_len: usize,
    pub(crate) static_info: usize,
    pub(crate) intr: IntrLayout,
}

/// A published driver release and the map it needs.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Release {
    pub(crate) version: (u32, u32, u32),
    pub(crate) map: u32,
}

/// Outcome of matching a guest driver version against the host firmware.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AbiResolution {
    /// Use this `abi_id` (`0` = no translation needed).
    Supported(u32),
    /// The version string could not be parsed; the caller keeps the native ABI.
    Unrecognized,
    /// A known-incompatible branch (`< 570`, `595..=619`; on GB10 all `>= 595`):
    /// refuse the guest.
    Unsupported,
}

/// What to do with a guest request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RequestAction {
    /// Hand `out[..len]` to the mediator.
    Forward(usize),
    /// Answer locally with this `rpc_result` and inner RM status.
    Reply {
        /// Outer RPC transport result.
        rpc_result: u32,
        /// Inner RM status written into the control/alloc header.
        status: u32,
    },
}

/// `NV2080_CTRL_CMD_EVENT_SET_NOTIFICATION`; its first parameter is the event number.
const CTRL_EVENT_SET_NOTIFICATION: u32 = 0x2080_0301;
/// Unpublished command without parameters that Windows 580.88 sends while starting.
/// 570.144 firmware does not have it.
const CTRL_WIN_START_NOTICE: u32 = 0x2081_010d;
/// Event numbers are far below this. Larger values are malformed, so the firmware
/// gets to refuse them.
const EVENT_LIMIT: u32 = 0x100;

/// `NV2080_NOTIFIERS_MAXCOUNT` of the host firmware. The control header tells the
/// two host branches apart.
fn host_event_count(m: &AbiMap) -> u32 {
    if m.host_ctrl_hdr == CTRL_HDR_COMMON {
        197 // 570.144
    } else {
        198 // 580.178.04
    }
}

const REJECT: RequestAction = RequestAction::Reply {
    rpc_result: 0,
    status: NV_ERR_NOT_SUPPORTED,
};
const MALFORMED: RequestAction = RequestAction::Reply {
    rpc_result: NV_ERR_GENERIC,
    status: NV_ERR_GENERIC,
};

// ---------------------------------------------------------------------------
// Version detection
// ---------------------------------------------------------------------------

/// Parses `580.95.05`, `572.83`, or a Windows `32.0.15.7283` file version.
fn parse_version(s: &[u8]) -> Option<(u32, u32, u32)> {
    let mut parts = [0u32; 4];
    let mut idx = 0usize;
    let mut digits = 0u32;
    for &b in s {
        match b {
            b'0'..=b'9' => {
                let p = parts.get_mut(idx)?;
                *p = p
                    .checked_mul(10)?
                    .checked_add(u32::from(b.saturating_sub(b'0')))?;
                digits = digits.saturating_add(1);
            }
            b'.' if digits > 0 => {
                idx = idx.saturating_add(1);
                digits = 0;
            }
            _ => break,
        }
    }
    let [major, minor, patch, build] = parts;
    if idx == 0 || major == 0 {
        return None;
    }
    if idx == 3 && major < 100 {
        // Windows `aa.b.cc.dddd`: the last five digits are the driver version.
        let v = patch
            .checked_rem(10)?
            .checked_mul(10_000)?
            .checked_add(build)?;
        return Some((v.checked_div(100)?, v.checked_rem(100)?, 0));
    }
    Some((major, minor, patch))
}

fn releases_for(profile: SupportedProfile) -> &'static [Release] {
    if profile == SupportedProfile::Gb10DgxSpark {
        HOST_R580
    } else {
        HOST_R570
    }
}

fn resolve_version(releases: &[Release], v: (u32, u32, u32)) -> AbiResolution {
    if v.0 < 570 || v.0 >= 595 {
        return AbiResolution::Unsupported;
    }
    // Windows R570 drivers are numbered 571..=574 and share the 570.144 ABI
    // (572.83 is verified on hardware).
    let v = if (571..=574).contains(&v.0) {
        (570, 144, 0)
    } else {
        v
    };
    // Exact release, else the closest older one; older than all -> the first.
    let mut best = releases.first();
    for r in releases {
        if r.version <= v {
            best = Some(r);
        }
    }
    best.map_or(AbiResolution::Unsupported, |r| {
        AbiResolution::Supported(r.map)
    })
}

/// Resolves the guest ABI from a `SET_GUEST_SYSTEM_INFO` (`fn 1`) payload.
#[must_use]
pub fn resolve_guest_abi(profile: SupportedProfile, sys_info: &[u8]) -> AbiResolution {
    let end = SYSINFO_VERSION_OFF
        .saturating_add(SYSINFO_VERSION_LEN)
        .min(sys_info.len());
    match sys_info
        .get(SYSINFO_VERSION_OFF..end)
        .and_then(parse_version)
    {
        // No tables exist for R620+. The mediator resizes the controls it knows on the
        // native R570 path (see `handle_rm_control`), so leave these guests to it.
        Some(v) if v.0 >= 620 && profile != SupportedProfile::Gb10DgxSpark => {
            AbiResolution::Supported(0)
        }
        Some(v) => resolve_version(releases_for(profile), v),
        None => AbiResolution::Unrecognized,
    }
}

// ---------------------------------------------------------------------------
// Table lookup
// ---------------------------------------------------------------------------

fn map_for(abi_id: u32) -> Option<&'static AbiMap> {
    MAPS.get(usize::try_from(abi_id.checked_sub(1)?).ok()?)
}

fn lookup(start: usize, len: usize, id: u32) -> Option<&'static Entry> {
    let table = ENTRIES.get(start..start.checked_add(len)?)?;
    let at = table.binary_search_by(|e| e.guest_id.cmp(&id)).ok()?;
    table.get(at)
}

fn segs_of(e: &Entry) -> &'static [Seg] {
    let start = usize::try_from(e.seg_start).unwrap_or(usize::MAX);
    let len = usize::try_from(e.seg_len).unwrap_or(usize::MAX);
    SEGS.get(start..start.saturating_add(len)).unwrap_or(&[])
}

fn to_usize(v: u32) -> usize {
    usize::try_from(v).unwrap_or(usize::MAX)
}

/// Size of the guest's `GSP_RM_CONTROL` header, or `None` for the native ABI.
#[must_use]
pub fn guest_ctrl_hdr(abi_id: u32) -> Option<usize> {
    map_for(abi_id).map(|m| m.guest_ctrl_hdr)
}

// ---------------------------------------------------------------------------
// Field copies
// ---------------------------------------------------------------------------

fn put(dst: &mut [u8], off: usize, src: &[u8]) {
    if let Some(d) = off
        .checked_add(src.len())
        .and_then(|end| dst.get_mut(off..end))
    {
        d.copy_from_slice(src);
    }
}

fn put_u32(dst: &mut [u8], off: usize, v: u32) {
    put(dst, off, &v.to_le_bytes());
}

/// Copies `min(src_len, dst_len)` bytes and zero-extends a wider destination.
/// Bytes missing from a truncated `src` leave the destination untouched.
fn copy_field(dst: &mut [u8], doff: usize, dlen: usize, src: &[u8], soff: usize, slen: usize) {
    let Some(s) = soff
        .checked_add(slen.min(dlen))
        .and_then(|end| src.get(soff..end))
    else {
        return;
    };
    let Some(d) = doff
        .checked_add(dlen)
        .and_then(|end| dst.get_mut(doff..end))
    else {
        return;
    };
    let (head, tail) = d.split_at_mut(s.len());
    head.copy_from_slice(s);
    tail.fill(0);
}

fn apply(segs: &[Seg], to_host: bool, src: &[u8], dst: &mut [u8]) {
    for s in segs {
        let (mut g, mut h) = (to_usize(s.guest_off), to_usize(s.host_off));
        let (gl, hl) = (to_usize(s.guest_len), to_usize(s.host_len));
        for _ in 0..s.count {
            if to_host {
                copy_field(dst, h, hl, src, g, gl);
            } else {
                copy_field(dst, g, gl, src, h, hl);
            }
            g = g.saturating_add(usize::from(s.guest_stride));
            h = h.saturating_add(usize::from(s.host_stride));
        }
    }
}

/// Reads subtree `i` as a bitmask from either representation.
fn read_subtree(p: &[u8], base: usize, is_mask: bool, i: usize) -> Option<u64> {
    if is_mask {
        let off = base.checked_add(i.checked_mul(8)?)?;
        let b: [u8; 8] = p.get(off..off.checked_add(8)?)?.try_into().ok()?;
        return Some(u64::from_le_bytes(b));
    }
    let off = base.checked_add(i.checked_mul(2)?)?;
    let (lo, hi) = (*p.get(off)?, *p.get(off.checked_add(1)?)?);
    if lo > hi || hi >= 64 {
        return Some(0); // NV2080_INTR_INVALID_SUBTREE
    }
    let mut mask = 0u64;
    for bit in lo..=hi {
        mask |= 1u64.checked_shl(u32::from(bit)).unwrap_or(0);
    }
    Some(mask)
}

fn write_subtree(p: &mut [u8], base: usize, is_mask: bool, i: usize, mask: u64) {
    if is_mask {
        put(
            p,
            base.saturating_add(i.saturating_mul(8)),
            &mask.to_le_bytes(),
        );
        return;
    }
    let range = if mask == 0 {
        [0xff, 0xff]
    } else {
        let hi = 63u32.saturating_sub(mask.leading_zeros());
        [
            u8::try_from(mask.trailing_zeros()).unwrap_or(0xff),
            u8::try_from(hi).unwrap_or(0xff),
        ]
    };
    put(p, base.saturating_add(i.saturating_mul(2)), &range);
}

/// Post-processes a guest-layout interrupt table built from host params `src`.
fn fix_intr_table(l: &IntrLayout, src: &[u8], dst: &mut [u8]) {
    const TABLE_OFF: usize = 4;
    const ENTRY_SIZE: usize = 16;
    const SUBTREES: usize = 7;
    let mut off = TABLE_OFF;
    for _ in 0..l.entries {
        if let Some(cur) = dst.get_mut(off..off.saturating_add(2)) {
            if let &mut [a, b] = cur {
                let idx = u16::from_le_bytes([a, b]);
                if let Some(&(_, g)) = l.engine_remap.iter().find(|&&(h, _)| h == idx) {
                    cur.copy_from_slice(&g.to_le_bytes());
                }
            }
        }
        off = off.saturating_add(ENTRY_SIZE);
    }
    if l.host_mask != l.guest_mask {
        for i in 0..SUBTREES {
            if let Some(m) = read_subtree(src, to_usize(l.host_subtree), l.host_mask, i) {
                write_subtree(dst, to_usize(l.guest_subtree), l.guest_mask, i, m);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Requests
// ---------------------------------------------------------------------------

fn forward_raw(req: &[u8], out: &mut [u8]) -> RequestAction {
    let Some(d) = out.get_mut(..req.len()) else {
        return MALFORMED;
    };
    d.copy_from_slice(req);
    RequestAction::Forward(req.len())
}

/// Splits a request body into `(params, trailing record padding ignored)`.
fn params_of(req: &[u8], hdr: usize, size: u32) -> Option<&[u8]> {
    req.get(hdr..hdr.checked_add(to_usize(size))?)
}

/// Builds `hdr | host params` in `out`, returning the total length.
fn build_host(
    e: &Entry,
    hdr: usize,
    size_off: usize,
    params: &[u8],
    out: &mut [u8],
) -> Option<usize> {
    let total = hdr.checked_add(to_usize(e.host_size))?;
    let body = out.get_mut(hdr..total)?;
    body.fill(0);
    apply(segs_of(e), true, params, body);
    put_u32(out, size_off, e.host_size);
    Some(total)
}

fn control_request(m: &AbiMap, req: &[u8], out: &mut [u8]) -> RequestAction {
    let (Some(common), Some(cmd), Some(size), Some(flags)) = (
        req.get(..CTRL_HDR_COMMON),
        read_le_u32(req, 8),
        read_le_u32(req, 16),
        read_le_u32(req, 20),
    ) else {
        return MALFORMED;
    };
    let Some(params) = params_of(req, m.guest_ctrl_hdr, size) else {
        return MALFORMED;
    };
    let Some(hdr) = out.get_mut(..m.host_ctrl_hdr) else {
        return MALFORMED;
    };
    if cmd == CTRL_EVENT_SET_NOTIFICATION
        && read_le_u32(params, 0).is_some_and(|ev| (host_event_count(m)..EVENT_LIMIT).contains(&ev))
    {
        // Newer guests register events that the host firmware does not know and so never
        // sends. It would answer INVALID_ARGUMENT, and Windows 580.88 then fails to start
        // (code 43) because of GPU_RC_RESET (197).
        return RequestAction::Reply {
            rpc_result: 0,
            status: 0,
        };
    }
    if cmd == CTRL_WIN_START_NOTICE && size == 0 && m.host_ctrl_hdr == CTRL_HDR_COMMON {
        // There is nothing to pass on or to return. The firmware would answer
        // NOT_SUPPORTED, which the driver turns into a failed start (code 43).
        return RequestAction::Reply {
            rpc_result: 0,
            status: 0,
        };
    }
    // R575+ `rmctrlFlags` / `rmctrlAccessRight` / `reserved0` are reply-only.
    hdr.fill(0);
    put(hdr, 0, common);

    let Some(e) = lookup(m.ctrl_start, m.ctrl_len, cmd) else {
        // Same ID, same layout: only the header may differ in size.
        let total = m.host_ctrl_hdr.saturating_add(params.len());
        let Some(body) = out.get_mut(m.host_ctrl_hdr..total) else {
            return MALFORMED;
        };
        body.copy_from_slice(params);
        return RequestAction::Forward(total);
    };
    if e.fix == Fix::Reject
        || (flags & FLAG_SERIALIZED != 0 && e.guest_size != 0)
        || size != e.guest_size
    {
        return REJECT;
    }
    let guest_has_binit = e.guest_size > e.host_size;
    if e.fix == Fix::InitRusd && guest_has_binit && params.first() == Some(&0) {
        // R580+ guests unlink the page on unload. The host page is shared by all
        // VMs and pre-R580 firmware has no unlink, so this is a local no-op.
        return RequestAction::Reply {
            rpc_result: 0,
            status: 0,
        };
    }
    put_u32(out, 8, e.host_id);
    let Some(total) = build_host(e, m.host_ctrl_hdr, 16, params, out) else {
        return MALFORMED;
    };
    if e.fix == Fix::InitRusd && !guest_has_binit {
        put(out, m.host_ctrl_hdr, &[1]);
    }
    RequestAction::Forward(total)
}

fn alloc_request(m: &AbiMap, req: &[u8], out: &mut [u8]) -> RequestAction {
    let (Some(hdr), Some(class), Some(size), Some(flags)) = (
        req.get(..ALLOC_HDR_SIZE),
        read_le_u32(req, 12),
        read_le_u32(req, 20),
        read_le_u32(req, 24),
    ) else {
        return MALFORMED;
    };
    let Some(e) = lookup(m.class_start, m.class_len, class) else {
        return forward_raw(req, out);
    };
    if size == 0 {
        return forward_raw(req, out); // optional parameters omitted
    }
    if flags & FLAG_SERIALIZED != 0 || size != e.guest_size {
        return REJECT;
    }
    let Some(params) = params_of(req, ALLOC_HDR_SIZE, size) else {
        return MALFORMED;
    };
    put(out, 0, hdr);
    build_host(e, ALLOC_HDR_SIZE, 20, params, out).map_or(MALFORMED, RequestAction::Forward)
}

/// Rewrites guest request `req` into the host ABI in `out`.
#[must_use]
pub fn translate_request(abi_id: u32, fn_num: u32, req: &[u8], out: &mut [u8]) -> RequestAction {
    let Some(m) = map_for(abi_id) else {
        return forward_raw(req, out);
    };
    match fn_num {
        RPC_FN_GSP_RM_CONTROL => control_request(m, req, out),
        RPC_FN_GSP_RM_ALLOC => alloc_request(m, req, out),
        RPC_FN_GET_GSP_STATIC_INFO => {
            // The payload is reply space only.
            let len = ENTRIES
                .get(m.static_info)
                .map_or(0, |e| to_usize(e.host_size));
            out.get_mut(..len).map_or(MALFORMED, |d| {
                d.fill(0);
                RequestAction::Forward(len)
            })
        }
        _ => forward_raw(req, out),
    }
}

// ---------------------------------------------------------------------------
// Replies
// ---------------------------------------------------------------------------

/// Starts a reply from the guest's own request, so its command ID, sizes and
/// guest-only fields survive the round trip.
fn echo<'a>(guest_req: &[u8], len: usize, out: &'a mut [u8]) -> Option<&'a mut [u8]> {
    let d = out.get_mut(..len)?;
    d.fill(0);
    let n = guest_req.len().min(len);
    d.get_mut(..n)?.copy_from_slice(guest_req.get(..n)?);
    Some(d)
}

fn control_reply(m: &AbiMap, greq: &[u8], hrsp: &[u8], out: &mut [u8]) -> Option<usize> {
    let cmd = read_le_u32(greq, 8)?;
    let size = read_le_u32(greq, 16)?;
    let total = m.guest_ctrl_hdr.checked_add(to_usize(size))?;
    if total > greq.len() {
        return None;
    }
    let d = echo(greq, total, out)?;
    copy_field(d, 0, 8, hrsp, 0, 8); // hClient, hObject
    copy_field(d, 12, 4, hrsp, 12, 4); // status
    copy_field(d, 20, 4, hrsp, 20, 4); // flags
    if m.guest_ctrl_hdr > CTRL_HDR_COMMON && m.host_ctrl_hdr == m.guest_ctrl_hdr {
        let n = m.guest_ctrl_hdr.saturating_sub(CTRL_HDR_COMMON);
        copy_field(d, CTRL_HDR_COMMON, n, hrsp, CTRL_HDR_COMMON, n);
    }
    let body = d.get_mut(m.guest_ctrl_hdr..)?;
    let hbody = hrsp.get(m.host_ctrl_hdr..).unwrap_or(&[]);
    match lookup(m.ctrl_start, m.ctrl_len, cmd) {
        None => {
            let n = body.len().min(hbody.len());
            copy_field(body, 0, n, hbody, 0, n);
        }
        Some(e) if e.fix != Fix::Reject && size == e.guest_size => {
            apply(segs_of(e), false, hbody, body);
            if e.fix == Fix::IntrTable && !hbody.is_empty() {
                fix_intr_table(&m.intr, hbody, body);
            }
            if read_le_u32(hrsp, 12) == Some(0) {
                if let Some(absent) = body.get_mut(e.fix.absent_indices()) {
                    absent.fill(0xff);
                }
            }
        }
        Some(_) => {}
    }
    Some(total)
}

fn alloc_reply(m: &AbiMap, greq: &[u8], hrsp: &[u8], out: &mut [u8]) -> Option<usize> {
    let class = read_le_u32(greq, 12)?;
    let Some(e) = lookup(m.class_start, m.class_len, class)
        .filter(|e| read_le_u32(greq, 20) == Some(e.guest_size))
    else {
        out.get_mut(..hrsp.len())?.copy_from_slice(hrsp);
        return Some(hrsp.len());
    };
    let total = ALLOC_HDR_SIZE.checked_add(to_usize(e.guest_size))?;
    let d = echo(greq, total, out)?;
    copy_field(d, 0, 20, hrsp, 0, 20); // handles, class, status
    apply(
        segs_of(e),
        false,
        hrsp.get(ALLOC_HDR_SIZE..).unwrap_or(&[]),
        d.get_mut(ALLOC_HDR_SIZE..)?,
    );
    Some(total)
}

/// Rewrites host-ABI reply `host_rsp` into the guest ABI in `out`, given the
/// guest's original request. Returns the reply length, or `None` if malformed.
#[must_use]
pub fn translate_reply(
    abi_id: u32,
    fn_num: u32,
    guest_req: &[u8],
    host_rsp: &[u8],
    out: &mut [u8],
) -> Option<usize> {
    let m = map_for(abi_id);
    match (m, fn_num) {
        (Some(m), RPC_FN_GSP_RM_CONTROL) => control_reply(m, guest_req, host_rsp, out),
        (Some(m), RPC_FN_GSP_RM_ALLOC) => alloc_reply(m, guest_req, host_rsp, out),
        (Some(m), RPC_FN_GET_GSP_STATIC_INFO) if !host_rsp.is_empty() => {
            let e = ENTRIES.get(m.static_info)?;
            let d = out.get_mut(..to_usize(e.guest_size))?;
            d.fill(0);
            apply(segs_of(e), false, host_rsp, d);
            Some(d.len())
        }
        _ => {
            out.get_mut(..host_rsp.len())?.copy_from_slice(host_rsp);
            Some(host_rsp.len())
        }
    }
}

/// Builds the guest-ABI reply for [`RequestAction::Reply`]: the original
/// request with its RM status replaced.
#[must_use]
pub fn local_reply(fn_num: u32, guest_req: &[u8], status: u32, out: &mut [u8]) -> Option<usize> {
    let d = echo(guest_req, guest_req.len(), out)?;
    match fn_num {
        RPC_FN_GSP_RM_CONTROL => put_u32(d, 12, status),
        RPC_FN_GSP_RM_ALLOC => put_u32(d, 16, status),
        _ => {}
    }
    Some(guest_req.len())
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    clippy::panic,
    clippy::too_many_lines
)]
mod tests {
    extern crate std;
    use super::*;
    use std::vec;
    use std::vec::Vec;

    const GA: SupportedProfile = SupportedProfile::Ga102Rtx3090;
    const SPARK: SupportedProfile = SupportedProfile::Gb10DgxSpark;
    const CTRL: u32 = RPC_FN_GSP_RM_CONTROL;
    const ALLOC: u32 = RPC_FN_GSP_RM_ALLOC;

    fn sys_info(v: &str) -> Vec<u8> {
        let mut p = vec![0u8; SYSINFO_VERSION_OFF + SYSINFO_VERSION_LEN];
        put(&mut p, SYSINFO_VERSION_OFF, v.as_bytes());
        p
    }
    fn abi(profile: SupportedProfile, v: &str) -> u32 {
        match resolve_guest_abi(profile, &sys_info(v)) {
            AbiResolution::Supported(id) => id,
            r => panic!("{v}: {r:?}"),
        }
    }
    fn ctrl(hdr: usize, cmd: u32, params: &[u8]) -> Vec<u8> {
        let mut r = vec![0u8; hdr];
        put_u32(&mut r, 0, 0xc1d0_0001);
        put_u32(&mut r, 4, 0x5c00_0002);
        put_u32(&mut r, 8, cmd);
        put_u32(&mut r, 16, u32::try_from(params.len()).unwrap());
        r.extend_from_slice(params);
        r
    }
    fn entry(id: u32, cmd: u32) -> &'static Entry {
        let m = map_for(id).unwrap();
        lookup(m.ctrl_start, m.ctrl_len, cmd).unwrap()
    }
    fn forward(id: u32, f: u32, req: &[u8]) -> Vec<u8> {
        let mut out = vec![0xaa; 65536];
        match translate_request(id, f, req, &mut out) {
            RequestAction::Forward(n) => out[..n].to_vec(),
            r @ RequestAction::Reply { .. } => panic!("{r:?}"),
        }
    }
    fn reply(id: u32, f: u32, greq: &[u8], hrsp: &[u8]) -> Vec<u8> {
        let mut out = vec![0xaa; 65536];
        let n = translate_reply(id, f, greq, hrsp, &mut out).unwrap();
        out[..n].to_vec()
    }

    #[test]
    fn versions_resolve() {
        for v in ["570.144", "572.83", "32.0.15.7283", "570.148.08"] {
            assert_eq!(abi(GA, v), 0, "{v}");
        }
        assert_eq!(abi(SPARK, "580.178.04"), 0);
        for v in [
            "570.211.01",
            "575.64.05",
            "580.95.05",
            "580.126.09",
            "590.48.01",
        ] {
            assert_ne!(abi(GA, v), 0, "{v}");
        }
        // An unpublished release uses the closest older one.
        assert_eq!(abi(GA, "580.126.19"), abi(GA, "580.126.18"));
        assert_eq!(abi(GA, "570.10"), abi(GA, "570.86.15"));
        for v in ["565.57.01", "595.45.04", "610.57.04", "32.0.16.1000"] {
            let r = resolve_guest_abi(GA, &sys_info(v));
            assert_eq!(r, AbiResolution::Unsupported, "{v}");
        }
        // R620+ takes the mediator's native path, except on GB10's R580 firmware.
        for v in ["620.10", "621.47", "32.0.16.2147"] {
            assert_eq!(abi(GA, v), 0, "{v}");
            let r = resolve_guest_abi(SPARK, &sys_info(v));
            assert_eq!(r, AbiResolution::Unsupported, "{v}");
        }
        for v in ["", "garbage", "580", "99999999999.1"] {
            let r = resolve_guest_abi(GA, &sys_info(v));
            assert_eq!(r, AbiResolution::Unrecognized, "{v}");
        }
        assert_eq!(resolve_guest_abi(GA, &[]), AbiResolution::Unrecognized);
    }

    #[test]
    fn native_is_byte_identical() {
        let req = ctrl(24, 0x2080_0a5c, &[7; 40]);
        assert_eq!(forward(0, CTRL, &req), req);
        assert_eq!(reply(0, CTRL, &req, &req), req);
        assert_eq!(guest_ctrl_hdr(0), None);
    }

    #[test]
    fn events_unknown_to_the_host_are_accepted_locally() {
        let act = |id: u32, ev: u32| {
            let mut p = [0u8; 20];
            put_u32(&mut p, 0, ev);
            put_u32(&mut p, 4, 2);
            let hdr = guest_ctrl_hdr(id).unwrap();
            let mut out = vec![0u8; 4096];
            translate_request(
                id,
                CTRL,
                &ctrl(hdr, CTRL_EVENT_SET_NOTIFICATION, &p),
                &mut out,
            )
        };
        let local = RequestAction::Reply {
            rpc_result: 0,
            status: 0,
        };
        // Windows 580.88 registers GPU_RC_RESET (197), new since 575.
        let win = abi(GA, "580.88");
        assert_eq!(act(win, 197), local);
        for ev in [0, 157, 196, EVENT_LIMIT, u32::MAX] {
            assert_eq!(act(win, ev), RequestAction::Forward(24 + 20), "{ev}");
        }
        // R580 host firmware knows 197 but not 198.
        let r590 = abi(SPARK, "590.48.01");
        assert_eq!(act(r590, 197), RequestAction::Forward(40 + 20));
        assert_eq!(act(r590, 198), local);
    }

    #[test]
    fn windows_start_notice_is_answered_locally() {
        let act = |id: u32, params: &[u8]| {
            let hdr = guest_ctrl_hdr(id).unwrap();
            let mut out = vec![0u8; 4096];
            let req = ctrl(hdr, CTRL_WIN_START_NOTICE, params);
            translate_request(id, CTRL, &req, &mut out)
        };
        let win = abi(GA, "580.88");
        let local = RequestAction::Reply {
            rpc_result: 0,
            status: 0,
        };
        assert_eq!(act(win, &[]), local);
        // Not the form we know: the firmware decides.
        assert_eq!(act(win, &[0; 4]), RequestAction::Forward(24 + 4));
        // R580 host firmware gets to answer it itself.
        assert_eq!(
            act(abi(SPARK, "590.48.01"), &[]),
            RequestAction::Forward(40)
        );
    }

    #[test]
    fn r580_header_shrinks_and_grows_back() {
        let id = abi(GA, "580.126.09");
        assert_eq!(guest_ctrl_hdr(id), Some(40));
        let m = map_for(id).unwrap();
        // NV0000_CTRL_CMD_SYSTEM_GET_BUILD_VERSION-like unlisted ID: raw params.
        let cmd = 0xc36f_0108;
        assert!(lookup(m.ctrl_start, m.ctrl_len, cmd).is_none());
        let greq = ctrl(40, cmd, &[1, 2, 3, 4]);
        let mut h = forward(id, CTRL, &greq);
        assert_eq!(h, ctrl(24, cmd, &[1, 2, 3, 4]));
        put(&mut h, 24, &[9, 8, 7, 6]);
        put_u32(&mut h, 12, 0x1f);
        let g = reply(id, CTRL, &greq, &h);
        assert_eq!(g.len(), 44);
        assert_eq!(read_le_u32(&g, 12), Some(0x1f));
        assert_eq!(&g[24..], &[&[0u8; 16][..], &[9, 8, 7, 6]].concat()[..]);
    }

    #[test]
    fn r570_guest_on_r580_host_header_grows() {
        let id = abi(SPARK, "570.144");
        let cmd = 0xc36f_0108;
        let h = forward(id, CTRL, &ctrl(24, cmd, &[1, 2, 3, 4]));
        assert_eq!(h, ctrl(40, cmd, &[1, 2, 3, 4]));
    }

    #[test]
    fn guest_only_and_reused_ids_never_reach_firmware() {
        // 0x20800a7a is CUDA_LIMIT_DISABLE on R570 but GET_HFRP_INFO on R580.
        let id = abi(GA, "580.126.09");
        let e = entry(id, 0x2080_0a7a);
        assert_eq!(e.fix, Fix::Reject);
        let greq = ctrl(40, e.guest_id, &vec![0; to_usize(e.guest_size)]);
        let mut out = vec![0; 65536];
        let r = translate_request(id, CTRL, &greq, &mut out);
        assert_eq!(r, REJECT);
        let n = local_reply(CTRL, &greq, NV_ERR_NOT_SUPPORTED, &mut out).unwrap();
        assert_eq!(n, greq.len());
        assert_eq!(read_le_u32(&out, 12), Some(NV_ERR_NOT_SUPPORTED));
    }

    #[test]
    fn malformed_requests_are_refused() {
        let id = abi(GA, "580.126.09");
        let mut out = vec![0; 65536];
        for n in 0..40 {
            for f in [CTRL, ALLOC] {
                let r = translate_request(id, f, &vec![0xff; n], &mut out);
                assert!(
                    matches!(r, RequestAction::Reply { .. }) || f == ALLOC,
                    "{f} {n}"
                );
            }
        }
        // paramsSize larger than the record.
        let mut req = ctrl(40, 0xc36f_0108, &[0; 4]);
        put_u32(&mut req, 16, u32::MAX);
        assert_eq!(translate_request(id, CTRL, &req, &mut out), MALFORMED);
        // Known command, wrong size; and serialized parameters.
        let e = entry(id, 0x2080_0a5c);
        let req = ctrl(40, e.guest_id, &[0; 4]);
        assert_eq!(translate_request(id, CTRL, &req, &mut out), REJECT);
        let mut req = ctrl(40, e.guest_id, &vec![0; to_usize(e.guest_size)]);
        put_u32(&mut req, 20, FLAG_SERIALIZED);
        assert_eq!(translate_request(id, CTRL, &req, &mut out), REJECT);
    }

    /// Published only since R575; the R570 firmware must get to answer it.
    #[test]
    fn thermal_query_reaches_the_host() {
        let id = abi(GA, "580.173.02");
        let p: Vec<u8> = (0..1432u32).map(|i| i.to_le_bytes()[0]).collect();
        for cmd in [0x2080_0513, 0x2080_8513] {
            let greq = ctrl(40, cmd, &p);
            let h = forward(id, CTRL, &greq);
            assert_eq!(read_le_u32(&h, 8), Some(cmd));
            assert_eq!(h[24..], p[..]);
            // The module may resend it under the other ID; the guest sees its own.
            let g = reply(id, CTRL, &greq, &ctrl(24, 0x2080_0513, &p));
            assert_eq!(read_le_u32(&g, 8), Some(cmd));
            assert_eq!(g[40..], p[..]);
        }
    }

    fn words(len: usize, w: &[(usize, u32)]) -> Vec<u8> {
        let mut p = vec![0u8; len];
        for &(off, v) in w {
            put_u32(&mut p, off, v);
        }
        p
    }

    /// Values an RTX 3070 on 570.144 firmware really answered (240 W board limit).
    #[test]
    fn power_limits_reach_an_r580_guest() {
        let id = abi(GA, "580.173.02");
        let greq = ctrl(40, 0x2080_a618, &[0; 8620]);
        let hreq = forward(id, CTRL, &greq);
        assert_eq!(hreq[..], ctrl(24, 0x2080_a618, &[0; 8236])[..]);

        let policy2 = 0x58 + 2 * 216;
        let host = words(
            8236,
            &[
                (0x00, 0x130),
                (0x04, 0x7_f7ff),
                (0x28, 0x00ff_ff02),
                (0x44, 0xffff_02ff),
                (0x48, 0x00ff_0e0f),
                (policy2, 0x30),
                (policy2 + 0x08, 100_000),
                (policy2 + 0x0c, 240_000),
                (policy2 + 0x10, 240_000),
                (policy2 + 0xc8, 1),
                (policy2 + 0xcc, 1),
                (0x58 + 31 * 216 + 0xcc, 7),
                (0x1b58, 0x3fff),
                (0x1ffc, 0x7fff_ffff),
            ],
        );
        let g = reply(id, CTRL, &greq, &ctrl(24, 0x2080_a618, &host));
        let g = &g[40..];
        assert_eq!(g.len(), 8620);
        // Role 0 names the board policy; roles the host cannot fill name none.
        assert_eq!(g[0x28..0x2b], [2, 0xff, 0xff]);
        assert_eq!(g[0x47..0x4a], [0xff, 0x0f, 0x0e]);
        assert!(g[0x4a..0x57].iter().all(|&b| b == 0xff));
        let p = 0x58 + usize::from(g[0x28]) * 228;
        for (off, want) in [
            (p, 0x30),
            (p + 0x08, 100_000),
            (p + 0x0c, 240_000),
            (p + 0x10, 240_000),
            (p + 0xd4, 1),
            (p + 0xd8, 1),
            (0x58 + 31 * 228 + 0xd8, 7),
            (0x1cd8, 0x3fff),
            (0x217c, 0x7fff_ffff),
        ] {
            assert_eq!(read_le_u32(g, off), Some(want), "{off:#x}");
        }
    }

    #[test]
    fn power_channels_reach_an_r580_guest() {
        let id = abi(GA, "580.173.02");
        let greq = ctrl(40, 0x2080_a612, &[0; 11680]);
        let hreq = forward(id, CTRL, &greq);
        assert_eq!(hreq[..], ctrl(24, 0x2080_a612, &[0; 3608])[..]);

        let host = words(
            3608,
            &[
                (0x00, 1),
                (0x08, 0x000c_9cf3),
                (0x0c, 1),
                (0x10, 0x0064_ff00),
                (0x14 + 12 * 64, 0xf101),
                (0x14 + 12 * 64 + 0x08, 0x1000),
                (0x14 + 12 * 64 + 0x14, 0x1000),
                (0x14 + 12 * 64 + 0x1c, 0x000c_0b00),
                (0x814, 0x381f),
                (0x818, 0xa00),
            ],
        );
        let mut hrsp = ctrl(24, 0x2080_a612, &host);
        let g = reply(id, CTRL, &greq, &hrsp);
        let g = &g[40..];
        assert_eq!(g.len(), 11680);
        assert_eq!(
            g[0x10..0x1a],
            [0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 100, 0]
        );
        let c = 0x1c + 12 * 316;
        for (off, want) in [
            (0x08, 0x000c_9cf3),
            (c, 0xf101),
            (c + 0x0c, 0x1000),
            (c + 0x18, 0x1000),
            (c + 0x20, 0x000c_0b00),
            (0x279c, 0x381f),
            (0x27a0, 0xa00),
        ] {
            assert_eq!(read_le_u32(g, off), Some(want), "{off:#x}");
        }
        // A refused query stays refused and carries no invented indices.
        put_u32(&mut hrsp, 12, 0x1f);
        let g = reply(id, CTRL, &greq, &hrsp);
        assert_eq!(read_le_u32(&g, 12), Some(0x1f));
        assert_eq!(g[40 + 0x12], 0);
    }

    /// The live reading and the limit in force have one layout on both sides.
    #[test]
    fn live_power_is_forwarded_unchanged() {
        let id = abi(GA, "580.173.02");
        for (cmd, n) in [(0x2080_a613, 16916), (0x2080_a61f, 8)] {
            let p: Vec<u8> = (0..n).map(|i: u32| i.to_le_bytes()[0]).collect();
            let greq = ctrl(40, cmd, &p);
            assert_eq!(forward(id, CTRL, &greq)[24..], p[..]);
            assert_eq!(reply(id, CTRL, &greq, &ctrl(24, cmd, &p))[40..], p[..]);
        }
    }

    #[test]
    fn rusd_unlink_stays_local() {
        let id = abi(GA, "580.126.09");
        let e = entry(id, 0x2080_0afe);
        assert_eq!(e.fix, Fix::InitRusd);
        let mut p = vec![0u8; to_usize(e.guest_size)];
        let addr = 0x1234_5000u64;
        let off = to_usize(segs_of(e)[0].guest_off);
        put(&mut p, off, &addr.to_le_bytes());
        let mut out = vec![0; 65536];
        let r = translate_request(id, CTRL, &ctrl(40, e.guest_id, &p), &mut out);
        assert_eq!(
            r,
            RequestAction::Reply {
                rpc_result: 0,
                status: 0
            }
        );
        p[0] = 1;
        let h = forward(id, CTRL, &ctrl(40, e.guest_id, &p));
        assert_eq!(h[24..32], addr.to_le_bytes());
    }

    #[test]
    fn interrupt_table_is_converted() {
        let id = abi(GA, "580.126.09");
        let m = map_for(id).unwrap();
        let e = entry(id, 0x2080_0a5c);
        assert_eq!(e.fix, Fix::IntrTable);
        assert_ne!(m.intr.host_mask, m.intr.guest_mask);
        let greq = ctrl(40, e.guest_id, &vec![0; to_usize(e.guest_size)]);
        let mut host = vec![0u8; to_usize(e.host_size)];
        put_u32(&mut host, 0, 2);
        let (h_idx, g_idx) = m.intr.engine_remap[0];
        put(&mut host, 4, &h_idx.to_le_bytes());
        put(&mut host, 20, &5u16.to_le_bytes());
        for i in 0..7 {
            write_subtree(
                &mut host,
                to_usize(m.intr.host_subtree),
                m.intr.host_mask,
                i,
                0,
            );
        }
        write_subtree(
            &mut host,
            to_usize(m.intr.host_subtree),
            m.intr.host_mask,
            1,
            0b1100,
        );
        let g = reply(id, CTRL, &greq, &ctrl(24, e.host_id, &host));
        let p = &g[40..];
        assert_eq!(read_le_u32(p, 0), Some(2));
        assert_eq!(p[4..6], g_idx.to_le_bytes());
        assert_eq!(p[20..22], 5u16.to_le_bytes());
        let base = to_usize(m.intr.guest_subtree);
        assert_eq!(read_subtree(p, base, m.intr.guest_mask, 0), Some(0));
        assert_eq!(read_subtree(p, base, m.intr.guest_mask, 1), Some(0b1100));
    }

    #[test]
    fn static_info_moves_known_fields() {
        // Offsets the mediator itself relies on: R570 / R580 hInternalClient.
        let id = abi(GA, "580.126.09");
        let h = forward(id, RPC_FN_GET_GSP_STATIC_INFO, &[]);
        assert_eq!(h.len(), 1656);
        let mut host = vec![0u8; 1656];
        put_u32(&mut host, 1600, 0xc1e0_0004);
        put(&mut host, 1536, &0x1122_3344_5566u64.to_le_bytes());
        let g = reply(id, RPC_FN_GET_GSP_STATIC_INFO, &[], &host);
        assert_eq!(g.len(), 1792);
        assert_eq!(read_le_u32(&g, 1728), Some(0xc1e0_0004));
        assert_eq!(g[1664..1672], 0x1122_3344_5566u64.to_le_bytes());
    }

    #[test]
    fn alloc_params_round_trip() {
        for (map_idx, m) in MAPS.iter().enumerate() {
            let id = u32::try_from(map_idx).unwrap() + 1;
            for e in &ENTRIES[m.class_start..m.class_start + m.class_len] {
                let mut greq = vec![0u8; ALLOC_HDR_SIZE];
                put_u32(&mut greq, 12, e.guest_id);
                put_u32(&mut greq, 20, e.guest_size);
                greq.resize(ALLOC_HDR_SIZE + to_usize(e.guest_size), 0);
                let mut out = vec![0; 65536];
                let RequestAction::Forward(n) = translate_request(id, ALLOC, &greq, &mut out)
                else {
                    panic!("map {id} class {:#x}", e.guest_id);
                };
                assert_eq!(n, ALLOC_HDR_SIZE + to_usize(e.host_size));
                assert_eq!(read_le_u32(&out, 12), Some(e.host_id));
                assert_eq!(read_le_u32(&out, 20), Some(e.host_size));
                assert_eq!(reply(id, ALLOC, &greq, &out[..n]), greq);
            }
        }
    }

    /// Every generated rule stays inside both structs, never overlaps on the
    /// destination side, and each lookup table is strictly sorted.
    #[test]
    fn generated_tables_are_sound() {
        for r in HOST_R570.iter().chain(HOST_R580) {
            assert!(to_usize(r.map) <= MAPS.len());
        }
        for h in [HOST_R570, HOST_R580] {
            assert!(h.windows(2).all(|w| w[0].version < w[1].version));
        }
        for m in MAPS {
            assert_eq!(ENTRIES[m.static_info].guest_id, RPC_FN_GET_GSP_STATIC_INFO);
            for (s, l) in [(m.ctrl_start, m.ctrl_len), (m.class_start, m.class_len)] {
                assert!(
                    ENTRIES[s..s + l]
                        .windows(2)
                        .all(|w| w[0].guest_id < w[1].guest_id)
                );
            }
        }
        for e in ENTRIES {
            // Class 0 is NV01_ROOT; the static-info entry has no host ID.
            assert!(e.fix == Fix::Reject || e.host_id != 0 || [0, 65].contains(&e.guest_id));
            let end = to_usize(e.seg_start) + to_usize(e.seg_len);
            assert!(end <= SEGS.len());
            let mut g = vec![false; to_usize(e.guest_size)];
            let mut h = vec![false; to_usize(e.host_size)];
            for s in segs_of(e) {
                assert!(s.count > 0 && s.guest_len > 0 && s.host_len > 0);
                for i in 0..usize::from(s.count) {
                    let go = to_usize(s.guest_off) + i * usize::from(s.guest_stride);
                    let ho = to_usize(s.host_off) + i * usize::from(s.host_stride);
                    for b in &mut g[go..go + to_usize(s.guest_len)] {
                        assert!(!core::mem::replace(b, true), "{:#x}", e.guest_id);
                    }
                    for b in &mut h[ho..ho + to_usize(s.host_len)] {
                        assert!(!core::mem::replace(b, true), "{:#x}", e.guest_id);
                    }
                }
            }
        }
    }

    /// Commands the mediator inspects by offset must still be known to it after
    /// translation: a listed host ID is never one the guest could alias.
    #[test]
    fn mapped_controls_carry_host_sizes() {
        for (map_idx, m) in MAPS.iter().enumerate() {
            let id = u32::try_from(map_idx).unwrap() + 1;
            for e in &ENTRIES[m.ctrl_start..m.ctrl_start + m.ctrl_len] {
                let total = to_usize(e.guest_size.max(e.host_size)) + 40;
                if e.fix == Fix::Reject || total > 65536 {
                    continue;
                }
                let mut p = vec![0u8; to_usize(e.guest_size)];
                if let (Fix::InitRusd, Some(b)) = (e.fix, p.first_mut()) {
                    *b = 1;
                }
                let h = forward(id, CTRL, &ctrl(m.guest_ctrl_hdr, e.guest_id, &p));
                assert_eq!(h.len(), m.host_ctrl_hdr + to_usize(e.host_size));
                assert_eq!(read_le_u32(&h, 8), Some(e.host_id));
                assert_eq!(read_le_u32(&h, 16), Some(e.host_size));
            }
        }
    }
}
