#!/usr/bin/env python3
"""Extract the CPU-RM <-> GSP-RM ABI of one NVIDIA open-gpu-kernel-modules tree.

Input is a source checkout (or `git archive`) of one driver tag; output is a
JSON description of every RM control command, RM alloc class and the
`GET_GSP_STATIC_INFO` reply, with exact field offsets computed by clang.

    abi_extract.py <source-tree> <version> <out.json>

Requires the `libclang` Python package. Nothing from NVIDIA is copied into the
repository: only numeric offsets, sizes and command IDs are derived.
"""
import glob
import json
import os
import re
import sys
import tempfile

import clang.cindex as cx

INCLUDES = """
src/nvidia/kernel/inc src/nvidia/interface src/common/sdk/nvidia/inc
src/common/sdk/nvidia/inc/hw src/nvidia/arch/nvalloc/common/inc
src/nvidia/arch/nvalloc/common/inc/gsp src/nvidia/arch/nvalloc/common/inc/deprecated
src/nvidia/arch/nvalloc/unix/include src/nvidia/inc src/nvidia/inc/os
src/common/shared/inc src/common/shared/msgq/inc src/common/inc
src/common/uproc/os/libos-v2.0.0/include src/common/uproc/os/common/include
src/common/inc/swref src/common/inc/swref/published src/nvidia/generated
src/common/nvswitch/kernel/inc src/common/nvswitch/interface
src/common/nvswitch/common/inc src/common/inc/displayport
src/common/nvlink/interface src/common/nvlink/inband/interface
src/nvidia/inc/libraries src/nvidia/inc/kernel
""".split()

DEFINES = """
_LANGUAGE_C __NO_CTYPE NVRM LOCK_VAL_ENABLED=0 PORT_ATOMIC_64_BIT_SUPPORTED=1
PORT_IS_KERNEL_BUILD=1 PORT_IS_CHECKED_BUILD=0 PORT_MODULE_atomic=1
PORT_MODULE_core=1 PORT_MODULE_cpu=1 PORT_MODULE_crypto=1 PORT_MODULE_debug=1
PORT_MODULE_memory=1 PORT_MODULE_safe=1 PORT_MODULE_string=1 PORT_MODULE_sync=1
PORT_MODULE_thread=1 PORT_MODULE_util=1 PORT_MODULE_example=0 PORT_MODULE_mmio=0
PORT_MODULE_time=0 RS_STANDALONE=0 RS_STANDALONE_TEST=0 RS_COMPATABILITY_MODE=1
RS_PROVIDES_API_STATE=0 NV_CONTAINERS_NO_TEMPLATES INCLUDE_NVLINK_LIB
INCLUDE_NVSWITCH_LIB NV_PRINTF_STRINGS_ALLOWED=1 NV_ASSERT_FAILED_USES_STRINGS=1
PORT_ASSERT_FAILED_USES_STRINGS=1
""".split()

# libclang wheels ship no compiler builtin headers; these are all the tree needs.
STUBS = {
    "stddef.h": "#pragma once\ntypedef unsigned long size_t;typedef long ptrdiff_t;typedef int wchar_t;\n"
    "#define NULL ((void*)0)\n#define offsetof(t,m) __builtin_offsetof(t,m)\n",
    "stdarg.h": "#pragma once\ntypedef __builtin_va_list va_list;\n#define va_start(a,b) __builtin_va_start(a,b)\n"
    "#define va_end(a) __builtin_va_end(a)\n#define va_arg(a,b) __builtin_va_arg(a,b)\n#define va_copy(a,b) __builtin_va_copy(a,b)\n",
    "stdint.h": "#pragma once\ntypedef unsigned char uint8_t;typedef unsigned short uint16_t;typedef unsigned int uint32_t;"
    "typedef unsigned long uint64_t;typedef signed char int8_t;typedef short int16_t;typedef int int32_t;typedef long int64_t;"
    "typedef unsigned long uintptr_t;typedef long intptr_t;\n#define UINT64_MAX (~0UL)\n#define UINT32_MAX (~0U)\n",
    "stdbool.h": "#pragma once\n#define bool _Bool\n#define true 1\n#define false 0\n",
    "limits.h": "#pragma once\n#define INT_MAX 0x7fffffff\n#define UINT_MAX 0xffffffffU\n#define CHAR_BIT 8\n",
}

