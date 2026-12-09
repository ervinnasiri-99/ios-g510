/*
 * SPDX-License-Identifier: MIT
 * General Mobile GM 21 Plus (`G510`, MediaTek `MT6765G` Helio G37 + `MT6357` PMIC):
 * AP-side CPU DVFS for both Cortex-A53 clusters and CCI, plus UI activity boost and
 * fast-cluster scheduler preference (`sched_mapple_fast_cpus`).
 *
 * Verified against live G510 `boot_a.img` FDT `/opp_table0..2` and `mt6357-regulator`:
 *   DOM_LL  (CPUs 4..7, MP1, max 1800 MHz): ARMPLL_CON1   0x1000c210, MCUCFG 0x102007a4
 *   DOM_BIG (CPUs 0..3, MP0, max 2301 MHz): ARMPLL_L_CON1 0x1000c220, MCUCFG 0x102007a0
 *   DOM_CCI (interconnect, 1051 MHz):       CCIPLL_CON1   0x1000c230, MCUCFG 0x102007c0
 *   MT6357 shared VPROC (ELR0 0x14aa, DBG0 0x14a2) + software co-stepped VSRAM_PROC
 *   (VOSEL 0x19fa, DBG0 0x19cc bits [14:8]), uV = 518750 + 6250 * vsel, maintaining
 *   100 mV <= VSRAM - VPROC <= 200 mV (16 <= vsram - vproc <= 32, VSRAM floor 53 = 850 mV).
 */
#if defined(ARM64_BOARD_CONFIG_MT6781)
#include <stdint.h>
#include <string.h>
#include <kern/misc_protos.h>
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/thread_call.h>
#include <kern/processor.h>
#include <kern/recount.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>

extern int mtk_pwrap_read(uint32_t addr, uint32_t *value);                          /* MTKPwrap.cpp */
extern int mtk_pwrap_write_regulator(uint32_t addr, uint32_t mask, uint32_t value);
extern uint64_t sched_mapple_fast_cpus;                                                /* kern/sched_prim.c */

#define NOPP            16
#define FLOOR_IDX       13      /* LL 542, big 1085, CCI 392: keeps posdiv in {1,2,4} and ckdiv /1 */

struct mapple_opp {
	uint16_t mhz;
	uint8_t  vsel;
	uint8_t  pd;
};

/* CPUs 4..7 (ARMPLL 0x1000c210, MP1), 542..1800 MHz active range */
static const struct mapple_opp kBuiltinLL[NOPP] = {
	{ 1800, 96, 1 }, { 1682, 88, 1 }, { 1579, 81, 1 }, { 1491, 75, 2 },
	{ 1402, 69, 2 }, { 1314, 63, 2 }, { 1226, 57, 2 }, { 1138, 51, 2 },
	{ 1050, 45, 2 }, {  948, 40, 2 }, {  846, 35, 2 }, {  745, 30, 4 },
	{  643, 25, 4 }, {  542, 20, 4 }, {  501, 18, 4 }, {  400, 13, 4 },
};

/* CPUs 0..3 (ARMPLL_L 0x1000c220, MP0), 1085..2301 MHz active range */
static const struct mapple_opp kBuiltinBig[NOPP] = {
	{ 2301, 96, 1 }, { 2215, 88, 1 }, { 2139, 81, 1 }, { 2074, 75, 1 },
	{ 2009, 69, 1 }, { 1944, 63, 1 }, { 1879, 57, 1 }, { 1814, 51, 1 },
	{ 1750, 45, 1 }, { 1617, 40, 1 }, { 1484, 35, 2 }, { 1351, 30, 2 },
	{ 1218, 25, 2 }, { 1085, 20, 2 }, {  979, 18, 2 }, {  900, 13, 2 },
};

/* CCI bus (CCIPLL 0x1000c230), 392..1051 MHz active range */
static const struct mapple_opp kBuiltinCCI[NOPP] = {
	{ 1051, 96, 2 }, { 1000, 88, 2 }, {  955, 81, 2 }, {  917, 75, 2 },
	{  878, 69, 2 }, {  840, 63, 2 }, {  801, 57, 2 }, {  763, 51, 2 },
	{  724, 45, 4 }, {  658, 40, 4 }, {  592, 35, 4 }, {  525, 30, 4 },
	{  459, 25, 4 }, {  392, 20, 4 }, {  339, 18, 4 }, {  300, 13, 4 },
};

