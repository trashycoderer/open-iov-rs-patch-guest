#!/usr/bin/env python3
"""Emit `hw/src/guest_abi_tables.rs` from `abi_extract.py` JSON files.

    abi_emit.py <json-dir> <out.rs> <report.md>

For every supported host firmware ABI and every guest driver release this
computes how each RM control / alloc parameter block must be rearranged.
Commands are matched by NAME, never by number: NVIDIA reuses internal IDs.
"""
import glob
import json
import os
import sys

HOSTS = ["570.144", "580.178.04"]

# Controls renamed (and renumbered) without a change in meaning.
CTRL_ALIAS = {
    "NV2080_CTRL_CMD_INTERNAL_PERF_PFM_REQ_HNDLR_DEPENDENCY_CHECK":
        "NV2080_CTRL_CMD_INTERNAL_PERF_PFM_REQ_HNDLR_PRH_DEPENDENCY_CHECK",
}
# First published by a later branch than the host's, so the host headers cannot tell
# whether its firmware has them. Forwarded unchanged; the firmware decides.
UNPUBLISHED = {
    "NV2080_CTRL_CMD_THERMAL_SYSTEM_EXECUTE_V2",
    "NV2080_CTRL_CMD_THERMAL_SYSTEM_EXECUTE_V2_PHYSICAL",
}
# Controls NVIDIA does not publish, so their layouts come from recorded replies (570.144 on
# an RTX 3070, 580.178.04 on GP100 and GV100): {(host, guest branch): {id: entry}}.
# Bytes whose position the recordings do not settle are left out, never guessed.
# Segments: (guest_off, host_off, guest_len, host_len, count, guest_stride, host_stride).
RECORDED = {
    ("570.144", 580): {
        # PMGR_PWR_MONITOR_GET_INFO: longer header, 32 channels of 316 instead of 64 bytes.
        # A channel's word at +4 (fixed voltage) is not carried over.
        0x2080A612: ("PMGR_PWR_MONITOR_GET_INFO", 0x2080A612, 11680, 3608, (
            (0x00, 0x00, 0x12, 0x12, 1, 0, 0),
            (0x18, 0x12, 0x02, 0x02, 1, 0, 0),
            (0x1C, 0x14, 0x04, 0x04, 32, 316, 64),
            (0x28, 0x1C, 0x38, 0x38, 32, 316, 64),
            (0x279C, 0x814, 0x604, 0x604, 1, 0, 0),
        ), "PwrMonitorInfo"),
        # PMGR_PWR_POLICY_GET_INFO: 32 policies of 228 instead of 216 bytes. The policy
        # roles from +0x4a on are not carried over.
        0x2080A618: ("PMGR_PWR_POLICY_GET_INFO", 0x2080A618, 8620, 8236, (
            (0x00, 0x00, 0x4A, 0x4A, 1, 0, 0),
            (0x58, 0x58, 0xBC, 0xBC, 32, 228, 216),
            (0x12C, 0x120, 0x10, 0x10, 32, 228, 216),
            (0x1CD8, 0x1B58, 0x4D4, 0x4D4, 1, 0, 0),
        ), "PwrPolicyInfo"),
    },
}
FIELD_ALIAS = [{"pollFrequencyMs", "pollIntervalMs"}]

STATIC, CTRL, CLASS = "GspStaticConfigInfo", "ctrl", "class"
INTR_TABLE = "NV2080_CTRL_CMD_INTERNAL_INTR_GET_KERNEL_TABLE"
INIT_RUSD = "NV2080_CTRL_CMD_INTERNAL_INIT_USER_SHARED_DATA"
MAX_BODY = 65080 - 40


def vkey(v):
    return tuple(map(int, v.split(".")))


def shape(t, names=True):
    if t["k"] == "arr":
        return ("a", t["n"], shape(t["e"], names))
    if t["k"] in ("struct", "union"):
        return (t["k"], t["s"], tuple((n if names else "", o, shape(x, names)) for n, o, x in t["f"]))
    return ("i", t["s"])


