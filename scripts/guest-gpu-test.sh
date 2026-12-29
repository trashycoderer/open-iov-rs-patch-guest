#!/usr/bin/env bash
# Test what the vGPU can do from inside a Linux guest, and write a report.
#
#   sudo ./guest-gpu-test.sh               # everything, takes a few minutes
#   sudo ./guest-gpu-test.sh --install     # first install the optional tools (apt)
#   sudo ./guest-gpu-test.sh --stress 10   # also run a 10 minute compute load
#
# Results are checked for correctness, not only for a clean exit. Only the NVIDIA
# driver and python3 are required; tests whose tool is missing are skipped.
set -uo pipefail

STRESS_MIN=0
INSTALL=0
while [ $# -gt 0 ]; do
	case "$1" in
	--install) INSTALL=1 ;;
	--stress)
		STRESS_MIN="${2:-}"
		[[ "$STRESS_MIN" =~ ^[0-9]+$ ]] || { echo "--stress needs a number of minutes" >&2; exit 2; }
		shift ;;
	-h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
	esac
	shift
done

if [ "$INSTALL" = 1 ]; then
	[ "$(id -u)" = 0 ] || { echo "--install needs sudo" >&2; exit 2; }
	apt-get update || echo "warning: apt update had errors, trying anyway" >&2
	apt-get install -y python3 ffmpeg vulkan-tools clinfo libegl1 libopengl0 || exit 1
fi

REPORT="$PWD/gpu-test-$(date +%Y%m%d-%H%M%S).txt"
# Small working files; left in the temporary folder, which the system cleans up.
WORK="$(mktemp -d)" || exit 1
PASS=0; FAIL=0; SKIP=0; SUMMARY=()

say() { printf '%s\n' "$*" | tee -a "$REPORT"; }
have() { command -v "$1" >/dev/null 2>&1; }
kernel_log() { dmesg 2>/dev/null || journalctl -k -b --no-pager 2>/dev/null; }
gpu_errors() { kernel_log | grep -E 'NVRM: .*(Xid|[Ee]rror|[Ff]ail)|blocked for more than|unexpected WPR2'; }

result() { # status, name, detail
	local mark
	case "$1" in
	PASS) PASS=$((PASS + 1)); mark="[ ok ]" ;;
	FAIL) FAIL=$((FAIL + 1)); mark="[FAIL]" ;;
	*) SKIP=$((SKIP + 1)); mark="[skip]" ;;
	esac
	SUMMARY+=("$mark $2${3:+ - $3}")
	say "$mark $2${3:+ - $3}"
}

finish() {
	local line
	say ""
	say "===== Kernel messages about the GPU during the test ====="
	gpu_errors > "$WORK/err.after" || true
	if [ "$(wc -l < "$WORK/err.after")" -gt "$ERR_BEFORE" ]; then
		tail -n "+$((ERR_BEFORE + 1))" "$WORK/err.after" | head -40 | tee -a "$REPORT"
	else
		say "none"
	fi
	say ""
	say "===== Summary ====="
	for line in "${SUMMARY[@]}"; do say "$line"; done
	say ""
	say "$PASS passed, $FAIL failed, $SKIP skipped"
	say "Report: $REPORT"
	[ "$FAIL" = 0 ] && exit 0
	exit 1
}

# Live processes of a test's process group.
group_pids() { ps -eo pgid=,pid=,stat= | awk -v g="$1" '$1 == g && $3 !~ /^Z/ { print $2 }'; }