enum { DOM_LL = 0, DOM_BIG = 1, DOM_CCI = 2, NDOM = 3 };
static const char *const kDomName[NDOM] = { "ll", "big", "cci" };
static struct mapple_opp kOppLL[NOPP], kOppBig[NOPP], kOppCCI[NOPP];
static struct mapple_opp *const kOpp[NDOM] = { kOppLL, kOppBig, kOppCCI };
static const struct mapple_opp *const kBuiltin[NDOM] = { kBuiltinLL, kBuiltinBig, kBuiltinCCI };

static const uint64_t kPllCon1[NDOM] = { 0x1000c210ULL, 0x1000c220ULL, 0x1000c230ULL };
static const uint64_t kCkDiv[NDOM]   = { 0x102007a4ULL, 0x102007a0ULL, 0x102007c0ULL };

#define FHCTL_HP_EN             0x1000ce00ULL
#define TOPRGU_REQ_MODE         0x10007030ULL
#define TOPRGU_REQ_IRQ_EN       0x10007034ULL

#define VPROC_ELR0              0x14aa
#define VPROC_DBG0              0x14a2
#define VSRAM_VOSEL             0x19fa
#define VSRAM_DBG0              0x19cc
#define VPROC_MIN_VSEL          20u
#define VPROC_MAX_VSEL          96u
#define VSRAM_MIN_VSEL          53u     /* 850,000 uV floor */
#define VSRAM_MAX_VSEL          112u    /* 1,218,750 uV ceiling */

#define LL_FIRST                4
#define LL_LAST                 7
#define BIG_FIRST               0
#define BIG_LAST                3

static LCK_GRP_DECLARE(mt6781_cpufreq_grp, "mt6781_cpufreq");
static LCK_MTX_DECLARE(mt6781_cpufreq_lock, &mt6781_cpufreq_grp);

static int gMode = 1;
static bool gReady;
static bool gGov;
static bool gFast = true;
static bool gLowPower;
static int gIdx[NDOM];
static int gBootIdx[NDOM];
static int gMaxIdx[NDOM];
static int gLpmIdx[NDOM];
static int gThermIdx = 0;
static int gDown[NDOM];
static unsigned gBusy[NDOM];
static uint64_t gIdle[MAX_SCHED_CPUS], gWall[MAX_SCHED_CPUS];
static uint64_t gSteps, gVoltWrites, gErrors, gSamples;
static uint64_t gTimeAt[NDOM][NOPP];
static uint64_t gLastAt;
static const char *gWhy = "not started";
static thread_call_t gCall;

static bool gBoost = true;
static int gBoostIdx[NDOM];
static uint64_t gBoostAbs;
static volatile uint64_t gBoostUntil;
static volatile bool gBoosting;
static volatile bool gSlowPoll;
static uint64_t gBoostSignals, gBoostStarts, gBoostTime, gBoostLastTick;
static bool gFastSuspended;
static uint64_t gFastSuspends;
static uint32_t gRguMode, gRguIrq;

static inline uint32_t
rd(uint64_t pa)
{
	return ml_phys_read_word_64(pa);
}

static inline void
wr(uint64_t pa, uint32_t v)
{
	ml_phys_write_word_64(pa, v);
}

static unsigned
pll_mhz(int d)
{
	uint32_t con1 = rd(kPllCon1[d]);
	uint32_t sel = (con1 >> 24) & 7u;
	return (unsigned)((((uint64_t)(con1 & 0x3fffffu) * 26u) >> 14) >> (sel > 4u ? 4u : sel));
}

static int
vproc_read(uint32_t *vsel)
{
	uint32_t v = 0;
	int err = mtk_pwrap_read(VPROC_DBG0, &v);
	*vsel = v & 0x7fu;
	return err;
}

static int
vsram_read(uint32_t *vsel)
{
	uint32_t v = 0;
	int err = mtk_pwrap_read(VSRAM_DBG0, &v);
	*vsel = (v >> 8) & 0x7fu;
	return err;
}

static uint32_t
vsel_mv(uint32_t vsel)
{
	return (518750u + vsel * 6250u) / 1000u;
}

