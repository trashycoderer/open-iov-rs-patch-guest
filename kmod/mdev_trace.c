// SPDX-License-Identifier: MIT
/*
 * mdev_trace.c - Guest register recorder and driver-progress log lines.
 *
 * Always on: one line when a guest first reads or writes the GPU after a reset, and
 * totals at close, so the host log shows whether a guest driver ever started.
 *
 * trace_guest=1: records config writes and BAR0 accesses in a ring that is read from
 * /sys/kernel/debug/vgpu_rs/guest_trace. Writing anything to that file clears it.
 */

#include <linux/debugfs.h>
#include <linux/seq_file.h>
#include <linux/vmalloc.h>

#include "vgpu_rs_mdev_internal.h"

#define VGPU_TRACE_ENTRIES 32768u /* power of two */
#define VGPU_TRACE_MERGE 4u

struct vgpu_trace_ent {
	u64 first_ns;
	u64 last_ns;
	u32 off;
	u32 val;
	u32 count;
	u16 vm_id;
	u8 op;
	u8 len;
};

static bool vgpu_trace_guest;
module_param_named(trace_guest, vgpu_trace_guest, bool, 0644);
MODULE_PARM_DESC(trace_guest, "Record guest config writes and BAR0 accesses in debugfs vgpu_rs/guest_trace (default 0)");

static struct vgpu_trace_ent *trace_ring;
static u64 trace_head; /* entries ever recorded; protected by trace_lock */
static DEFINE_SPINLOCK(trace_lock);
static struct dentry *trace_dir;

/* Bulk windows are merged into one entry per run and their data is not recorded. */
static u32 trace_bulk_base(u8 op, u32 off)
{
	if (op == VGPU_TRACE_CFG_WRITE)
		return 0;
	if (off >= VGPU_MDEV_PROM_OFF && off < VGPU_MDEV_PROM_OFF + VGPU_MDEV_PROM_SIZE)
		return VGPU_MDEV_PROM_OFF;
	if (off >= VGPU_MDEV_PRAMIN_OFF && off < VGPU_MDEV_PRAMIN_OFF + VGPU_MDEV_PRAMIN_SIZE)
		return VGPU_MDEV_PRAMIN_OFF;
	return 0;
}

void mdev_trace_access(struct vgpu_rs_mdev *m, u8 op, u32 off, const void *data, size_t len)
{
	struct vgpu_trace_ent *e;
	unsigned long flags;
	u32 val = 0, bulk, i;
	u64 now;

	if (!READ_ONCE(vgpu_trace_guest) || !trace_ring)
		return;
	/* The free-running timer changes on every read and would fill the ring. */
	if (op == VGPU_TRACE_READ &&
	    (off == 0x00009400u || off == 0x00009410u || off == 0x00bb0080u || off == 0x00bb0084u))
		return;

	bulk = trace_bulk_base(op, off);
	if (bulk)
		off = bulk;
	else if (data)
		memcpy(&val, data, min_t(size_t, len, sizeof(val)));
	now = ktime_get_boottime_ns();

	spin_lock_irqsave(&trace_lock, flags);
	/* Merge polling loops, including ones that alternate between a few registers. */
	for (i = 1; i <= VGPU_TRACE_MERGE && i <= trace_head; i++) {
		e = &trace_ring[(trace_head - i) & (VGPU_TRACE_ENTRIES - 1u)];
		if (e->vm_id == (u16)m->vm_id && e->op == op && e->off == off &&
		    e->val == val && e->len == (u8)len) {
			if (e->count != U32_MAX)
				e->count++;
			e->last_ns = now;
			goto out;
		}
	}
	e = &trace_ring[trace_head & (VGPU_TRACE_ENTRIES - 1u)];
	e->first_ns = now;
	e->last_ns = now;
	e->off = off;
	e->val = val;
	e->count = 1;
	e->vm_id = (u16)m->vm_id;
	e->op = op;
	e->len = (u8)len;
	trace_head++;
out:
	spin_unlock_irqrestore(&trace_lock, flags);
}

void mdev_trace_bar0(struct vgpu_rs_mdev *m, bool write, u32 off, const void *data, size_t len)
{
	u32 val = 0;

	atomic64_inc(write ? &m->trace_bar0_writes : &m->trace_bar0_reads);
	memcpy(&val, data, min_t(size_t, len, sizeof(val)));
	if (!test_bit(write ? VGPU_SEEN_WRITE : VGPU_SEEN_READ, &m->trace_seen) &&
	    !test_and_set_bit(write ? VGPU_SEEN_WRITE : VGPU_SEEN_READ, &m->trace_seen))
		pr_info("vgpu_rs[vm%u]: guest driver progress: first register %s off=0x%08x val=0x%08x\n",
			m->vm_id, write ? "write" : "read", off, val);
	/* Drivers that use GSP firmware leave these fuses to GSP-RM. */
	if (!write && off == 0x00820434u && !mdev_is_v3(m) &&
	    !test_and_set_bit(VGPU_SEEN_NON_GSP, &m->trace_seen))
		pr_warn("vgpu_rs[vm%u]: guest driver progress: the driver appears to be starting without GSP firmware, which vGPU cannot support. On Windows set EnableGpuFirmware=1, see docs/WINDOWS_GUEST_BRINGUP.md\n",
			m->vm_id);
	mdev_trace_access(m, write ? VGPU_TRACE_WRITE : VGPU_TRACE_READ, off, data, len);
}