# run_test <name> <timeout seconds> <command...>
# Exit status 77 means "not available here". A process that survives SIGKILL is stuck
# in the driver, and every later test would hang on the same lock, so stop there.
run_test() {
	local name="$1" limit="$2" out="$WORK/out" pid p t rc waited=0 detail
	shift 2
	{ echo; echo "----- $name"; } >> "$REPORT"
	[ -t 1 ] && printf '       %s ...\r' "$name"
	setsid "$@" > "$out" 2>&1 < /dev/null &
	pid=$!
	while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt $((limit * 5)) ]; do
		sleep 0.2
		waited=$((waited + 1))
	done
	if kill -0 "$pid" 2>/dev/null; then
		echo "timeout after ${limit}s; processes:" >> "$REPORT"
		for p in $(group_pids "$pid"); do
			{ tr '\0' ' ' < "/proc/$p/cmdline"; echo
			  grep -E '^(Name|State)' "/proc/$p/status"
			  cat "/proc/$p/stack"
			  echo "threads:"
			  for t in "/proc/$p/task"/*; do echo "  $(cat "$t/comm") $(cat "$t/wchan")"; done
			  echo "open files:"
			  find "/proc/$p/fd" -type l -printf '  %f -> %l\n'
			  for t in $(find "/proc/$p/fd" -lname 'socket:*' -printf '%l\n' | tr -dc '0-9\n'); do
				awk -v i="$t" '$7 == i { print "  unix socket", i, $8 }' /proc/net/unix
			  done; } >> "$REPORT" 2>/dev/null
		done
		kill -KILL -- "-$pid" 2>/dev/null
		sleep 5
		cat "$out" >> "$REPORT"
		if [ -n "$(group_pids "$pid")" ]; then
			result FAIL "$name" "HUNG in the driver, remaining tests not run"
			say ""
			say "The guest needs a forced restart. Save the host log first, on the host:"
			say "  journalctl -k -b | grep vgpu_rs > host.txt"
			finish
		fi
		wait "$pid" 2>/dev/null
		result FAIL "$name" "timed out after ${limit}s"
		return 1
	fi
	wait "$pid"
	rc=$?
	cat "$out" >> "$REPORT"
	detail="$(grep '^RESULT: ' "$out" | tail -1 | cut -c9-)"
	case "$rc" in
	0) result PASS "$name" "$detail" ;;
	77) result SKIP "$name" "$detail" ;;
	*) result FAIL "$name" "${detail:-$(grep -v '^[[:space:]]*$' "$out" | tail -1 | cut -c1-160)}" ;;
	esac
	[ "$rc" = 0 ]
}

# ---------------------------------------------------------------------------
cat > "$WORK/cuda.py" <<'EOF_PY'
"""CUDA tests through the driver library alone (no toolkit, no numpy)."""
import ctypes as C, os, sys, time
from array import array

MIB = 1 << 20
PTX = b"""
.version 6.0
.target sm_50
.address_size 64
.visible .entry lcg(.param .u64 p, .param .u32 n, .param .u32 iters) {
  .reg .pred %q<3>; .reg .u32 %r<10>; .reg .u64 %d<4>;
  ld.param.u64 %d1, [p]; ld.param.u32 %r1, [n]; ld.param.u32 %r2, [iters];
  mov.u32 %r3, %ctaid.x; mov.u32 %r4, %ntid.x; mov.u32 %r5, %tid.x;
  mad.lo.u32 %r6, %r3, %r4, %r5;
  setp.ge.u32 %q1, %r6, %r1;
  @%q1 bra done;
  mul.wide.u32 %d2, %r6, 4; add.u64 %d3, %d1, %d2;
  ld.global.u32 %r7, [%d3];
  mov.u32 %r8, 0;
loop:
  mad.lo.u32 %r7, %r7, 1664525, 1013904223;
  add.u32 %r8, %r8, 1;
  setp.lt.u32 %q2, %r8, %r2;
  @%q2 bra loop;
  st.global.u32 [%d3], %r7;
done:
  ret;
}
.visible .entry fp(.param .u64 pf, .param .u64 pd, .param .u32 n) {
  .reg .pred %q<2>; .reg .u32 %r<7>; .reg .u64 %d<7>; .reg .f32 %f<3>; .reg .f64 %g<3>;
  ld.param.u64 %d1, [pf]; ld.param.u64 %d2, [pd]; ld.param.u32 %r1, [n];
  mov.u32 %r3, %ctaid.x; mov.u32 %r4, %ntid.x; mov.u32 %r5, %tid.x;
  mad.lo.u32 %r6, %r3, %r4, %r5;
  setp.ge.u32 %q1, %r6, %r1;
  @%q1 bra done;
  mul.wide.u32 %d3, %r6, 4; add.u64 %d4, %d1, %d3;
  mul.wide.u32 %d5, %r6, 8; add.u64 %d6, %d2, %d5;
  cvt.rn.f32.u32 %f1, %r6;
  fma.rn.f32 %f2, %f1, 0f40000000, 0f3F800000;
  st.global.f32 [%d4], %f2;
  cvt.rn.f64.u32 %g1, %r6;
  fma.rn.f64 %g2, %g1, 0d4008000000000000, 0d3FE0000000000000;
  st.global.f64 [%d6], %g2;
done:
  ret;
}
"""

u32, u64, vp, size_t = C.c_uint, C.c_ulonglong, C.c_void_p, C.c_size_t


def load():
    for name in ("libcuda.so.1", "nvcuda.dll"):
        try:
            return C.CDLL(name)
        except OSError:
            pass
    print("RESULT: libcuda.so.1 is not installed")
    sys.exit(77)


cu = load()


def bad(msg):
    print("RESULT: " + msg)
    sys.exit(1)


def call(name, *args):
    rc = getattr(cu, name)(*args)
    if rc:
        s = C.c_char_p()
        cu.cuGetErrorName(rc, C.byref(s))
        bad("%s failed: %s" % (name, (s.value or b"?").decode()))


def setup():
    call("cuInit", 0)
    dev, ctx = C.c_int(), vp()
    call("cuDeviceGet", C.byref(dev), 0)
    call("cuCtxCreate_v2", C.byref(ctx), 0, dev)
    return dev, ctx


def alloc(n):
    p = u64()
    call("cuMemAlloc_v2", C.byref(p), size_t(n))
    return p


def free_mem():
    f, t = size_t(), size_t()
    call("cuMemGetInfo_v2", C.byref(f), C.byref(t))
    return f.value, t.value


def module():
    mod = vp()
    call("cuModuleLoadData", C.byref(mod), C.c_char_p(PTX))
    fns = []
    for name in (b"lcg", b"fp"):
        fn = vp()
        call("cuModuleGetFunction", C.byref(fn), mod, name)
        fns.append(fn)
    return fns


def launch(fn, n, *args, stream=None):
    ptrs = (vp * len(args))(*[C.cast(C.pointer(a), vp) for a in args])
    call("cuLaunchKernel", fn, (n + 255) // 256, 1, 1, 256, 1, 1, 0, stream, ptrs, None)


def lcg_expected(n, iters):
    a, c = 1, 0
    for _ in range(iters):
        a, c = a * 1664525 % 2**32, (c * 1664525 + 1013904223) % 2**32
    return array("I", [(a * i + c) & 0xFFFFFFFF for i in range(n)]).tobytes()


def counting(n):
    return array("I", range(n)).tobytes()


def write(p, data):
    call("cuMemcpyHtoD_v2", p, C.c_char_p(data), size_t(len(data)))


def read(p, n):
    buf = C.create_string_buffer(n)
    call("cuMemcpyDtoH_v2", buf, p, size_t(n))
    return buf.raw


def t_info():
    dev, _ = setup()
    name, ver, maj, mnr = C.create_string_buffer(128), C.c_int(), C.c_int(), C.c_int()
    call("cuDeviceGetName", name, 128, dev)
    call("cuDriverGetVersion", C.byref(ver))
    call("cuDeviceGetAttribute", C.byref(maj), 75, dev)
    call("cuDeviceGetAttribute", C.byref(mnr), 76, dev)
    f, t = free_mem()
    print("RESULT: %s, CUDA %d.%d, sm_%d%d, %d of %d MiB free" % (
        name.value.decode(), ver.value // 1000, ver.value % 1000 // 10,
        maj.value, mnr.value, f // MIB, t // MIB))


def t_copy():
    setup()
    n = 64 * MIB
    data = os.urandom(MIB) * 64
    a, b = alloc(n), alloc(n)
    pin = vp()
    call("cuMemAllocHost_v2", C.byref(pin), size_t(n))
    C.memmove(pin, data, n)
    speed = []
    for fn, args in (("cuMemcpyHtoD_v2", (a, pin)), ("cuMemcpyDtoD_v2", (b, a)),
                     ("cuMemcpyDtoH_v2", (pin, b))):
        call("cuCtxSynchronize")
        if fn == "cuMemcpyDtoH_v2":
            C.memset(pin, 0, n)
        t0 = time.perf_counter()
        for _ in range(8):
            call(fn, *args, size_t(n))
        call("cuCtxSynchronize")
        speed.append(8 * n / (time.perf_counter() - t0) / 1e9)
    if C.string_at(pin, n) != data:
        bad("pinned copy came back different")
    call("cuMemsetD8_v2", b, 0, size_t(n))
    write(b, data)
    if read(b, n) != data:
        bad("pageable copy came back different")
    print("RESULT: data intact; to GPU %.1f, on GPU %.1f, from GPU %.1f GB/s" % tuple(speed))


def t_kernel():
    setup()
    lcg, fp = module()
    n, iters = 1 << 20, 1000
    p = alloc(4 * n)
    write(p, counting(n))
    launch(lcg, n, p, u32(n), u32(iters))
    call("cuCtxSynchronize")
    if read(p, 4 * n) != lcg_expected(n, iters):
        bad("integer results are wrong")
    pf, pd = alloc(4 * n), alloc(8 * n)
    launch(fp, n, pf, pd, u32(n))
    call("cuCtxSynchronize")
    if read(pf, 4 * n) != array("f", [2.0 * i + 1 for i in range(n)]).tobytes():
        bad("32-bit float results are wrong")
    if read(pd, 8 * n) != array("d", [3.0 * i + 0.5 for i in range(n)]).tobytes():
        bad("64-bit float results are wrong")
    print("RESULT: integer, float and double results are correct")


def t_vram():
    setup()
    f, total = free_mem()
    size = 32 * MIB
    count = int(f * 0.85) // size
    if count < 1:
        print("RESULT: under 38 MiB of video memory is free")
        sys.exit(77)
    blocks = [alloc(size) for _ in range(count)]

    def word(i, inv):
        return ((i * 2654435761 + 0x1234567) & 0xFFFFFFFF) ^ (0xFFFFFFFF if inv else 0)

    for inv in (False, True):
        for i, p in enumerate(blocks):
            call("cuMemsetD32_v2", p, u32(word(i, inv)), size_t(size // 4))
        for i, p in enumerate(blocks):
            if read(p, size) != word(i, inv).to_bytes(4, "little") * (size // 4):
                bad("block %d of %d holds wrong data" % (i, count))
    print("RESULT: wrote and verified %d of %d MiB twice" % (count * 32, total // MIB))


def t_streams():
    setup()
    lcg, _ = module()
    n, iters = 1 << 18, 500
    init, want, jobs = counting(n), lcg_expected(n, iters), []
    for _ in range(8):
        st, p = vp(), alloc(4 * n)
        call("cuStreamCreate", C.byref(st), 0)
        write(p, init)
        jobs.append((st, p))
    for st, p in jobs:
        launch(lcg, n, p, u32(n), u32(iters), stream=st)
    for i, (st, p) in enumerate(jobs):
        call("cuStreamSynchronize", st)
        if read(p, 4 * n) != want:
            bad("queue %d returned wrong results" % i)
    print("RESULT: 8 queues at once, all correct")


def t_managed():
    # The GPU faults on first touch and nvidia-uvm must handle it.
    setup()
    lcg, _ = module()
    n, iters, p = 1 << 20, 100, u64()
    call("cuMemAllocManaged", C.byref(p), size_t(4 * n), 1)
    data, want = counting(n), lcg_expected(n, iters)
    for _ in range(3):
        C.memmove(p.value, data, 4 * n)
        launch(lcg, n, p, u32(n), u32(iters))
        if cu.cuCtxSynchronize() == 700:
            bad("GPU page faults do not reach this guest (known limit of the vGPU host)")
        call("cuCtxSynchronize")
        if C.string_at(p.value, 4 * n) != want:
            bad("shared memory holds wrong results")
    print("RESULT: CPU and GPU share memory correctly")


def t_load():
    seconds = float(sys.argv[2])
    setup()
    lcg, _ = module()
    n, iters = 1 << 20, 100000
    init, want = counting(n), lcg_expected(n, iters)
    p, rounds = alloc(4 * n), 0
    end = time.time() + seconds
    while time.time() < end:
        write(p, init)
        launch(lcg, n, p, u32(n), u32(iters))
        call("cuCtxSynchronize")
        if read(p, 4 * n) != want:
            bad("wrong result in round %d" % rounds)
        rounds += 1
    print("RESULT: %d rounds in %d s, all correct" % (rounds, seconds))


globals()["t_" + sys.argv[1]]()
EOF_PY

# ---------------------------------------------------------------------------
cat > "$WORK/gl.py" <<'EOF_PY'
"""Render off-screen with OpenGL through EGL and check the pixels."""
import ctypes as C, sys

try:
    egl, gl = C.CDLL("libEGL.so.1"), C.CDLL("libOpenGL.so.0")
except OSError as e:
    print("RESULT: missing library: %s" % e)
    sys.exit(77)
vp, f = C.c_void_p, C.c_float
egl.eglGetProcAddress.restype = vp
egl.eglCreatePbufferSurface.restype = egl.eglCreateContext.restype = vp
gl.glGetString.restype = C.c_char_p


def proc(name, res, *args):
    p = egl.eglGetProcAddress(name)
    if not p:
        print("RESULT: %s is not available" % name.decode())
        sys.exit(1)
    return C.CFUNCTYPE(res, *args)(p)


query = proc(b"eglQueryDevicesEXT", C.c_uint, C.c_int, C.POINTER(vp), C.POINTER(C.c_int))
display = proc(b"eglGetPlatformDisplayEXT", vp, C.c_uint, vp, vp)
devs, cnt = (vp * 16)(), C.c_int()
query(16, devs, C.byref(cnt))
seen = []
for i in range(cnt.value):
    d = vp(display(0x313F, devs[i], None))
    if not d.value or not egl.eglInitialize(d, None, None):
        continue
    cfg, num = vp(), C.c_int()
    # pbuffer surface, desktop OpenGL, 8 bits per channel
    attrs = (C.c_int * 13)(0x3033, 1, 0x3040, 8, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3038)
    egl.eglBindAPI(0x30A2)
    if not egl.eglChooseConfig(d, attrs, C.byref(cfg), 1, C.byref(num)) or not num.value:
        continue
    s = vp(egl.eglCreatePbufferSurface(d, cfg, (C.c_int * 5)(0x3057, 256, 0x3056, 256, 0x3038)))
    c = vp(egl.eglCreateContext(d, cfg, None, None))
    if not c.value or not egl.eglMakeCurrent(d, s, s, c):
        continue
    vendor = (gl.glGetString(0x1F00) or b"?").decode()
    seen.append(vendor)
    if "NVIDIA" not in vendor:
        continue
    gl.glViewport(0, 0, 256, 256)
    gl.glClearColor(f(0), f(0), f(1), f(1))
    gl.glClear(0x4000)
    gl.glColor3f(f(1), f(0), f(0))
    gl.glBegin(7)
    for x, y in ((-1, -1), (0, -1), (0, 1), (-1, 1)):
        gl.glVertex2f(f(x), f(y))
    gl.glEnd()
    px = (C.c_ubyte * (256 * 256 * 4))()
    gl.glReadPixels(0, 0, 256, 256, 0x1908, 0x1401, px)
    err = gl.glGetError()
    row = bytes([255, 0, 0, 255]) * 128 + bytes([0, 0, 255, 255]) * 128
    if err or bytes(px) != row * 256:
        print("RESULT: rendered image is wrong (GL error 0x%x)" % err)
        sys.exit(1)
    print("RESULT: image correct, OpenGL %s" % gl.glGetString(0x1F02).decode())
    sys.exit(0)
print("RESULT: no NVIDIA OpenGL device found (saw: %s)" % (", ".join(seen) or "none"))
sys.exit(1)
EOF_PY

# ---------------------------------------------------------------------------
t_smi() {
	nvidia-smi || return 1
	echo "RESULT: $(nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader | head -1)"
}
t_sensors() {
	local q temp power note=""
	q="$(nvidia-smi --query-gpu=temperature.gpu,power.draw,power.limit,clocks.gr,clocks.mem,utilization.gpu,pstate --format=csv,noheader | head -1)" || return 1
	[[ "$q" =~ N/A|"Not Supported"|ERR|Unknown ]] && note=" (some are not available)"
	echo "RESULT: $q$note"
	temp="$(cut -d, -f1 <<< "$q")"
	power="$(cut -d, -f2 <<< "$q")"
	[[ "$temp" =~ ^[0-9]+$ && "$power" =~ [0-9] ]]
}
t_reopen() { # Each start and exit sets up and tears down the driver's copy channels.
	local i
	for i in $(seq 1 15); do
		python3 "$WORK/cuda.py" info > "$WORK/reopen" 2>&1 ||
			{ cat "$WORK/reopen"; echo "RESULT: start $i of 15 failed"; return 1; }
		nvidia-smi > /dev/null || { echo "RESULT: nvidia-smi failed after start $i"; return 1; }
	done
	echo "RESULT: 15 starts and exits"
}
t_parallel() {
	local pids=() p failed=0 i
	for i in 1 2 3; do
		python3 "$WORK/cuda.py" kernel > "$WORK/par$i" 2>&1 &
		pids+=($!)
	done
	for p in "${pids[@]}"; do wait "$p" || failed=$((failed + 1)); done
	cat "$WORK"/par[123]
	if [ "$failed" = 0 ]; then echo "RESULT: 3 programs at once, all correct"; return 0; fi
	echo "RESULT: $failed of 3 programs failed"
	return 1
}
t_load() { # seconds
	local pid
	python3 "$WORK/cuda.py" load "$1" &
	pid=$!
	sleep $(($1 / 2 + 1))
	echo "under load: $(nvidia-smi --query-gpu=temperature.gpu,power.draw,clocks.gr,utilization.gpu --format=csv,noheader | head -1)"
	wait "$pid"
}
t_opencl() {
	have clinfo || { echo "RESULT: clinfo is not installed"; return 77; }
	clinfo -l
	clinfo -l | grep NVIDIA > /dev/null || { echo "RESULT: no NVIDIA OpenCL platform"; return 1; }
	echo "RESULT: device is listed (no program was run)"
}
t_vulkan_info() { # headless|desktop
	have vulkaninfo || { echo "RESULT: vulkan-tools is not installed"; return 77; }
	local rt="not listed" icd
	if [ "$1" = headless ]; then # only NVIDIA's driver, no window system
		unset DISPLAY WAYLAND_DISPLAY
		icd="$(find /usr/share/vulkan/icd.d /etc/vulkan/icd.d -name 'nvidia_icd*.json' 2>/dev/null | head -1)"
		[ -n "$icd" ] && export VK_ICD_FILENAMES="$icd" VK_DRIVER_FILES="$icd"
	elif [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
		echo "RESULT: no desktop session here"; return 77
	fi
	echo "DISPLAY=${DISPLAY:-} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-} driver=${VK_DRIVER_FILES:-all}"
	vulkaninfo --summary 2>&1 | tee "$WORK/vk"
	grep "deviceName.*NVIDIA" "$WORK/vk" > /dev/null || { echo "RESULT: no NVIDIA Vulkan device"; return 1; }
	vulkaninfo 2>/dev/null | grep VK_KHR_ray_tracing_pipeline > /dev/null && rt="listed"
	echo "RESULT: device found, ray tracing $rt"
}
ff() { ffmpeg -hide_banner -loglevel error -nostdin -y "$@"; }
# grep without -q: with pipefail, an early exit would make ffmpeg look failed.
ff_has() { ffmpeg -hide_banner "-$1" 2>/dev/null | grep " $2 " > /dev/null; }
SRC=(-f lavfi -i "testsrc2=size=1280x720:rate=30:duration=4")
t_vulkan_run() {
	have ffmpeg || { echo "RESULT: ffmpeg is not installed"; return 77; }
	ff_has filters hflip_vulkan || { echo "RESULT: this ffmpeg has no Vulkan filters"; return 77; }
	local gpu cpu shifted
	# ffmpeg's hflip_vulkan is one pixel off on every GPU, so accept that result too.
	gpu="$(ff -init_hw_device vulkan=vk:NVIDIA -filter_hw_device vk "${SRC[@]}" \
		-vf "format=gray,hwupload,hflip_vulkan,hwdownload,format=gray,crop=1278:720:2:0" -f md5 -)" || return 1
	shifted="$(ff "${SRC[@]}" -vf "format=gray,hflip,crop=1278:720:1:0" -f md5 -)" || return 1
	cpu="$(ff "${SRC[@]}" -vf "format=gray,hflip,crop=1278:720:2:0" -f md5 -)" || return 1
	echo "gpu $gpu cpu $cpu cpu, one pixel off $shifted"
	[ "$gpu" = "$cpu" ] || [ "$gpu" = "$shifted" ] || { echo "RESULT: flipped video differs from the CPU's"; return 1; }
	echo "RESULT: 120 frames processed, same picture as the CPU"
}
t_encode() { # codec
	have ffmpeg || { echo "RESULT: ffmpeg is not installed"; return 77; }
	ff_has encoders "$1_nvenc" || { echo "RESULT: this ffmpeg has no $1_nvenc"; return 77; }
	if ! ff "${SRC[@]}" -pix_fmt yuv420p -c:v "$1_nvenc" -b:v 8M "$WORK/$1.part.mkv" 2> "$WORK/enc.log"; then
		cat "$WORK/enc.log"
		if [ "$1" = av1 ] && grep -iE "not supported|unsupported|No capable" "$WORK/enc.log" > /dev/null; then
			echo "RESULT: this GPU has no AV1 encoder (needs RTX 40 or newer)"
			return 77
		fi
		return 1
	fi
	local psnr # frames are paired by number: mkv rounds their times
	psnr="$(ffmpeg -hide_banner -nostdin -i "$WORK/$1.part.mkv" "${SRC[@]}" \
		-lavfi "[0:v]settb=1/30,setpts=N,format=yuv420p[a];[1:v]settb=1/30,setpts=N,format=yuv420p[b];[a][b]psnr" -f null - 2>&1 |
		sed -nE 's/.*average:([0-9]+|inf).*/\1/p' | tail -1)"
	[ -n "$psnr" ] || { echo "RESULT: encoded file cannot be read back"; return 1; }
	[ "$psnr" = inf ] || [ "$psnr" -ge 25 ] || { echo "RESULT: picture is damaged (PSNR $psnr dB)"; return 1; }
	mv "$WORK/$1.part.mkv" "$WORK/$1.mkv"
	echo "RESULT: 120 frames, picture matches (PSNR $psnr dB)"
}
t_decode() { # codec
	have ffmpeg || { echo "RESULT: ffmpeg is not installed"; return 77; }
	ff_has decoders "$1_cuvid" || { echo "RESULT: this ffmpeg has no $1_cuvid"; return 77; }
	local gpu cpu file="$WORK/$1.mkv"
	if [ ! -s "$file" ]; then # no hardware encoder: let the CPU make the test video
		file="$WORK/$1.cpu.mkv"
		case "$1" in
		h264) ff "${SRC[@]}" -pix_fmt yuv420p -c:v libx264 -preset ultrafast "$file" ;;
		hevc) ff "${SRC[@]}" -pix_fmt yuv420p -c:v libx265 -preset ultrafast -x265-params log-level=none "$file" ;;
		av1) ff "${SRC[@]}" -pix_fmt yuv420p -c:v libsvtav1 -preset 12 "$file" 2>/dev/null ;;
		esac || { echo "RESULT: could not make a $1 test video"; return 77; }
	fi
	gpu="$(ff -c:v "$1_cuvid" -i "$file" -pix_fmt yuv420p -f md5 -)" || return 1
	cpu="$(ff -i "$file" -pix_fmt yuv420p -f md5 -)" || return 1
	echo "gpu $gpu cpu $cpu"
	[ "$gpu" = "$cpu" ] || { echo "RESULT: decoded video differs from the CPU's"; return 1; }
	echo "RESULT: every frame identical to the CPU decoder"
}
# Tests run in their own process group, so a stuck one can be killed as a whole.
export WORK
export -f have ff ff_has t_smi t_sensors t_reopen t_parallel t_load t_opencl \
	t_vulkan_info t_vulkan_run t_encode t_decode