static bool
pmic_set_wait(uint32_t write_reg, uint32_t dbg_reg, unsigned dbg_shift, uint32_t target)
{
	gVoltWrites++;
	if (mtk_pwrap_write_regulator(write_reg, 0x7f, target) != 0) {
		return false;
	}
	for (int i = 0; i < 200; i++) {
		uint32_t dbg = 0;
		if (mtk_pwrap_read(dbg_reg, &dbg) == 0 && ((dbg >> dbg_shift) & 0x7fu) == target) {
			delay(25);
			return true;
		}
		delay(10);
	}
	return false;
}

static uint32_t
vsram_target_for(uint32_t vp)
{
	uint32_t vs = vp + 16u;
	if (vs < VSRAM_MIN_VSEL) {
		vs = VSRAM_MIN_VSEL;
	}
	if (vs > VSRAM_MAX_VSEL) {
		vs = VSRAM_MAX_VSEL;
	}
	return vs;
}

/*
 * Co-step MT6357 shared VPROC and VSRAM_PROC while maintaining
 * 100 mV <= VSRAM - VPROC <= 200 mV (16 <= vs - vp <= 32).
 */
static bool
rails_set(uint32_t want_vp)
{
	if (want_vp < VPROC_MIN_VSEL) {
		want_vp = VPROC_MIN_VSEL;
	}
	if (want_vp > VPROC_MAX_VSEL) {
		want_vp = VPROC_MAX_VSEL;
	}
	uint32_t want_vs = vsram_target_for(want_vp);
	uint32_t cur_vp = 0, cur_vs = 0;
	if (vproc_read(&cur_vp) != 0 || vsram_read(&cur_vs) != 0) {
		return false;
	}
	if (cur_vp == want_vp && cur_vs == want_vs) {
		return true;
	}

	if (want_vp > cur_vp || want_vs > cur_vs) {
		for (int iter = 0; iter < 16 && (cur_vp < want_vp || cur_vs < want_vs); iter++) {
			bool moved = false;
			uint32_t nvs = cur_vp + 32u;
			if (nvs > want_vs) {
				nvs = want_vs;
			}
			if (nvs > cur_vs) {
				if (!pmic_set_wait(VSRAM_VOSEL, VSRAM_DBG0, 8, nvs)) {
					return false;
				}
				cur_vs = nvs;
				moved = true;
			}
			uint32_t nvp = cur_vs > 16u ? cur_vs - 16u : 0u;
			if (nvp > want_vp) {
				nvp = want_vp;
			}
			if (nvp > cur_vp) {
				if (!pmic_set_wait(VPROC_ELR0, VPROC_DBG0, 0, nvp)) {
					return false;
				}
				cur_vp = nvp;
				moved = true;
			}
			if (!moved) {
				return false;
			}
		}
		return cur_vp >= want_vp && cur_vs >= want_vs;
	}

	for (int iter = 0; iter < 16 && (cur_vp > want_vp || cur_vs > want_vs); iter++) {
		bool moved = false;
		uint32_t nvp = cur_vs > 32u ? cur_vs - 32u : 0u;
		if (nvp < want_vp) {
			nvp = want_vp;
		}
		if (nvp < cur_vp) {
			if (!pmic_set_wait(VPROC_ELR0, VPROC_DBG0, 0, nvp)) {
				return false;
			}
			cur_vp = nvp;
			moved = true;
		}
		uint32_t nvs = cur_vp + 16u;
		if (nvs < want_vs) {
			nvs = want_vs;
		}
		if (nvs < cur_vs) {
			if (!pmic_set_wait(VSRAM_VOSEL, VSRAM_DBG0, 8, nvs)) {
				return false;
			}
			cur_vs = nvs;
			moved = true;
		}
		if (!moved) {
			return false;
		}
	}
	return cur_vp == want_vp && cur_vs == want_vs;
}

static uint32_t
shared_vsel_for(const int idx[NDOM])
{
	uint32_t a = kOppLL[idx[DOM_LL]].vsel;
	uint32_t b = kOppBig[idx[DOM_BIG]].vsel;
	uint32_t c = kOppCCI[idx[DOM_CCI]].vsel;
	uint32_t m = a > b ? a : b;
	return c > m ? c : m;
}