void mdev_trace_open(struct vgpu_rs_mdev *m)
{
	atomic64_set(&m->trace_bar0_reads, 0);
	atomic64_set(&m->trace_bar0_writes, 0);
	WRITE_ONCE(m->trace_seen, 0);
}

void mdev_trace_reset(struct vgpu_rs_mdev *m)
{
	/* A VM reboot starts the driver again, so report its first accesses again. */
	WRITE_ONCE(m->trace_seen, 0);
	pr_info_ratelimited("vgpu_rs[vm%u]: guest driver progress: virtual GPU reset (VM start or reboot)\n",
			    m->vm_id);
	mdev_trace_access(m, VGPU_TRACE_RESET, 0, NULL, 0);
}

void mdev_trace_close(struct vgpu_rs_mdev *m)
{
	pr_info("vgpu_rs[vm%u]: guest driver progress: closing after %lld register reads, %lld writes\n",
		m->vm_id, atomic64_read(&m->trace_bar0_reads),
		atomic64_read(&m->trace_bar0_writes));
}

static u64 trace_oldest(u64 head)
{
	return head > VGPU_TRACE_ENTRIES ? head - VGPU_TRACE_ENTRIES : 0;
}

/* *pos is the absolute entry number + 1; 0 is the header line. */
static void *trace_seq_at(loff_t *pos)
{
	unsigned long flags;
	u64 head;

	if (*pos == 0)
		return SEQ_START_TOKEN;
	spin_lock_irqsave(&trace_lock, flags);
	head = trace_head;
	spin_unlock_irqrestore(&trace_lock, flags);
	if ((u64)*pos <= trace_oldest(head))
		*pos = (loff_t)(trace_oldest(head) + 1ULL);
	return (u64)*pos <= head ? pos : NULL;
}

static void *trace_seq_start(struct seq_file *s, loff_t *pos)
{
	return trace_seq_at(pos);
}

static void *trace_seq_next(struct seq_file *s, void *v, loff_t *pos)
{
	(*pos)++;
	return trace_seq_at(pos);
}

static void trace_seq_stop(struct seq_file *s, void *v)
{
}

static int trace_seq_show(struct seq_file *s, void *v)
{
	struct vgpu_trace_ent e;
	unsigned long flags;
	u64 head, idx;

	spin_lock_irqsave(&trace_lock, flags);
	head = trace_head;
	idx = v == SEQ_START_TOKEN ? 0 : (u64)*(loff_t *)v - 1ULL;
	e = trace_ring[idx & (VGPU_TRACE_ENTRIES - 1u)];
	spin_unlock_irqrestore(&trace_lock, flags);

	if (v == SEQ_START_TOKEN) {
		seq_printf(s, "# recording=%d entries=%llu lost=%llu\n# seconds-since-boot vm op offset value size xcount until (op: R read, W write, X blocked read, C config write, Z reset)\n",
			   READ_ONCE(vgpu_trace_guest) ? 1 : 0, head, trace_oldest(head));
		return 0;
	}
	if (idx >= head || idx < trace_oldest(head))
		return 0;
	seq_printf(s, "%llu.%06llu vm%u %c 0x%06x 0x%08x %u",
		   div_u64(e.first_ns, NSEC_PER_SEC),
		   div_u64(e.first_ns, NSEC_PER_USEC) - div_u64(e.first_ns, NSEC_PER_SEC) * USEC_PER_SEC,
		   e.vm_id, e.op, e.off, e.val, e.len);
	if (e.count > 1)
		seq_printf(s, " x%u until %llu.%06llu", e.count,
			   div_u64(e.last_ns, NSEC_PER_SEC),
			   div_u64(e.last_ns, NSEC_PER_USEC) -
				   div_u64(e.last_ns, NSEC_PER_SEC) * USEC_PER_SEC);
	seq_putc(s, '\n');
	return 0;
}

static const struct seq_operations trace_seq_ops = {
	.start = trace_seq_start,
	.next = trace_seq_next,
	.stop = trace_seq_stop,
	.show = trace_seq_show,
};

static int trace_open(struct inode *inode, struct file *file)
{
	return seq_open(file, &trace_seq_ops);
}

static ssize_t trace_clear(struct file *file, const char __user *buf, size_t count, loff_t *ppos)
{
	unsigned long flags;

	spin_lock_irqsave(&trace_lock, flags);
	trace_head = 0;
	spin_unlock_irqrestore(&trace_lock, flags);
	return count;
}

static const struct file_operations trace_fops = {
	.owner = THIS_MODULE,
	.open = trace_open,
	.read = seq_read,
	.write = trace_clear,
	.llseek = seq_lseek,
	.release = seq_release,
};

/* Diagnostics only: the module works without the recorder if either step fails. */
void vgpu_rs_trace_init(void)
{
	trace_ring = vzalloc(array_size(VGPU_TRACE_ENTRIES, sizeof(*trace_ring)));
	if (!trace_ring) {
		pr_warn("vgpu_rs: no memory for the guest register recorder, trace_guest has no effect\n");
		return;
	}
	trace_dir = debugfs_create_dir("vgpu_rs", NULL);
	debugfs_create_file("guest_trace", 0600, trace_dir, NULL, &trace_fops);
}

/* Call after all mdevs are gone, so no access can be in flight. */
void vgpu_rs_trace_exit(void)
{
	debugfs_remove_recursive(trace_dir);
	trace_dir = NULL;
	vfree(trace_ring);
	trace_ring = NULL;
}