def segs(h, g, ho, go, out, notes, path=""):
    """Append (guest_off, host_off, guest_len, host_len, count, gstride, hstride)."""
    if shape(h) == shape(g):
        out.append((go, ho, g["s"], h["s"], 1, 0, 0))
        return
    if h["k"] != g["k"]:
        notes.append(f"`{path}` changed kind; not translated")
        return
    if h["k"] == "union":
        n = min(h["s"], g["s"])
        out.append((go, ho, n, n, 1, 0, 0))
        notes.append(f"`{path or 'params'}` is a union with changed members; copied raw")
    elif h["k"] == "struct":
        gf = {n: (o, t) for n, o, t in g["f"]}
        seen = set()
        for n, o, t in h["f"]:
            m = n
            for al in FIELD_ALIAS:
                if n in al and n not in gf:
                    m = next((x for x in al if x in gf), n)
            if m in gf:
                seen.add(m)
                segs(t, gf[m][1], ho + o, go + gf[m][0], out, notes, f"{path}.{n}".lstrip("."))
            else:
                notes.append(f"`{path}.{n}` exists only on the host".replace("`.", "`"))
        for n in gf:
            if n not in seen:
                notes.append(f"`{path}.{n}` exists only in the guest".replace("`.", "`"))
    elif h["k"] == "arr":
        n = min(h["n"], g["n"])
        if h["n"] != g["n"]:
            notes.append(f"`{path}` has {h['n']} host / {g['n']} guest elements")
        if not n:
            return
        hs, gs = h["s"] // h["n"], g["s"] // g["n"]
        if shape(h["e"]) == shape(g["e"]):
            out.append((go, ho, n * gs, n * hs, 1, 0, 0))
            return
        one = []
        segs(h["e"], g["e"], 0, 0, one, notes, path + "[]")
        for a, b, gl, hl, c, x, y in merge(one):
            if c == 1:
                out.append((go + a, ho + b, gl, hl, n, gs, hs))
            else:
                out.extend((go + i * gs + a, ho + i * hs + b, gl, hl, c, x, y) for i in range(n))
    else:
        notes.append(f"`{path}` is {h['s']} bytes on the host, {g['s']} in the guest")
        out.append((go, ho, g["s"], h["s"], 1, 0, 0))


def merge(s):
    out = []
    for x in s:
        if out:
            p = out[-1]
            if p[4] == x[4] == 1 and p[2] == p[3] and x[2] == x[3] and p[0] + p[2] == x[0] and p[1] + p[3] == x[1]:
                out[-1] = (p[0], p[1], p[2] + x[2], p[3] + x[3], 1, 0, 0)
                continue
        out.append(x)
    return tuple(out)


class Abi:
    def __init__(self, j):
        self.j = j
        self.version = j["version"]
        self.structs = j["structs"]

    def params(self, cid, named):
        e = self.j["exports"].get(str(cid))
        name = e[0] if e and e[0] else named
        return self.structs.get(name)


def build(host, guest):
    """-> (ctrl entries, class entries, static segs, notes)"""
    ctrl, notes = {}, {}
    hc, gc = host.j["ctrls"], guest.j["ctrls"]
    host_by_id = {}
    for n, (i, _) in hc.items():
        host_by_id.setdefault(i, []).append(n)
    guest_by_id = {}
    for n, (i, p) in gc.items():
        guest_by_id.setdefault(i, []).append((n, p))
    for gid, names in sorted(guest_by_id.items()):
        target = next(((n, p, hc[n]) for n, p in names if n in hc), None) or \
                 next(((n, p, hc[CTRL_ALIAS[n]]) for n, p in names if CTRL_ALIAS.get(n) in hc), None)
        name, gp = names[0]
        if target is None and name in UNPUBLISHED:
            continue
        if target is None:
            other = [n for n in host_by_id.get(gid, []) if n not in gc]
            a = host.params(gid, hc[other[0]][1]) if other else None
            b = guest.params(gid, gp)
            if a and b and shape(a, False) == shape(b, False):
                continue  # plain rename: same ID, same parameter block
            ctrl[gid] = (0, 0, 0, (), "Reject")
            notes[gid] = (name, ["not in the host branch's headers; answered `NOT_SUPPORTED`"])
            continue
        name, gp, (hid, hp) = target
        a, b = host.params(hid, hp), guest.params(gid, gp)
        if a is None and b is None:
            if hid != gid:
                ctrl[gid] = (hid, 0, 0, (), "Map")
                notes[gid] = (name, ["renumbered"])
            continue
        if a is None or b is None:
            raise SystemExit(f"{guest.version}: {name}: parameter block appeared or vanished")
        fix = "Map"
        if name == INTR_TABLE and (shape(a) != shape(b) or host.j["mc_engine_idx"] != guest.j["mc_engine_idx"]):
            fix = "IntrTable"
        if name == INIT_RUSD and shape(a) != shape(b):
            fix = "InitRusd"
        if hid == gid and fix == "Map" and shape(a, False) == shape(b, False):
            continue
        n, s = [], []
        segs(a, b, 0, 0, s, n)
        ctrl[gid] = (hid, b["s"], a["s"], merge(s), fix)
        if hid != gid:
            n.insert(0, f"renumbered (host 0x{hid:08x})")
        if max(a["s"], b["s"]) > MAX_BODY:
            n.append("exceeds one RPC record")
        notes[gid] = (name, n)
    for gid, (name, *e) in RECORDED.get((host.version, vkey(guest.version)[0]), {}).items():
        assert gid not in guest_by_id, f"{name} is published now"
        ctrl[gid] = tuple(e)
        notes[gid] = (name, ["unpublished; layout taken from recorded replies"])
    cls, cnotes = {}, {}
    for c, (gid, gp) in guest.j["classes"].items():
        if c not in host.j["classes"]:
            continue  # unknown classes are refused by the mediator/firmware as before
        hid, hp = host.j["classes"][c]
        assert hid == gid, c
        a, b = host.structs.get(hp), guest.structs.get(gp)
        if a is None or b is None or shape(a, False) == shape(b, False):
            continue
        n, s = [], []
        segs(a, b, 0, 0, s, n)
        cls[gid] = (hid, b["s"], a["s"], merge(s), "Map")
        cnotes[gid] = (c, n)
    a, b = host.structs[STATIC], guest.structs[STATIC]
    s, n = [], []
    segs(a, b, 0, 0, s, n)
    return ctrl, cls, (0, b["s"], a["s"], merge(s), "Map"), notes, cnotes, n