/* Switch MCUCFG mux via MAINPLL (2) whenever posdiv changes so the CPU clock never glitches. */
static void
pll_set(int d, const struct mapple_opp *o)
{
	uint64_t pa = kPllCon1[d], ckpa = kCkDiv[d];
	uint32_t con1 = rd(pa);
	uint32_t cur_sel = (con1 >> 24) & 7u;
	uint32_t sel = (o->pd == 1) ? 0u : (o->pd == 2) ? 1u : 2u;
	uint32_t dds = (((uint32_t)o->mhz * o->pd) << 14) / 26u;

	if (cur_sel != sel) {
		uint32_t ck = rd(ckpa);
		ck = (ck & ~((0x1fu << 17) | (3u << 9))) | (8u << 17) | (2u << 9);
		wr(ckpa, ck);
		__builtin_arm_dsb(0xf);
		delay(2);

		wr(pa, (con1 & ~((7u << 24) | 0x3fffffu)) | (sel << 24) | (dds & 0x3fffffu) | (1u << 31));
		__builtin_arm_dsb(0xf);
		delay(20);

		ck = (rd(ckpa) & ~(3u << 9)) | (1u << 9);
		wr(ckpa, ck);
		__builtin_arm_dsb(0xf);
		delay(2);
	} else {
		wr(pa, (con1 & ~0x3fffffu) | (dds & 0x3fffffu) | (1u << 31));
		__builtin_arm_dsb(0xf);
		delay(20);
	}
}

static void
account_time(void)
{
	uint64_t now = mach_absolute_time();
	if (gLastAt != 0) {
		for (int d = 0; d < NDOM; d++) {
			gTimeAt[d][gIdx[d]] += now - gLastAt;
		}
	}
	gLastAt = now;
}

static int
ceiling(int d)
{
	int c = gMaxIdx[d];
	if (gLowPower && gLpmIdx[d] > c) {
		c = gLpmIdx[d];
	}
	if (d != DOM_CCI && gThermIdx > c) {
		c = gThermIdx;
	}
	return c > FLOOR_IDX ? FLOOR_IDX : c;
}

static int
idx_for_mhz(int d, unsigned mhz)
{
	for (int i = NOPP - 1; i > 0; i--) {
		if (kOpp[d][i].mhz >= mhz) {
			return i;
		}
	}
	return 0;
}

static void
update_fast_map(void)
{
	uint64_t m = 0;
	if (gFast && gGov && !gFastSuspended && kOppBig[ceiling(DOM_BIG)].mhz >= 1800) {
		for (int c = BIG_FIRST; c <= BIG_LAST; c++) {
			if (processor_array[c] != PROCESSOR_NULL) {
				m |= 1ull << c;
			}
		}
	}
	sched_mapple_fast_cpus = m;
}

static bool
apply(const int want[NDOM])
{
	int idx[NDOM];
	bool change = false;
	for (int d = 0; d < NDOM; d++) {
		idx[d] = want[d] < 0 ? 0 : (want[d] >= NOPP ? NOPP - 1 : want[d]);
		change |= idx[d] != gIdx[d];
	}
	if (!change) {
		return true;
	}
	account_time();

	uint32_t want_vp = shared_vsel_for(idx);
	uint32_t cur_vp = 0;
	if (vproc_read(&cur_vp) != 0) {
		gErrors++;
		gWhy = "Vproc read failed";
		return false;
	}
	if (want_vp > cur_vp && !rails_set(want_vp)) {
		gErrors++;
		gWhy = "Vproc raise failed: frequencies unchanged";
		return false;
	}

	for (int d = 0; d < NDOM; d++) {
		if (idx[d] != gIdx[d]) {
			pll_set(d, &kOpp[d][idx[d]]);
			gIdx[d] = idx[d];
			gSteps++;
		}
	}

	if (want_vp < cur_vp && !rails_set(want_vp)) {
		gErrors++;
		gWhy = "Vproc lower failed (rail left high)";
	}
	return true;
}

static unsigned
cluster_busy(int first, int last)
{
	unsigned best = 0;
	uint64_t now = mach_absolute_time();
	for (int c = first; c <= last; c++) {
		processor_t p = processor_array[c];
		if (p == PROCESSOR_NULL) {
			continue;
		}
		struct recount_usage usage = { 0 };
		uint64_t idle = 0;
		recount_processor_usage(&p->pr_recount, &usage, &idle);
		uint64_t dw = now - gWall[c], di = idle - gIdle[c];
		gWall[c] = now;
		gIdle[c] = idle;
		if (dw == 0 || di > dw) {
			continue;
		}
		unsigned b = (unsigned)(1000u - (di * 1000u) / dw);
		if (b > best) {
			best = b;
		}
	}
	return best;
}