fn() { # name, timeout, function, args...
	local n="$1" t="$2"
	shift 2
	run_test "$n" "$t" bash -c "set -o pipefail; $(declare -p SRC); \"\$@\"" _ "$@"
}

# ---------------------------------------------------------------------------
have nvidia-smi || { echo "nvidia-smi not found: install the NVIDIA driver in this guest first" >&2; exit 1; }
have python3 || { echo "python3 not found: apt install python3" >&2; exit 1; }
gpu_errors > "$WORK/err.before" || true
ERR_BEFORE="$(wc -l < "$WORK/err.before")"
say "GPU capability test, $(date '+%Y-%m-%d %H:%M'), kernel $(uname -r)"
[ "$(id -u)" = 0 ] || say "note: without sudo, kernel messages may be missing from the report"
[ -e /proc/driver/nvidia/version ] && head -1 /proc/driver/nvidia/version >> "$REPORT"
if pgrep -x ollama > /dev/null 2>&1; then
	say "note: Ollama is running and may hold video memory (systemctl stop ollama)"
fi
say ""

fn "nvidia-smi" 60 t_smi || finish
fn "Sensors" 60 t_sensors
CUDA=1
run_test "CUDA: start" 90 python3 "$WORK/cuda.py" info || CUDA=0
if [ "$CUDA" = 1 ]; then
	run_test "CUDA: calculations" 120 python3 "$WORK/cuda.py" kernel
	run_test "CUDA: memory copies" 120 python3 "$WORK/cuda.py" copy
	run_test "CUDA: video memory check" 300 python3 "$WORK/cuda.py" vram
	run_test "CUDA: parallel queues" 120 python3 "$WORK/cuda.py" streams
	fn "CUDA: several programs" 180 t_parallel
	fn "CUDA: 20 second load" 120 t_load 20
fi
fn "OpenCL" 60 t_opencl
run_test "OpenGL: render" 60 python3 "$WORK/gl.py"
fn "Vulkan: device" 60 t_vulkan_info headless
fn "Vulkan: from the desktop" 60 t_vulkan_info desktop
fn "Vulkan: video filter" 120 t_vulkan_run
for c in h264 hevc av1; do
	fn "Video encode: $c" 120 t_encode "$c"
	fn "Video decode: $c" 120 t_decode "$c"
done
[ "$CUDA" = 1 ] && fn "Repeated start and exit" 300 t_reopen
# Prefetching shared memory is not tested: on hosts that refuse nvidia-uvm's physical
# copies it stops CUDA in the guest until a reboot.
[ "$CUDA" = 1 ] && run_test "CUDA: shared memory" 120 python3 "$WORK/cuda.py" managed
if [ "$STRESS_MIN" -gt 0 ] && [ "$CUDA" = 1 ]; then
	fn "CUDA: $STRESS_MIN minute load" $((STRESS_MIN * 60 + 120)) t_load $((STRESS_MIN * 60))
fi
finish