def ctrl_hdr(v):
    # rpc_gsp_rm_control_v03_00 grew from 24 to 40 bytes with R575.
    return 24 if vkey(v)[0] < 575 else 40


def intr_off(host, guest):
    def find(a):
        cid, p = a.j["ctrls"][INTR_TABLE]
        f = {n: (o, t) for n, o, t in a.params(cid, p)["f"]}
        t = f["table"][1]
        assert f["tableLen"][0] == 0 and t["e"]["f"][0][:2] == ["engineIdx", 0]
        sm = f["subtreeMap"][1]
        mask = len(sm["e"]["f"]) == 1
        return f["table"][0], t["s"] // t["n"], t["n"], f["subtreeMap"][0], sm["n"], mask
    (ht, hs, hn, hsm, hc, hm), (gt, gs, gn, gsm, gc, gm) = find(host), find(guest)
    assert (ht, hs, hn, hc) == (gt, gs, gn, gc) == (4, 16, gn, 7)
    he, ge = host.j["mc_engine_idx"], guest.j["mc_engine_idx"]
    remap = sorted((v, ge[k]) for k, v in he.items() if k in ge and ge[k] != v and not k.endswith("_MAX"))
    return gn, hsm, gsm, hm, gm, remap


def main():
    src, out_rs, out_md = sys.argv[1:4]
    abis = sorted((Abi(json.load(open(p))) for p in glob.glob(os.path.join(src, "*.json"))),
                  key=lambda a: vkey(a.version))
    byv = {a.version: a for a in abis}
    pool, pool_idx, maps, map_idx, rows = [], {}, [], {}, {h: [] for h in HOSTS}
    report = {}

    def intern(s):
        if s not in pool_idx:
            pool_idx[s] = len(pool)
            pool.extend(s)
        return pool_idx[s]

    for h in HOSTS:
        host = byv[h]
        for g in abis:
            ctrl, cls, st, notes, cnotes, snotes = build(host, g)
            same = not ctrl and not cls and shape(host.structs[STATIC], False) == shape(g.structs[STATIC], False) \
                and ctrl_hdr(h) == ctrl_hdr(g.version)
            if same:
                rows[h].append((g.version, 0))
                continue
            key = (ctrl_hdr(h), ctrl_hdr(g.version), tuple(sorted(ctrl.items())), tuple(sorted(cls.items())), st,
                   str(intr_off(host, g)))
            if key not in map_idx:
                map_idx[key] = len(maps) + 1
                maps.append((h, g.version, key, intr_off(host, g)))
            rows[h].append((g.version, map_idx[key]))
            report[(h, g.version)] = (notes, cnotes, snotes)

    entries = []

    def add(items):
        start = len(entries)
        for gid, (hid, gs, hs, s, fix) in items:
            entries.append((gid, hid, gs, hs, intern(s), len(s), fix))
        return start, len(items)

    o = ["//! Generated by `tools/abi_emit.py` from NVIDIA's open-gpu-kernel-modules headers.",
         "//! DO NOT EDIT: rerun `tools/gen_guest_abi.sh`. Contains only IDs, offsets and sizes.",
         "#![allow(clippy::unreadable_literal, clippy::too_many_lines, clippy::too_many_arguments)]", "",
         "use crate::guest_abi::{AbiMap, Entry, Fix, IntrLayout, Release, Seg};", "",
         "const fn s(guest_off: u32, host_off: u32, guest_len: u32, host_len: u32, count: u16, guest_stride: u16, host_stride: u16) -> Seg {",
         "    Seg { guest_off, host_off, guest_len, host_len, count, guest_stride, host_stride }", "}", "",
         "const fn e(guest_id: u32, host_id: u32, guest_size: u32, host_size: u32, seg_start: u32, seg_len: u32, fix: Fix) -> Entry {",
         "    Entry { guest_id, host_id, guest_size, host_size, seg_start, seg_len, fix }", "}", ""]
    m = []
    for h, v, (hh, gh, ctrl, cls, st, _), (tn, hsm, gsm, hm, gm, remap) in maps:
        cs, cl = add(ctrl)
        ks, kl = add(cls)
        ss, sl = add([(65, st)])
        r = ", ".join(f"({a}, {b})" for a, b in remap)
        m.append(f"    // host {h}, guest {v}\n    AbiMap {{ host_ctrl_hdr: {hh}, guest_ctrl_hdr: {gh}, ctrl_start: {cs}, ctrl_len: {cl}, "
                 f"class_start: {ks}, class_len: {kl}, static_info: {ss}, intr: IntrLayout {{ entries: {tn}, "
                 f"host_subtree: {hsm}, guest_subtree: {gsm}, host_mask: {str(hm).lower()}, guest_mask: {str(gm).lower()}, "
                 f"engine_remap: &[{r}] }} }},")
    o += ["pub(crate) static SEGS: &[Seg] = &["] + [f"    s({', '.join(map(str, x))})," for x in pool] + ["];", ""]
    o += ["pub(crate) static ENTRIES: &[Entry] = &["]
    o += [f"    e(0x{a:08x}, 0x{b:08x}, {c}, {d}, {x}, {y}, Fix::{f})," for a, b, c, d, x, y, f in entries] + ["];", ""]
    o += ["pub(crate) static MAPS: &[AbiMap] = &["] + m + ["];", ""]
    for h, name in zip(HOSTS, ("HOST_R570", "HOST_R580")):
        o.append(f"/// Guest releases on host firmware `{h}` (`0` = native ABI, else 1-based `MAPS` index).")
        o.append(f"pub(crate) static {name}: &[Release] = &[")
        for v, i in rows[h]:
            a = list(vkey(v)) + [0]
            o.append(f"    Release {{ version: ({a[0]}, {a[1]}, {a[2]}), map: {i} }},")
        o += ["];", ""]
    open(out_rs, "w", newline="\n").write("\n".join(o))

    r = ["# Guest driver ABI translation report", "",
         "Generated by `tools/abi_emit.py`; do not edit. For the newest release of each branch it lists what",
         "differs from the host firmware ABI and how it is handled.", ""]
    for h in HOSTS:
        r.append(f"## Host firmware `{h}`\n")
        last = {}
        for v, i in rows[h]:
            last[v.split(".")[0]] = (v, i)
        for v, i in last.values():
            if not i:
                r.append(f"### Guest `{v}`: native ABI, no translation\n")
                continue
            notes, cnotes, snotes = report[(h, v)]
            r.append(f"### Guest `{v}`\n")
            r.append("| Item | Difference |\n| :--- | :--- |")
            r.append(f"| `GET_GSP_STATIC_INFO` | {'; '.join(snotes) or 'none'} |")
            for kind, d in (("class", cnotes), ("", notes)):
                for gid, (n, w) in sorted(d.items()):
                    r.append(f"| `{n}` ({kind + ' ' if kind else ''}`0x{gid:08x}`) | {'; '.join(dict.fromkeys(w)) or 'offsets moved'} |")
            r.append("")
    open(out_md, "w", newline="\n", encoding="utf-8").write("\n".join(r) + "\n")
    print(f"{len(abis)} releases, {len(maps)} maps, {len(entries)} entries, {len(pool)} segments")


if __name__ == "__main__":
    main()