static int
gov_target(int d, unsigned busy)
{
	int cap = ceiling(d);
	if (busy >= 800) {
		return cap;
	}
	unsigned need = kOpp[d][gIdx[d]].mhz * busy / 500u;
	int t = idx_for_mhz(d, need);
	if (t < cap) {
		t = cap;
	}
	if (t > FLOOR_IDX) {
		t = FLOOR_IDX;
	}
	return t;
}

static void
gov_tick(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	bool slow = false;
	lck_mtx_lock(&mt6781_cpufreq_lock);
	if (gGov && gReady) {
		int want[NDOM];
		gSamples++;
		gBusy[DOM_LL] = cluster_busy(LL_FIRST, LL_LAST);
		gBusy[DOM_BIG] = cluster_busy(BIG_FIRST, BIG_LAST);
		uint64_t now = mach_absolute_time();
		bool boost = gBoost && now < gBoostUntil;
		if (boost) {
			gBoostStarts += !gBoosting;
			gBoostTime += (gBoosting && gBoostLastTick != 0) ? (now - gBoostLastTick) : 0;
		}
		gBoosting = boost;
		gBoostLastTick = now;

		for (int d = DOM_LL; d <= DOM_BIG; d++) {
			int t = gov_target(d, gBusy[d]);
			if (boost && t > gBoostIdx[d]) {
				t = gBoostIdx[d];
			}
			if (t > gIdx[d]) {
				if (++gDown[d] < 3) {
					t = gIdx[d];
				}
			} else {
				gDown[d] = 0;
			}
			if (t < ceiling(d)) {
				t = ceiling(d);
			}
			want[d] = t;
		}
		if (gFast && boost) {
			int need = idx_for_mhz(DOM_BIG, kOppLL[want[DOM_LL]].mhz);
			bool suspend = need < ceiling(DOM_BIG);
			if (!suspend && want[DOM_BIG] > need) {
				want[DOM_BIG] = need;
			}
			if (suspend != gFastSuspended) {
				gFastSuspended = suspend;
				gFastSuspends += suspend;
				update_fast_map();
			}
		}
		int fastest = want[DOM_LL] < want[DOM_BIG] ? want[DOM_LL] : want[DOM_BIG];
		want[DOM_CCI] = fastest < ceiling(DOM_CCI) ? ceiling(DOM_CCI) : fastest;
		gBusy[DOM_CCI] = gBusy[DOM_LL] > gBusy[DOM_BIG] ? gBusy[DOM_LL] : gBusy[DOM_BIG];
		if (!apply(want)) {
			gGov = false;
			update_fast_map();
			printf("CPUFREQ: %s, governor stopped\n", gWhy);
		}
		slow = !boost && gIdx[DOM_LL] == FLOOR_IDX && gIdx[DOM_BIG] == FLOOR_IDX && gBusy[DOM_CCI] < 100;
	}
	gSlowPoll = slow;
	bool again = gGov && gReady;
	lck_mtx_unlock(&mt6781_cpufreq_lock);
	if (again) {
		uint64_t deadline;
		clock_interval_to_deadline(slow ? 100 : 16, NSEC_PER_MSEC, &deadline);
		thread_call_enter_delayed(gCall, deadline);
	}
}

static void
gov_start(void)
{
	if (gGov || !gReady) {
		return;
	}
	gGov = true;
	memset(gDown, 0, sizeof(gDown));
	(void)cluster_busy(BIG_FIRST, LL_LAST);
	update_fast_map();
	uint64_t deadline;
	clock_interval_to_deadline(16, NSEC_PER_MSEC, &deadline);
	thread_call_enter_delayed(gCall, deadline);
}

static void
gov_stop(void)
{
	gGov = false;
	update_fast_map();
	thread_call_cancel(gCall);
}

static bool
init_checks(void)
{
	uint32_t hp = rd(FHCTL_HP_EN);
	if ((hp & 0x7u) != 0) {
		wr(FHCTL_HP_EN, hp & ~0x7u);
		delay(5);
	}
	for (int d = 0; d < NDOM; d++) {
		uint32_t ck = rd(kCkDiv[d]);
		if (((ck >> 17) & 0x1fu) > 8u || ((ck >> 9) & 3u) != 1u) {
			gWhy = "unexpected MCUCFG CPU clock divider / mux";
			return false;
		}
		unsigned mhz = pll_mhz(d);
		int idx = idx_for_mhz(d, mhz);
		if (idx > FLOOR_IDX) {
			idx = FLOOR_IDX;
		}
		gIdx[d] = gBootIdx[d] = idx;
	}
	uint32_t vp = 0, vs = 0;
	if (vproc_read(&vp) != 0 || vsram_read(&vs) != 0) {
		gWhy = "MT6357 VPROC / VSRAM read failed";
		return false;
	}
	if (vs < VSRAM_MIN_VSEL || vs <= vp) {
		gWhy = "MT6357 VSRAM headroom unexpectedly low";
		return false;
	}
	return true;
}

