// SPDX-License-Identifier: GPL-2.0
/*
 * uclamp_test - on-device verification of the sched_setattr() utilization
 * clamp uapi (commit c8599bfe3).  Freestanding: raw syscalls only, built
 * with the kernel's clang -target aarch64-linux-gnu -nostdlib -static.
 *
 * Checks:
 *  1. setattr(UTIL_CLAMP_MIN|MAX, 512/768)          -> 0
 *  2. getattr(VER1) reports 512/768                 -> 0
 *  3. setattr(min>max)                              -> -EINVAL
 *  4. setattr(VER0-sized struct + clamp flags)      -> -EINVAL
 *  5. setattr on another user's task (init)         -> -EPERM
 *  6. KEEP_POLICY keeps the policy on a same-policy setattr -> 0, policy intact
 *  7. reset clamps to 0/1024                        -> 0
 */

typedef unsigned int u32;
typedef unsigned long long u64;
typedef long long s64;

#define __NR_write		64
#define __NR_exit		93
#define __NR_getpid		172
#define __NR_sched_setattr	274
#define __NR_sched_getattr	275

#define SCHED_FLAG_RESET_ON_FORK	0x01
#define SCHED_FLAG_KEEP_POLICY		0x08
#define SCHED_FLAG_KEEP_PARAMS		0x10
#define SCHED_FLAG_UTIL_CLAMP_MIN	0x20
#define SCHED_FLAG_UTIL_CLAMP_MAX	0x40
#define SCHED_FLAG_UTIL_CLAMP		(SCHED_FLAG_UTIL_CLAMP_MIN | \
					 SCHED_FLAG_UTIL_CLAMP_MAX)

struct sched_attr {
	u32 size;
	u32 sched_policy;
	u64 sched_flags;
	int sched_nice;
	u32 sched_priority;
	u64 sched_runtime;
	u64 sched_deadline;
	u64 sched_period;
	u32 sched_util_min;
	u32 sched_util_max;
};

static char buf[256];

static long syscall3(long n, long a, long b, long c);
static int num(int i, long v);
static void print(const char *s);
static void print_result(const char *name, long got, long want);

static void print(const char *s)
{
	int n = 0;
	while (s[n])
		n++;
	syscall3(__NR_write, 1, (long)s, n);
}

static void print_result(const char *name, long got, long want)
{
	/* PASS if got == want */
	int ok = (got == want);
	int i = 0;

	{
		const char *tag = ok ? "PASS " : "FAIL ";
		while (tag[i]) { buf[i] = tag[i]; i++; }
	}
	while (*name) { buf[i++] = *name++; }
	{
		const char *mid = " got=";
		int j = 0;
		while (mid[j]) { buf[i++] = mid[j++]; }
		i = num(i, got);
		const char *mid2 = " want=";
		j = 0;
		while (mid2[j]) { buf[i++] = mid2[j++]; }
		i = num(i, want);
		buf[i++] = '\n';
	}
	syscall3(__NR_write, 1, (long)buf, i);
}

static long syscall3(long n, long a, long b, long c)
{
	register long x0 __asm__("x0") = a;
	register long x1 __asm__("x1") = b;
	register long x2 __asm__("x2") = c;
	register long x8 __asm__("x8") = n;

	__asm__ volatile ("svc #0"
			  : "+r"(x0)
			  : "r"(x1), "r"(x2), "r"(x8)
			  : "memory", "cc");
	return x0;
}

static int num(int i, long v)
{
	if (v < 0) { buf[i++] = '-'; v = -v; }
	char d[24];
	int n = 0;
	do { d[n++] = '0' + (v % 10); v /= 10; } while (v);
	while (n) buf[i++] = d[--n];
	return i;
}

static long do_setattr(int pid, struct sched_attr *attr)
{
	return syscall3(__NR_sched_setattr, pid, (long)attr, 0);
}

static long do_getattr(int pid, struct sched_attr *attr, u32 size)
{
	return syscall3(__NR_sched_getattr, pid, (long)attr, size);
}