SCALARS = {
    cx.TypeKind.BOOL, cx.TypeKind.CHAR_U, cx.TypeKind.UCHAR, cx.TypeKind.CHAR16,
    cx.TypeKind.USHORT, cx.TypeKind.UINT, cx.TypeKind.ULONG, cx.TypeKind.ULONGLONG,
    cx.TypeKind.CHAR_S, cx.TypeKind.SCHAR, cx.TypeKind.WCHAR, cx.TypeKind.SHORT,
    cx.TypeKind.INT, cx.TypeKind.LONG, cx.TypeKind.LONGLONG,
}


class Extractor:
    def __init__(self):
        self.enums = {}

    def layout(self, ty):
        ty = ty.get_canonical()
        k = ty.kind
        if k in SCALARS:
            return {"k": "int", "s": ty.get_size()}
        if k == cx.TypeKind.POINTER:
            return {"k": "ptr", "s": ty.get_size()}
        if k == cx.TypeKind.ENUM:
            decl = ty.get_declaration()
            consts = {
                c.spelling: c.enum_value & 0xFFFFFFFF
                for c in decl.get_children()
                if c.kind == cx.CursorKind.ENUM_CONSTANT_DECL
            }
            key = decl.spelling
            if not key or "(" in key:
                return {"k": "int", "s": ty.get_size()}
            self.enums[key] = consts
            return {"k": "int", "s": ty.get_size(), "enum": key}
        if k == cx.TypeKind.CONSTANTARRAY:
            return {"k": "arr", "s": ty.get_size(), "n": ty.element_count,
                    "e": self.layout(ty.element_type)}
        if k == cx.TypeKind.INCOMPLETEARRAY:
            return {"k": "arr", "s": 0, "n": 0, "e": self.layout(ty.element_type)}
        if k == cx.TypeKind.RECORD:
            decl = ty.get_declaration()
            fields = []
            for idx, f in enumerate(ty.get_fields()):
                if f.is_bitfield():
                    return {"k": "raw", "s": ty.get_size()}
                off = f.get_field_offsetof()
                assert off >= 0 and off % 8 == 0, (ty.spelling, f.spelling, off)
                # clang spells anonymous members with their source path; use the position.
                anon = not f.spelling or "(" in f.spelling
                fields.append([f"<anon{idx}>" if anon else f.spelling, off // 8, self.layout(f.type)])
            kind = "union" if decl.kind == cx.CursorKind.UNION_DECL else "struct"
            return {"k": kind, "s": ty.get_size(), "f": fields}
        raise SystemExit(f"unhandled type {ty.spelling} {k}")


def exported_controls(root):
    """Parse `methodId` / `paramSize=sizeof(T)` from the NVOC export tables."""
    out = {}
    pat = re.compile(
        r"/\*flags=\*/\s*(0x[0-9a-fA-F]+)u?,\s*/\*accessRight=\*/\s*\S+\s*"
        r"/\*methodId=\*/\s*(0x[0-9a-fA-F]+)u?,\s*"
        r"/\*paramSize=\*/\s*(?:sizeof\((\w+)\)|(\d+)),", re.S)
    for path in glob.glob(os.path.join(root, "src/nvidia/generated/g_*_nvoc.c")):
        text = open(path, encoding="utf-8", errors="replace").read()
        for flags, mid, ty, _ in pat.findall(text):
            out[int(mid, 16)] = (ty or None, int(flags, 16))
    return out


def named_controls(root):
    """`*_CTRL_CMD_*` macros: name -> (id, params struct or None)."""
    out = {}
    pat = re.compile(
        r"^#define\s+(\w*CTRL_CMD\w*)\s+\((0x[0-9a-fA-F]+)U?\)[ \t]*"
        r"(?:/\* finn: Evaluated from \"(.*?)\" \*/)?", re.M)
    base = os.path.join(root, "src/common/sdk/nvidia/inc/ctrl")
    for path in glob.glob(base + "/**/*.h", recursive=True):
        text = open(path, encoding="utf-8", errors="replace").read()
        for name, val, expr in pat.findall(text):
            m = re.search(r"(\w+_PARAMS)_MESSAGE_ID", expr or "")
            if not expr:
                continue  # sub-field constants also use CTRL_CMD in their names
            out[name] = (int(val, 16), m.group(1) if m else None)
    return out


def alloc_classes(root):
    text = open(os.path.join(root, "src/nvidia/src/kernel/rmapi/resource_list.h"),
                encoding="utf-8", errors="replace").read()
    pat = re.compile(r"/\* External Class\s*\*/\s*(\w+),.*?/\* Alloc Param Info\s*\*/\s*"
                     r"(RS_NONE|RS_OPTIONAL|RS_REQUIRED)(?:\((\w+)\))?", re.S)
    return {c: p or None for c, _, p in pat.findall(text)}


def main():
    root, version, out = sys.argv[1:4]
    ctrls, exports, classes = named_controls(root), exported_controls(root), alloc_classes(root)
    hdrs = sorted(glob.glob(os.path.join(root, "src/common/sdk/nvidia/inc/ctrl/**/*.h"), recursive=True))
    clshdrs = sorted(glob.glob(os.path.join(root, "src/common/sdk/nvidia/inc/class/*.h")))
    lines = ['#include "nvtypes.h"', '#include "nvos.h"', '#include "gpu/gsp/gsp_static_config.h"',
             '#include "g_allclasses.h"', '#include "gpu/intr/engine_idx.h"',
             '#include "gpu/gpu_engine_type.h"']
    inc = os.path.join(root, "src/common/sdk/nvidia/inc").replace("\\", "/")
    lines += [f'#include "{h.replace(chr(92), "/")[len(inc) + 1:]}"' for h in hdrs + clshdrs]
    probes = sorted({t for _, t in ctrls.values() if t} | {t for t, _ in exports.values() if t}
                    | {t for t in classes.values() if t} | {"GspStaticConfigInfo"})
    for c in classes:
        lines.append(f"enum {{ probe_cls_{c} = (int)({c}) }};")

    with tempfile.TemporaryDirectory() as tmp:
        for n, body in STUBS.items():
            open(os.path.join(tmp, n), "w").write(body)
        args = ["-x", "c", "--target=x86_64-linux-gnu", "-ffreestanding", "-w", "-ferror-limit=0",
                "-I" + tmp, "-include", os.path.join(root, "src/common/sdk/nvidia/inc/cpuopsys.h")]
        args += ["-I" + os.path.join(root, i) for i in INCLUDES] + ["-D" + d for d in DEFINES]
        src = os.path.join(tmp, "probe.c")
        open(src, "w").write("\n".join(lines) + "\n")
        tu = cx.Index.create().parse(src, args=args,
                                     options=cx.TranslationUnit.PARSE_DETAILED_PROCESSING_RECORD)
        errs = [str(d) for d in tu.diagnostics if d.severity >= cx.Diagnostic.Error]
        types, cls_ids, macros = {}, {}, {}
        want = set(probes)
        for c in tu.cursor.get_children():
            if c.kind == cx.CursorKind.TYPEDEF_DECL and c.spelling in want:
                types[c.spelling] = c.underlying_typedef_type
            elif c.kind == cx.CursorKind.STRUCT_DECL and c.spelling in want:
                types.setdefault(c.spelling, c.type)
            elif c.kind == cx.CursorKind.ENUM_DECL:
                for e in c.get_children():
                    if e.spelling.startswith("probe_cls_"):
                        cls_ids[e.spelling[10:]] = e.enum_value & 0xFFFFFFFF
            elif c.kind == cx.CursorKind.MACRO_DEFINITION and c.spelling.startswith("MC_ENGINE_IDX_"):
                toks = [t.spelling for t in c.get_tokens()][1:]
                if len(toks) == 1 and toks[0].isdigit():
                    macros[c.spelling] = int(toks[0])
        ex = Extractor()
        structs = {n: ex.layout(t) for n, t in types.items()}
    missing = sorted(want - structs.keys())
    for e in errs[:20]:
        print("clang:", e, file=sys.stderr)
    if errs:
        raise SystemExit(f"{version}: {len(errs)} clang errors; refusing to emit offsets")
    if missing:
        print(f"{version}: {len(missing)} param types not visible: {missing[:12]}", file=sys.stderr)
    json.dump({"version": version, "ctrls": ctrls,
               "exports": {str(k): v for k, v in exports.items()},
               "classes": {c: [cls_ids[c], p] for c, p in classes.items() if c in cls_ids},
               "structs": structs, "enums": ex.enums, "mc_engine_idx": macros},
              open(out, "w"), indent=None, sort_keys=True)
    print(f"{version}: {len(ctrls)} named ctrls, {len(exports)} exported, {len(cls_ids)} classes, "
          f"{len(structs)} structs, {len(macros)} engine idx")


if __name__ == "__main__":
    main()