void
mt6781_cpufreq_ui_activity(void)
{
	if (!gBoost || !gGov) {
		return;
	}
	gBoostUntil = mach_absolute_time() + gBoostAbs;
	gBoostSignals++;
	if (!gBoosting && gSlowPoll && gCall != NULL) {
		gSlowPoll = false;
		thread_call_enter(gCall);
	}
}

void
mt6781_cpufreq_boost_stats(int *on, uint64_t *starts, uint64_t *ms, uint64_t *signals)
{
	uint64_t ns = 0;
	absolutetime_to_nanoseconds(gBoostTime, &ns);
	*on = gBoost && gGov;
	*starts = gBoostStarts;
	*ms = ns / NSEC_PER_MSEC;
	*signals = gBoostSignals;
}

void
mt6781_cpufreq_start(void)
{
	unsigned v = 0;
	if (PE_parse_boot_argn_alias("mp_cpufreq", "vivacpufreq", &v, sizeof(v))) {
		gMode = (int)v;
	}
	if (PE_parse_boot_argn_alias("mp_cpufreq_fast", "vivacpufast", &v, sizeof(v))) {
		gFast = v != 0;
	}
	for (int d = 0; d < NDOM; d++) {
		memcpy(kOpp[d], kBuiltin[d], sizeof(kBuiltinLL));
	}
	unsigned def[NDOM] = { 1800, 2301, 1051 };
	unsigned lpm[NDOM] = { 1314, 1750, 801 };
	const char *const arg[NDOM] = { "mp_cpufreq_ll", "mp_cpufreq_big", "mp_cpufreq_cci" };
	const char *const old[NDOM] = { "vivacpull", "vivacpubig", "vivacpucci" };
	for (int d = 0; d < NDOM; d++) {
		unsigned mhz = def[d];
		(void)PE_parse_boot_argn_alias(arg[d], old[d], &mhz, sizeof(mhz));
		gMaxIdx[d] = idx_for_mhz(d, mhz);
		while (gMaxIdx[d] < NOPP - 1 && kOpp[d][gMaxIdx[d]].mhz > mhz) {
			gMaxIdx[d]++;
		}
		gLpmIdx[d] = idx_for_mhz(d, lpm[d]);
		while (gLpmIdx[d] < NOPP - 1 && kOpp[d][gLpmIdx[d]].mhz > lpm[d]) {
			gLpmIdx[d]++;
		}
	}
	unsigned boostMhz = 0, boostMs = 250;
	(void)PE_parse_boot_argn_alias("mp_cpufreq_boost", "vivacpuboost", &boostMhz, sizeof(boostMhz));
	(void)PE_parse_boot_argn_alias("mp_cpufreq_boost_ms", "vivacpuboostms", &boostMs, sizeof(boostMs));
	gBoost = boostMs != 0;
	nanoseconds_to_absolutetime((uint64_t)(boostMs > 5000 ? 5000 : boostMs) * NSEC_PER_MSEC, &gBoostAbs);
	for (int d = DOM_LL; d <= DOM_BIG; d++) {
		gBoostIdx[d] = 0;
		if (boostMhz != 0) {
			gBoostIdx[d] = idx_for_mhz(d, boostMhz);
			while (gBoostIdx[d] < FLOOR_IDX && kOpp[d][gBoostIdx[d]].mhz > boostMhz) {
				gBoostIdx[d]++;
			}
		}
	}
	if (PE_parse_boot_argn_alias("mp_lpm_cpu", "vivalpmcpu", &v, sizeof(v))) {
		gLpmIdx[DOM_BIG] = idx_for_mhz(DOM_BIG, v);
		while (gLpmIdx[DOM_BIG] < NOPP - 1 && kOppBig[gLpmIdx[DOM_BIG]].mhz > v) {
			gLpmIdx[DOM_BIG]++;
		}
	}
	gRguMode = rd(TOPRGU_REQ_MODE);
	gRguIrq = rd(TOPRGU_REQ_IRQ_EN);

	if (gMode == 0) {
		gWhy = "off (mp_cpufreq=0)";
		printf("CPUFREQ: off (mp_cpufreq=0), clocks left at boot values\n");
		return;
	}

	gCall = thread_call_allocate_with_options(gov_tick, NULL, THREAD_CALL_PRIORITY_KERNEL, THREAD_CALL_OPTIONS_ONCE);
	lck_mtx_lock(&mt6781_cpufreq_lock);
	gReady = init_checks();
	if (gReady) {
		gWhy = "ok";
		account_time();
		if (gMode == 1) {
			gov_start();
		}
	}
	lck_mtx_unlock(&mt6781_cpufreq_lock);
	printf("CPUFREQ: %s; boot ll %u MHz big %u MHz cci %u MHz; %s (TOPRGU req 0x%x irq 0x%x)\n",
	    gWhy, pll_mhz(DOM_LL), pll_mhz(DOM_BIG), pll_mhz(DOM_CCI),
	    !gReady ? "disabled" : (gMode == 1 ? "governor on" : "manual (link)"), gRguMode, gRguIrq);
}