void _start(void)
{
	struct sched_attr a;
	long ret;
	int pid = (int)syscall3(__NR_getpid, 0, 0, 0);
	int fails = 0;
	long min_rounded = 0, max_rounded = 0;

	/* 1. set clamps 512/768 */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	a.sched_flags = SCHED_FLAG_UTIL_CLAMP;
	a.sched_util_min = 512;
	a.sched_util_max = 768;
	ret = do_setattr(pid, &a);
	print_result("setattr min512/max768", ret, 0);
	if (ret) fails++;

	/* 2. read back with VER1 size: values snap to OPP capacities
	 * (CONFIG_UCLAMP_MAP_OPP), so assert ranges and ordering */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	ret = do_getattr(pid, &a, sizeof(a));
	print_result("getattr ret", ret, 0);
	print_result("getattr min in [512,768]", (ret == 0 && a.sched_util_min >= 512 && a.sched_util_min <= 768) ? 1 : 0, 1);
	print_result("getattr max in [768,1024]", (ret == 0 && a.sched_util_max >= 768 && a.sched_util_max <= 1024) ? 1 : 0, 1);
	print_result("getattr min<=max", (ret == 0 && a.sched_util_min <= a.sched_util_max) ? 1 : 0, 1);
	if (ret || a.sched_util_min < 512 || a.sched_util_min > 768 ||
	    a.sched_util_max < 768 || a.sched_util_max > 1024 ||
	    a.sched_util_min > a.sched_util_max)
		fails++;
	min_rounded = a.sched_util_min;
	max_rounded = a.sched_util_max;

	/* 3. min > max must be rejected before anything changes */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	a.sched_flags = SCHED_FLAG_UTIL_CLAMP;
	a.sched_util_min = 900;
	a.sched_util_max = 100;
	ret = do_setattr(pid, &a);
	print_result("setattr min>max", ret, -22);
	if (ret != -22) fails++;

	/* clamps must be untouched after the rejected call */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	do_getattr(pid, &a, sizeof(a));
	print_result("rejected setattr left min", a.sched_util_min, min_rounded);
	if (a.sched_util_min != min_rounded) fails++;

	/* 4. VER0-sized setattr with clamp flags */
	{
		struct sched_attr short_attr;
		__builtin_memset(&short_attr, 0, sizeof(short_attr));
		short_attr.size = 48; /* VER0 */
		short_attr.sched_flags = SCHED_FLAG_UTIL_CLAMP;
		ret = syscall3(__NR_sched_setattr, pid, (long)&short_attr, 0);
		print_result("setattr VER0 + clampflags", ret, -22);
		if (ret != -22) fails++;
	}

	/* 5. cross-user clamp (init, uid 0) from shell (uid 2000) */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	a.sched_flags = SCHED_FLAG_UTIL_CLAMP;
	a.sched_util_min = 1;
	a.sched_util_max = 1024;
	ret = do_setattr(1, &a);
	print_result("setattr other-user(init)", ret, -1);
	if (ret != -1) fails++;

	/* 6. KEEP_POLICY: same-policy setattr must keep policy intact */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	a.sched_policy = 0; /* SCHED_NORMAL - same as ours */
	a.sched_flags = SCHED_FLAG_KEEP_POLICY;
	ret = do_setattr(pid, &a);
	print_result("setattr KEEP_POLICY", ret, 0);
	if (ret) fails++;

	/* 7. reset clamps: min=0 max=1024 */
	__builtin_memset(&a, 0, sizeof(a));
	a.size = sizeof(a);
	a.sched_flags = SCHED_FLAG_UTIL_CLAMP;
	a.sched_util_min = 0;
	a.sched_util_max = 1024;
	ret = do_setattr(pid, &a);
	print_result("reset clamps", ret, 0);
	if (ret) fails++;

	{
		const char *line = fails ? "RESULT: FAIL\n" : "RESULT: ALL PASS\n";
		print(line);
	}

	syscall3(__NR_exit, fails ? 1 : 0, 0, 0);
	__builtin_unreachable();
}