void
mt6781_cpufreq_set_lowpower(int on)
{
	lck_mtx_lock(&mt6781_cpufreq_lock);
	gLowPower = on != 0;
	update_fast_map();
	lck_mtx_unlock(&mt6781_cpufreq_lock);
}

void
mt6781_cpufreq_set_thermal_cap(int idx)
{
	gThermIdx = idx < 0 ? 0 : (idx > FLOOR_IDX ? FLOOR_IDX : idx);
}

int
mt6781_cpufreq_thermal_cap(void)
{
	return gThermIdx;
}

#define SAY(...) do { if (o < len) o += (size_t)snprintf(out + o, len - o, __VA_ARGS__); } while (0)

static int
dom_of(const char *s)
{
	for (int d = 0; d < NDOM; d++) {
		if (strncmp(s, kDomName[d], strlen(kDomName[d])) == 0) {
			return d;
		}
	}
	return -1;
}

static const char *
skip(const char *s)
{
	while (*s == ' ') {
		s++;
	}
	return s;
}

static const char *
word_end(const char *s)
{
	while (*s && *s != ' ') {
		s++;
	}
	return s;
}

void
mt6781_cpufreq_link(const char *args, char *out, size_t len)
{
	size_t o = 0;
	const char *a = skip(args ? args : "");
	if (len == 0) {
		return;
	}
	out[0] = 0;
	lck_mtx_lock(&mt6781_cpufreq_lock);
	if (strncmp(a, "gov", 3) == 0) {
		const char *b = skip(word_end(a));
		if (strncmp(b, "on", 2) == 0) {
			gov_start();
		} else if (strncmp(b, "off", 3) == 0) {
			gov_stop();
		}
		SAY("governor %s\n", gGov ? "on" : "off");
	} else if (strncmp(a, "fast", 4) == 0) {
		const char *b = skip(word_end(a));
		gFast = strncmp(b, "off", 3) != 0;
		update_fast_map();
		SAY("fast cluster preference %s (fast cpus 0x%llx)\n", gFast ? "on" : "off", sched_mapple_fast_cpus);
	} else if (strncmp(a, "boost", 5) == 0) {
		const char *b = skip(word_end(a));
		if (strncmp(b, "on", 2) == 0) {
			gBoost = true;
			if (gBoostAbs == 0) {
				nanoseconds_to_absolutetime(250 * NSEC_PER_MSEC, &gBoostAbs);
			}
		} else if (strncmp(b, "off", 3) == 0) {
			gBoost = false;
		}
		uint64_t ns = 0;
		absolutetime_to_nanoseconds(gBoostAbs, &ns);
		SAY("UI boost %s (%llu ms, ll >= %u MHz, big >= %u MHz)\n", gBoost ? "on" : "off", ns / NSEC_PER_MSEC,
		    kOppLL[gBoostIdx[DOM_LL]].mhz, kOppBig[gBoostIdx[DOM_BIG]].mhz);
	} else if (strncmp(a, "reset", 5) == 0) {
		gBoostSignals = gBoostStarts = gBoostTime = gFastSuspends = 0;
		gSteps = gVoltWrites = gErrors = gSamples = 0;
		memset(gTimeAt, 0, sizeof(gTimeAt));
		gLastAt = 0;
		account_time();
		SAY("counters reset\n");
	} else if (strncmp(a, "set", 3) == 0 || strncmp(a, "max", 3) == 0) {
		bool set = a[0] == 's';
		const char *b = skip(word_end(a));
		int d = dom_of(b);
		const char *c = skip(word_end(b));
		unsigned mhz = 0;
		while (*c >= '0' && *c <= '9') {
			mhz = mhz * 10u + (unsigned)(*c++ - '0');
		}
		if (d < 0 || mhz == 0) {
			SAY("usage: cpu %s ll|big|cci MHz\n", set ? "set" : "max");
		} else if (!gReady) {
			SAY("not available: %s\n", gWhy);
		} else if (set && gGov) {
			SAY("governor is on: cpu gov off first\n");
		} else {
			int i = idx_for_mhz(d, mhz);
			while (i < NOPP - 1 && kOpp[d][i].mhz > mhz) {
				i++;
			}
			if (set) {
				int want[NDOM] = { gIdx[0], gIdx[1], gIdx[2] };
				want[d] = i < ceiling(d) ? ceiling(d) : i;
				bool ok = apply(want);
				SAY("%s -> %u MHz (opp %d): %s\n", kDomName[d], kOpp[d][gIdx[d]].mhz, gIdx[d], ok ? "ok" : gWhy);
			} else {
				gMaxIdx[d] = i;
				update_fast_map();
				SAY("%s ceiling %u MHz (opp %d)\n", kDomName[d], kOpp[d][i].mhz, i);
			}
		}
	} else {
		uint32_t vp = 0, vs = 0;
		(void)vproc_read(&vp);
		(void)vsram_read(&vs);
		account_time();
		SAY("cpufreq (G510 MT6765G): %s, governor %s, mode %d, low power %s, fast cpus 0x%llx\n",
		    gWhy, gGov ? "on" : "off", gMode, gLowPower ? "on" : "off", sched_mapple_fast_cpus);
		for (int d = 0; d < NDOM; d++) {
			SAY("  %-3s %4u MHz (opp %2d, table %4u, boot %4u), ceiling %4u, busy %3u.%u %%\n", kDomName[d],
			    pll_mhz(d), gIdx[d], kOpp[d][gIdx[d]].mhz, kOpp[d][gBootIdx[d]].mhz, kOpp[d][ceiling(d)].mhz,
			    gBusy[d] / 10, gBusy[d] % 10);
		}
		{
			uint64_t bns = 0, bms = 0;
			absolutetime_to_nanoseconds(gBoostTime, &bns);
			absolutetime_to_nanoseconds(gBoostAbs, &bms);
			SAY("  UI boost %s%s (%llu ms, ll >= %u big >= %u MHz): %llu boosts, %llu ms, %llu signals\n",
			    gBoost ? "on" : "off", gBoosting ? ", active" : "",
			    bms / NSEC_PER_MSEC, kOppLL[gBoostIdx[DOM_LL]].mhz, kOppBig[gBoostIdx[DOM_BIG]].mhz,
			    gBoostStarts, bns / NSEC_PER_MSEC, gBoostSignals);
		}
		SAY("  MT6357 Vproc %u mV (vsel %u), Vsram %u mV (vsel %u); %llu steps, %llu rail writes, %llu errors, %llu samples\n",
		    vsel_mv(vp), vp, vsel_mv(vs), vs, gSteps, gVoltWrites, gErrors, gSamples);
		for (int d = 0; d < NDOM; d++) {
			uint64_t tot = 0;
			for (int i = 0; i < NOPP; i++) {
				tot += gTimeAt[d][i];
			}
			SAY("  time %-3s:", kDomName[d]);
			for (int i = 0; i < NOPP && tot; i++) {
				if (gTimeAt[d][i] * 100 / tot) {
					SAY(" %u:%llu%%", kOpp[d][i].mhz, gTimeAt[d][i] * 100 / tot);
				}
			}
			SAY("\n");
		}
		SAY("usage: cpu [status] | gov on|off | set ll|big|cci MHz | max ll|big|cci MHz | fast on|off | boost on|off | reset\n");
	}
	lck_mtx_unlock(&mt6781_cpufreq_lock);
}
#endif /* ARM64_BOARD_CONFIG_MT6781 */
