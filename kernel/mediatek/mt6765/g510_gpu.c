/*
 * SPDX-License-Identifier: MIT
 * General Mobile GM 21 Plus (`G510` / `MT6765G` Helio G37):
 * Stage-1 PowerVR Rogue GE8320 (`BVNC 22.87.104.18`, `0x13000000`, `MFG_CFG 0x13ffe000`)
 * power-domain, clock, reset, register-probe, and firmware-loader bring-up driver.
 *
 * All MT6765G hardware offsets & sequences verified against live G510 stock kernel/FDT:
 *   MFGPLL        APMIXEDSYS 0x1000c24c / 0x1000c250 / 0x1000c258 (200..680 MHz)
 *   mfg_sel       TOPCKGEN CLK_CFG_1 0x10000050[1:0] (0=26M, 1=mfgpll, 2=syspll_d3, 3=univpll_d3)
 *                 gate bit 7 (0x80), latched by CLK_CFG_UPDATE 0x10000004 bit 4
 *   MTCMOS        SPM 0x10006000: ASYNC (0x334, STA bit 23), MFG (0x338, STA bit 4, SRAM 0x100/0x1000),
 *                 CORE0 (0x34c, STA bit 7, SRAM 0x100/0x1000); bus prot INFRA 0x100012a0/12a4/1228
 *                 bits 0x02000000 (step1) and 0x00600000 (step2)
 *   MFG_CG        0x13ffe000 / 0x13ffe004 (SET) / 0x13ffe008 (CLR), BG3D bit 0
 *   PowerVR RGX   0x13000000: CLK_CTRL 0x00, CLK_STATUS 0x08, CORE_ID 0x18, CORE_REVISION 0x20,
 *                 TIMER 0xd0, SOFT_RESET 0x100, EVENT_STATUS 0x130, PRODUCT_ID 0xf308
 */
#include <pexpert/arm64/board_config.h>

#if defined(MT6765_ANGELICA)
#include <sys/param.h>
#include <sys/systm.h>
#include <libkern/libkern.h>
#include <sys/vnode.h>
#include <sys/vnode_internal.h>
#include <sys/fcntl.h>
#include <sys/uio.h>
#include <kern/clock.h>
#include <kern/kalloc.h>
#include <kern/locks.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>

extern int mtk_pwrap_read(uint32_t addr, uint32_t *value); /* MTKPwrap.cpp */
void g510_gpu_link(const char *args, char *out, size_t outLen);

/* TOPCKGEN */
#define CLK_CFG_UPDATE           0x10000004ULL
#define CLK_CFG_1                0x10000050ULL
#define CLK_CFG_1_SET            0x10000054ULL
#define CLK_CFG_1_CLR            0x10000058ULL
#define MFG_UPD_BIT              (1u << 4)
#define MFG_PDN_BIT              (1u << 7)
#define MFG_MUX_MASK             0x3u

/* APMIXEDSYS MFGPLL */
#define MFGPLL_CON0              0x1000c24cULL
#define MFGPLL_CON1              0x1000c250ULL
#define MFGPLL_PWR_CON0          0x1000c258ULL
#define PLL_EN_BIT               (1u << 0)
#define PLL_PWR_ON               (1u << 0)
#define PLL_ISO_EN               (1u << 1)
#define PLL_PCW_CHG              (1u << 31)

/* INFRACFG_AO bus protection */
#define INFRA_TOPAXI_PROTECTSTA1 0x10001228ULL
#define INFRA_TOPAXI_PROTECT_SET 0x100012a0ULL
#define INFRA_TOPAXI_PROTECT_CLR 0x100012a4ULL
#define MFG_PROT_STEP1           0x02000000u
#define MFG_PROT_STEP2           0x00600000u

/* SPM MTCMOS */
#define SPM_POWERON_CONFIG_EN    0x10006000ULL
#define SPM_PROJECT_KEY          0x0b160001u
#define SPM_PWR_STATUS           0x10006180ULL
#define SPM_PWR_STATUS_2ND       0x10006184ULL
#define SPM_MFG_ASYNC_PWR_CON    0x10006334ULL
#define SPM_MFG_PWR_CON          0x10006338ULL
#define SPM_MFG_CORE0_PWR_CON    0x1000634cULL

#define PWR_RST_B                (1u << 0)
#define PWR_ISO                  (1u << 1)
#define PWR_ON                   (1u << 2)
#define PWR_ON_2ND               (1u << 3)
#define PWR_CLK_DIS              (1u << 4)
#define SRAM_PDN                 (1u << 8)
#define SRAM_PDN_ACK             (1u << 12)

#define STA_MFG_ASYNC            (1u << 23)
#define STA_MFG                  (1u << 4)
#define STA_MFG_CORE0            (1u << 7)

/* MFG_CFG clock gate */
#define MFG_CG_CON               0x13ffe000ULL
#define MFG_CG_SET               0x13ffe004ULL
#define MFG_CG_CLR               0x13ffe008ULL
#define MFG_CG_BG3D              (1u << 0)

/* MT6357 VCORE read-only */
#define PMIC_VCORE_DBG0          0x1522u

/* PowerVR Rogue GE8320 registers (0x13000000, 64-bit little-endian split words) */
#define RGX_BASE                 0x13000000ULL
#define RGX_CR_CLK_CTRL          0x0000u
#define RGX_CR_CLK_STATUS        0x0008u
#define RGX_CR_CORE_ID           0x0018u
#define RGX_CR_CORE_REVISION     0x0020u
#define RGX_CR_TIMER             0x0160u
#define RGX_CR_SOFT_RESET        0x0100u
#define RGX_CR_SOFT_RESET2       0x0108u
#define RGX_CR_EVENT_STATUS      0x0130u
#define RGX_CR_MIPS_DEBUG_FAULT  0x0868u
#define RGX_CR_MIPS_DEBUG_STATUS 0x0878u
#define RGX_CR_SLC_CTRL_MISC     0x3800u
#define RGX_CR_SLC_CTRL_BYPASS   0x3828u
#define RGX_CR_SYS_BUS_SECURE    0xa100u
#define RGX_CR_PRODUCT_ID        0xf308u

#define G510_GPU_FW_PRIMARY      "/usr/share/firmware/gpu/rgx.fw.22.87.104.18"
#define G510_GPU_FW_FALLBACK     "/usr/share/firmware/gpu/rgx.fw"

static LCK_GRP_DECLARE(g510_gpu_grp, "g510_gpu");
static LCK_MTX_DECLARE(g510_gpu_lock, &g510_gpu_grp);

static bool g_powered = false;
static bool g_mips_started = false;
static uint32_t g_freq_mhz = 400u;
static uint8_t *g_fw_buf = NULL;
static uint32_t g_fw_size = 0;
static char g_fw_path[96] = "none";

#define SAY(...) do { if (*o < len) *o += (size_t)snprintf(out + *o, len - *o, __VA_ARGS__); } while (0)

static inline uint32_t
rd32(uint64_t pa)
{
	return ml_phys_read_word_64(pa);
}

static inline void
wr32(uint64_t pa, uint32_t v)
{
	ml_phys_write_word_64(pa, v);
}

static inline uint64_t
rgx_rd64(uint32_t off)
{
	uint32_t hi = rd32(RGX_BASE + off + 4u);
	__builtin_arm_dsb(0xf);
	uint32_t lo = rd32(RGX_BASE + off);
	__builtin_arm_dsb(0xf);
	return ((uint64_t)hi << 32) | (uint64_t)lo;
}

static inline void
rgx_wr64(uint32_t off, uint64_t v)
{
	__builtin_arm_dsb(0xf);
	wr32(RGX_BASE + off, (uint32_t)(v & 0xffffffffu));
	__builtin_arm_dsb(0xf);
	wr32(RGX_BASE + off + 4u, (uint32_t)(v >> 32));
	__builtin_arm_dsb(0xf);
}

static bool
poll_mask32(uint64_t pa, uint32_t mask, uint32_t want, unsigned timeout_us)
{
	for (unsigned t = 0; t <= timeout_us; t += 10u) {
		if ((rd32(pa) & mask) == want) {
			return true;
		}
		delay(10);
	}
	return false;
}

static uint32_t
mfgpll_read_mhz(void)
{
	if ((rd32(MFGPLL_CON0) & PLL_EN_BIT) == 0u) {
		return 0u;
	}
	uint32_t con1 = rd32(MFGPLL_CON1);
	uint32_t pos = (con1 >> 24) & 7u;
	uint32_t pcw = con1 & 0x3fffffu;
	if (pos > 4u) {
		pos = 4u;
	}
	return (uint32_t)((((uint64_t)pcw * 26ULL) >> 14) >> pos);
}

static uint32_t
mfg_clamp_mhz(uint32_t mhz)
{
	if (mhz < 200u) {
		return 200u;
	}
	if (mhz > 680u) {
		return 680u;
	}
	return mhz;
}

static void
mfg_set_mux(uint32_t sel, bool gate_off)
{
	wr32(CLK_CFG_1_CLR, MFG_MUX_MASK | MFG_PDN_BIT);
	uint32_t val = sel & MFG_MUX_MASK;
	if (gate_off) {
		val |= MFG_PDN_BIT;
	}
	if (val != 0u) {
		wr32(CLK_CFG_1_SET, val);
	}
	wr32(CLK_CFG_UPDATE, MFG_UPD_BIT);
	__builtin_arm_dsb(0xf);
	delay(5);
}

static void
mfgpll_program(uint32_t mhz)
{
	uint32_t pos = (mhz <= 475u) ? 2u : 1u; /* posdiv: sel=2 -> /4, sel=1 -> /2 */
	uint32_t div = 1u << pos;
	uint32_t pcw = (uint32_t)((((uint64_t)mhz * div) << 14) / 26ULL);
	bool enabled = (rd32(MFGPLL_CON0) & PLL_EN_BIT) != 0u;

	if (!enabled) {
		uint32_t pwr = rd32(MFGPLL_PWR_CON0);
		wr32(MFGPLL_PWR_CON0, pwr | PLL_PWR_ON);
		delay(5);
		wr32(MFGPLL_PWR_CON0, (pwr | PLL_PWR_ON) & ~PLL_ISO_EN);
		delay(5);
	}

	uint32_t con1 = rd32(MFGPLL_CON1);
	con1 = (con1 & ~((7u << 24) | 0x3fffffu)) | (pos << 24) | (pcw & 0x3fffffu);
	if (enabled) {
		con1 |= PLL_PCW_CHG;
	}
	wr32(MFGPLL_CON1, con1);
	__builtin_arm_dsb(0xf);

	if (!enabled) {
		wr32(MFGPLL_CON0, rd32(MFGPLL_CON0) | PLL_EN_BIT);
	}
	delay(25);
}

static bool
spm_power_domain_on(uint64_t pwr_con, uint32_t sta_bit, bool has_sram)
{
	wr32(SPM_POWERON_CONFIG_EN, SPM_PROJECT_KEY);
	uint32_t v = rd32(pwr_con);
	v |= PWR_ON;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v |= PWR_ON_2ND;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);

	if (!poll_mask32(SPM_PWR_STATUS, sta_bit, sta_bit, 5000u) ||
	    !poll_mask32(SPM_PWR_STATUS_2ND, sta_bit, sta_bit, 5000u)) {
		return false;
	}

	v = rd32(pwr_con) & ~PWR_CLK_DIS;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v &= ~PWR_ISO;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v |= PWR_RST_B;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);

	if (has_sram) {
		v &= ~SRAM_PDN;
		wr32(pwr_con, v);
		__builtin_arm_dsb(0xf);
		if (!poll_mask32(pwr_con, SRAM_PDN_ACK, 0u, 5000u)) {
			return false;
		}
	}
	delay(5);
	return true;
}

static bool
spm_power_domain_off(uint64_t pwr_con, uint32_t sta_bit, bool has_sram)
{
	wr32(SPM_POWERON_CONFIG_EN, SPM_PROJECT_KEY);
	uint32_t v = rd32(pwr_con);
	if (has_sram) {
		v |= SRAM_PDN;
		wr32(pwr_con, v);
		__builtin_arm_dsb(0xf);
		if (!poll_mask32(pwr_con, SRAM_PDN_ACK, SRAM_PDN_ACK, 5000u)) {
			return false;
		}
	}
	v |= PWR_ISO;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v |= PWR_CLK_DIS;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v &= ~PWR_RST_B;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v &= ~PWR_ON;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);
	v &= ~PWR_ON_2ND;
	wr32(pwr_con, v);
	__builtin_arm_dsb(0xf);

	return poll_mask32(SPM_PWR_STATUS, sta_bit, 0u, 5000u) &&
	       poll_mask32(SPM_PWR_STATUS_2ND, sta_bit, 0u, 5000u);
}

static bool
hw_is_powered(void)
{
	uint32_t st1 = rd32(SPM_PWR_STATUS);
	uint32_t need = STA_MFG_ASYNC | STA_MFG | STA_MFG_CORE0;
	if ((st1 & need) != need) {
		return false;
	}
	if ((rd32(CLK_CFG_1) & MFG_PDN_BIT) != 0u) {
		return false;
	}
	if ((rd32(MFG_CG_CON) & MFG_CG_BG3D) != 0u) {
		return false;
	}
	return true;
}

static void
read_bvnc(uint32_t *b, uint32_t *v, uint32_t *n, uint32_t *c, uint64_t *core_id_out, uint64_t *core_rev_out)
{
	uint64_t cid = rgx_rd64(RGX_CR_CORE_ID);
	uint64_t crev = rgx_rd64(RGX_CR_CORE_REVISION);
	if ((crev >> 48) != 0ULL) {
		/* Rogue 64-bit packed 16-bit BVNC in CORE_REVISION (e.g. 0x0016005700680012 -> 22.87.104.18) */
		*b = (uint32_t)((crev >> 48) & 0xffffu);
		*v = (uint32_t)((crev >> 32) & 0xffffu);
		*n = (uint32_t)((crev >> 16) & 0xffffu);
		*c = (uint32_t)(crev & 0xffffu);
	} else {
		*b = (uint32_t)((crev >> 16) & 0xffu);
		*v = (uint32_t)((crev >> 8) & 0xffu);
		*n = (uint32_t)((cid >> 8) & 0xffu);
		*c = (uint32_t)(cid & 0xffu);
	}
	if (core_id_out != NULL) {
		*core_id_out = cid;
	}
	if (core_rev_out != NULL) {
		*core_rev_out = crev;
	}
}

static void
gpu_do_on(char *out, size_t len, size_t *o)
{
	uint32_t target = mfg_clamp_mhz(g_freq_mhz);
	mfg_set_mux(2u, false); /* park safely on syspll_d3 before programming MFGPLL */
	mfgpll_program(target);
	mfg_set_mux(1u, false); /* switch mfg_sel -> mfgpll_ck & ungate bit 7 */

	if (!spm_power_domain_on(SPM_MFG_ASYNC_PWR_CON, STA_MFG_ASYNC, false)) {
		SAY("gpu on: timeout waiting for SYS_MFG_ASYNC (sta=0x%08x con=0x%08x)\n",
		    rd32(SPM_PWR_STATUS), rd32(SPM_MFG_ASYNC_PWR_CON));
		return;
	}
	if (!spm_power_domain_on(SPM_MFG_PWR_CON, STA_MFG, true)) {
		SAY("gpu on: timeout waiting for SYS_MFG (sta=0x%08x con=0x%08x)\n",
		    rd32(SPM_PWR_STATUS), rd32(SPM_MFG_PWR_CON));
		return;
	}
	wr32(INFRA_TOPAXI_PROTECT_CLR, MFG_PROT_STEP2);
	__builtin_arm_dsb(0xf);
	delay(5);
	wr32(INFRA_TOPAXI_PROTECT_CLR, MFG_PROT_STEP1);
	__builtin_arm_dsb(0xf);
	delay(5);

	if (!spm_power_domain_on(SPM_MFG_CORE0_PWR_CON, STA_MFG_CORE0, true)) {
		SAY("gpu on: timeout waiting for SYS_MFG_CORE0 (sta=0x%08x con=0x%08x)\n",
		    rd32(SPM_PWR_STATUS), rd32(SPM_MFG_CORE0_PWR_CON));
		return;
	}

	wr32(MFG_CG_CLR, MFG_CG_BG3D);
	__builtin_arm_dsb(0xf);
	delay(20);

	if ((rd32(MFG_CG_CON) & MFG_CG_BG3D) != 0u) {
		SAY("gpu on: BG3D remained gated (MFG_CG_CON=0x%08x)\n", rd32(MFG_CG_CON));
		return;
	}
	g_powered = true;
	g_freq_mhz = target;

	uint32_t b = 0, v = 0, n = 0, c = 0;
	uint64_t cid = 0, crev = 0;
	read_bvnc(&b, &v, &n, &c, &cid, &crev);
	uint32_t prod = (b >= 21u) ? rd32(RGX_CR_PRODUCT_ID) : 0u;
	SAY("gpu on: MFGPLL %u MHz, MTCMOS async+mfg+core0 UP, BG3D unmasked (cg=0x%x)\n",
	    mfgpll_read_mhz(), rd32(MFG_CG_CON));
	SAY("gpu on: PowerVR Rogue GE8320 BVNC %u.%u.%u.%u (CORE_ID=0x%016llx REV=0x%016llx PROD=0x%08x)\n",
	    b, v, n, c, (unsigned long long)cid, (unsigned long long)crev, prod);
}

static void
gpu_do_off(char *out, size_t len, size_t *o)
{
	if (!hw_is_powered() && !g_powered) {
		mfg_set_mux(0u, true);
		wr32(MFGPLL_CON0, rd32(MFGPLL_CON0) & ~PLL_EN_BIT);
		wr32(MFGPLL_PWR_CON0, (rd32(MFGPLL_PWR_CON0) | PLL_ISO_EN) & ~PLL_PWR_ON);
		SAY("gpu off: already off (MFGPLL & mfg_sel gated)\n");
		return;
	}

	if ((rd32(SPM_PWR_STATUS) & STA_MFG) != 0u) {
		if ((rd32(SPM_PWR_STATUS) & STA_MFG_CORE0) != 0u) {
			rgx_wr64(RGX_CR_SOFT_RESET, 0xffffffffffffffffULL);
			__builtin_arm_dsb(0xf);
			delay(10);
		}
		g_mips_started = false;
		wr32(MFG_CG_SET, MFG_CG_BG3D);
		__builtin_arm_dsb(0xf);
		delay(5);
	}

	(void)spm_power_domain_off(SPM_MFG_CORE0_PWR_CON, STA_MFG_CORE0, true);

	wr32(INFRA_TOPAXI_PROTECT_SET, MFG_PROT_STEP1);
	__builtin_arm_dsb(0xf);
	(void)poll_mask32(INFRA_TOPAXI_PROTECTSTA1, MFG_PROT_STEP1, MFG_PROT_STEP1, 5000u);

	wr32(INFRA_TOPAXI_PROTECT_SET, MFG_PROT_STEP2);
	__builtin_arm_dsb(0xf);
	(void)poll_mask32(INFRA_TOPAXI_PROTECTSTA1, MFG_PROT_STEP2, MFG_PROT_STEP2, 5000u);

	(void)spm_power_domain_off(SPM_MFG_PWR_CON, STA_MFG, true);
	(void)spm_power_domain_off(SPM_MFG_ASYNC_PWR_CON, STA_MFG_ASYNC, false);

	mfg_set_mux(0u, true);
	wr32(MFGPLL_CON0, rd32(MFGPLL_CON0) & ~PLL_EN_BIT);
	__builtin_arm_dsb(0xf);
	delay(5);
	wr32(MFGPLL_PWR_CON0, (rd32(MFGPLL_PWR_CON0) | PLL_ISO_EN) & ~PLL_PWR_ON);
	g_powered = false;
	SAY("gpu off: BG3D/MTCMOS/MFGPLL down (pwr_sta=0x%08x)\n", rd32(SPM_PWR_STATUS));
}

static void
gpu_do_freq(uint32_t mhz, char *out, size_t len, size_t *o)
{
	uint32_t target = mfg_clamp_mhz(mhz);
	bool was_on = hw_is_powered();
	if (!was_on) {
		g_freq_mhz = target;
		mfg_set_mux(2u, false);
		mfgpll_program(target);
		mfg_set_mux(1u, true);
		SAY("gpu freq: configured %u MHz (MTCMOS currently off; will apply on `gpu on`)\n", target);
		return;
	}
	mfg_set_mux(2u, false);
	mfgpll_program(target);
	mfg_set_mux(1u, false);
	g_freq_mhz = target;
	SAY("gpu freq: MFGPLL switched glitch-free to %u MHz (requested %u MHz)\n", mfgpll_read_mhz(), target);
}

static void
gpu_do_fw(char *out, size_t len, size_t *o)
{
	if (rootvnode == NULLVP) {
		SAY("gpu fw: rootfs not mounted yet\n");
		return;
	}
	vfs_context_t ctx = vfs_context_kernel();
	vnode_t vp = NULLVP;
	const char *picked = G510_GPU_FW_PRIMARY;
	int err = vnode_open(picked, FREAD, 0, 0, &vp, ctx);
	if (err != 0) {
		picked = G510_GPU_FW_FALLBACK;
		err = vnode_open(picked, FREAD, 0, 0, &vp, ctx);
	}
	if (err != 0) {
		SAY("gpu fw: missing (%s / %s, err=%d)\n", G510_GPU_FW_PRIMARY, G510_GPU_FW_FALLBACK, err);
		return;
	}
	off_t sz = 0;
	(void)vnode_size(vp, &sz, ctx);
	if (sz <= 0 || sz > 4 * 1024 * 1024) {
		vnode_close(vp, FREAD, ctx);
		SAY("gpu fw: invalid size %lld for %s\n", (long long)sz, picked);
		return;
	}
	uint32_t fsz = (uint32_t)sz;
	uint8_t *buf = (uint8_t *)kalloc_data(fsz, Z_WAITOK);
	if (buf == NULL) {
		vnode_close(vp, FREAD, ctx);
		SAY("gpu fw: kalloc_data(%u) failed\n", fsz);
		return;
	}
	int resid = 0;
	err = vn_rdwr(UIO_READ, vp, (caddr_t)buf, (int)fsz, 0, UIO_SYSSPACE,
	    IO_NOAUTH | IO_UNIT, vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx));
	vnode_close(vp, FREAD, ctx);
	if (err != 0 || resid != 0) {
		kfree_data(buf, fsz);
		SAY("gpu fw: read error %d resid %d for %s\n", err, resid, picked);
		return;
	}

	if (g_fw_buf != NULL) {
		kfree_data(g_fw_buf, g_fw_size);
	}
	g_fw_buf = buf;
	g_fw_size = fsz;
	snprintf(g_fw_path, sizeof(g_fw_path), "%s", picked);

	uint32_t w0 = 0, w1 = 0, w2 = 0, w3 = 0;
	if (fsz >= 16u) {
		memcpy(&w0, buf + 0, 4);
		memcpy(&w1, buf + 4, 4);
		memcpy(&w2, buf + 8, 4);
		memcpy(&w3, buf + 12, 4);
	}
	SAY("gpu fw: loaded %s (%u bytes) hdr=%08x %08x %08x %08x\n",
	    g_fw_path, g_fw_size, w0, w1, w2, w3);
}

/*
 * Stage 2 (experimental, manual `gpu boot` only): Rogue GE8320 MIPS microAptiv firmware bring-up.
 * rgx.fw (22.87.104.18): ELF + RGX_FW_INFO_HEADER/RGX_FW_LAYOUT_ENTRY table at 0x1b000 (24-byte entries:
 * id, type 1=code 2=data, MIPS base VA, max size, alloc size, alloc offset). Physical bus width 36 bit
 * (stock pvrsrvkm feature table), so the 4-page MIPS page table is handed over by physical address in
 * RGXMIPSFW_BOOT_DATA (no REMAP4). Allocated as one contiguous < 4 GiB region via g510_gpu_dma_alloc.
 */
extern void *g510_gpu_dma_alloc(uint32_t size, uint64_t *pa);   /* MT6631WiFi.cpp */
extern void g510_gpu_dma_flush(uint32_t offset, uint32_t len);

#define RGX_CR_AXI_ACE_LITE_CFG   0x38c0u
#define RGX_CR_MIPS_WRAPPER_CFG   0x0810u
#define RGX_CR_MIPS_REMAP1_CFG1   0x0818u
#define RGX_CR_MIPS_REMAP1_CFG2   0x0820u
#define RGX_CR_MIPS_REMAP2_CFG1   0x0828u
#define RGX_CR_MIPS_REMAP2_CFG2   0x0830u
#define RGX_CR_MIPS_REMAP3_CFG1   0x0838u
#define RGX_CR_MIPS_REMAP3_CFG2   0x0840u
#define RGX_CR_MIPS_REMAP5_CFG1   0x0858u
#define RGX_CR_MIPS_REMAP5_CFG2   0x0860u
#define RGX_CR_MIPS_EXC_STATUS    0x0880u
#define RGX_CR_MIPS_WRAPPER_NMI   0x08c8u
#define RGX_CR_GARTEN_WRAPPER_CFG 0x0b50u
#define RGX_CR_MIPS_IRQ_ENABLE    0x3090u

#define FW_CODE_SIZE   0x18000u
#define FW_DATA_SIZE   0x4000u
#define FW_PT_SIZE     0x4000u
#define FW_PAGE        0x1000u
#define FW_HEAP_VA     0xc0000000u

static uint8_t *g_mem = NULL, *g_code = NULL, *g_data = NULL, *g_bootdata = NULL;
static uint32_t *g_pt = NULL;
static uint64_t g_mem_pa = 0;

static inline uint32_t
le32(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t
page_pa(const void *va)
{
	return g_mem_pa + (uint64_t)((const uint8_t *)va - g_mem);
}

struct fw_layout {
	uint32_t id, type, base, maxsz, allocsz, off;
};

static bool
fw_layout_read(struct fw_layout *ents, uint32_t *n)
{
	if (g_fw_buf == NULL || g_fw_size < 0x1b000u + 32u) {
		return false;
	}
	const uint8_t *h = g_fw_buf + 0x1b000u;
	uint32_t hsz = le32(h + 4), cnt = le32(h + 8), esz = le32(h + 12);
	uint32_t bv = le32(h + 16), bn = le32(h + 20);
	if (le32(h) != 1u || hsz != 32u || esz != 24u || cnt == 0 || cnt > 8u ||
	    bv != 0x00680012u || bn != 0x00160057u || 0x1b000u + hsz + cnt * esz > g_fw_size) {
		return false;
	}
	for (uint32_t i = 0; i < cnt; i++) {
		const uint8_t *e = h + hsz + i * esz;
		ents[i].id = le32(e);
		ents[i].type = le32(e + 4);
		ents[i].base = le32(e + 8);
		ents[i].maxsz = le32(e + 12);
		ents[i].allocsz = le32(e + 16);
		ents[i].off = le32(e + 20);
	}
	*n = cnt;
	return true;
}

/* the byte in our code/data allocations that backs MIPS virtual address va (NULL: not in the layout) */
static uint8_t *
fw_va_to_host(const struct fw_layout *ents, uint32_t n, uint32_t va, uint32_t len)
{
	for (uint32_t i = 0; i < n; i++) {
		if (va >= ents[i].base && (uint64_t)va + len <= (uint64_t)ents[i].base + ents[i].allocsz) {
			uint8_t *reg = ents[i].type == 1u ? g_code : g_data;
			uint32_t rsz = ents[i].type == 1u ? FW_CODE_SIZE : FW_DATA_SIZE;
			uint32_t at = ents[i].off + (va - ents[i].base);
			if ((uint64_t)at + len > rsz) {
				return NULL;
			}
			return reg + at;
		}
	}
	return NULL;
}

static void
gpu_do_boot(char *out, size_t len, size_t *o)
{
	if (!hw_is_powered()) {
		SAY("gpu boot: GPU off (run `gpu on` first)\n");
		return;
	}
	if (g_fw_buf == NULL) {
		gpu_do_fw(out, len, o);
		if (g_fw_buf == NULL) {
			return;
		}
	}
	struct fw_layout ents[8];
	uint32_t n = 0;
	if (!fw_layout_read(ents, &n)) {
		SAY("gpu boot: rgx.fw layout header missing or not BVNC 22.87.104.18\n");
		return;
	}
	const uint8_t *e = g_fw_buf;
	if (g_fw_size < 52u || le32(e) != 0x464c457fu || e[4] != 1u || e[5] != 1u) {
		SAY("gpu boot: rgx.fw is not an ELF32 LE image\n");
		return;
	}
	if (g_mem == NULL) {
		g_mem = (uint8_t *)g510_gpu_dma_alloc(FW_CODE_SIZE + FW_DATA_SIZE + FW_PT_SIZE, &g_mem_pa);
		if (g_mem == NULL || (g_mem_pa & (FW_PAGE - 1u)) != 0) {
			g_mem = NULL;
			SAY("gpu boot: no contiguous firmware memory\n");
			return;
		}
		g_code = g_mem;
		g_data = g_mem + FW_CODE_SIZE;
		g_pt = (uint32_t *)(g_mem + FW_CODE_SIZE + FW_DATA_SIZE);
	}
	/* hold RGX + MIPS in reset while the memory changes under it */
	rgx_wr64(RGX_CR_SOFT_RESET, 0xffffffffffffffffULL);
	__builtin_arm_dsb(0xf);
	delay(10);
	g_mips_started = false;
	bzero(g_code, FW_CODE_SIZE);
	bzero(g_data, FW_DATA_SIZE);
	bzero(g_pt, FW_PT_SIZE);

	uint32_t phoff = le32(e + 28);
	uint32_t phent = (uint32_t)e[42] | ((uint32_t)e[43] << 8);
	uint32_t phnum = (uint32_t)e[44] | ((uint32_t)e[45] << 8);
	uint32_t loaded = 0;
	if (phent < 32u || (uint64_t)phoff + (uint64_t)phent * phnum > g_fw_size) {
		SAY("gpu boot: bad program headers\n");
		return;
	}
	for (uint32_t i = 0; i < phnum; i++) {
		const uint8_t *ph = e + phoff + i * phent;
		if (le32(ph) != 1u) {
			continue;               /* PT_LOAD only */
		}
		uint32_t off = le32(ph + 4), va = le32(ph + 8), fsz = le32(ph + 16), msz = le32(ph + 20);
		if (msz == 0) {
			continue;
		}
		uint8_t *dst = fw_va_to_host(ents, n, va, msz);
		if (dst == NULL || fsz > msz || (uint64_t)off + fsz > g_fw_size) {
			SAY("gpu boot: segment %u (va 0x%08x, %u bytes) outside the layout\n", i, va, msz);
			return;
		}
		memcpy(dst, e + off, fsz);
		loaded++;
	}

	/* page table: 4096 EntryLo PTEs (16 KiB) for 0xc0000000..0xc0ffffff; G=1 on unmapped entries */
	for (uint32_t idx = 0; idx < FW_PT_SIZE / 4u; idx++) {
		g_pt[idx] = 0x00000001u;
	}
	uint32_t ptes = 0;
	for (uint32_t i = 0; i < n; i++) {
		if (ents[i].base < FW_HEAP_VA || ents[i].base >= FW_HEAP_VA + (FW_PT_SIZE / 4u) * FW_PAGE) {
			continue;
		}
		uint32_t flags = (ents[i].type == 1u) ? 0x1fu : 0x17u; /* C=3 (code) / C=2 uncached (data), D|V|G */
		for (uint32_t p = 0; p < ents[i].allocsz; p += FW_PAGE) {
			uint8_t *host = fw_va_to_host(ents, n, ents[i].base + p, FW_PAGE);
			if (host == NULL) {
				break;
			}
			uint64_t pa = page_pa(host);
			uint32_t idx = (ents[i].base + p - FW_HEAP_VA) / FW_PAGE;
			g_pt[idx] = ((uint32_t)(pa >> 6) & 0x3fffffc0u) | flags;
			ptes++;
		}
	}

	uint8_t *bootcode = NULL, *bootdata = NULL, *exccode = NULL, *stack = NULL;
	for (uint32_t i = 0; i < n; i++) {
		uint8_t *h = fw_va_to_host(ents, n, ents[i].base, FW_PAGE);
		switch (ents[i].base) {
		case 0xbfc00000u: bootcode = h; break;
		case 0xbfc01000u: bootdata = h; break;
		case 0x9fc02000u: exccode = h; break;
		case 0xcf600000u: stack = h; break;
		default: break;
		}
	}
	if (bootcode == NULL || bootdata == NULL || exccode == NULL || stack == NULL) {
		SAY("gpu boot: layout lacks boot code/data, exception code or stack\n");
		return;
	}
	g_bootdata = bootdata;
	/* RGXMIPSFW_BOOT_DATA at the start of the bootloader data page (4 PT pages for 4 KiB pages) */
	uint64_t pt_pa = page_pa(g_pt);
	uint64_t *bd = (uint64_t *)bootdata;
	bd[0] = page_pa(stack);                 /* ui64StackPhyAddr (wired TLB 0xcf600000) */
	bd[1] = RGX_BASE;                       /* ui64RegBase */
	bd[2] = pt_pa + 0x0000ULL;              /* aui64PTPhyAddr[0..3] */
	bd[3] = pt_pa + 0x1000ULL;
	bd[4] = pt_pa + 0x2000ULL;
	bd[5] = pt_pa + 0x3000ULL;
	((uint32_t *)bootdata)[12] = 12u;       /* ui32PTLog2PageSize */
	((uint32_t *)bootdata)[13] = 4u;        /* ui32PTNumPages */
	bd[7] = 0;

	uint32_t *pre_data = (uint32_t *)kalloc_data(0x2000u, Z_WAITOK);
	if (pre_data != NULL) {
		memcpy(pre_data, g_data, 0x2000u);
	}

	g510_gpu_dma_flush(0, FW_CODE_SIZE + FW_DATA_SIZE + FW_PT_SIZE);
	__builtin_arm_dsb(0xf);

	uint64_t bc = page_pa(bootcode) & 0xfffffff000ULL;
	uint64_t bdp = page_pa(bootdata) & 0xfffffff000ULL;
	uint64_t ec = page_pa(exccode) & 0xfffffff000ULL;

	/*
	 * Exact RGXStart staged soft-reset & bus/SLC/MIPS sequence from G510 android_a.Image
	 * (BVNC 22.87.104.18, Series8XE):
	 *   1. Disable RGX_CR_SYS_BUS_SECURE (0xa100 = 0) — hardware default is 1, which silently
	 *      drops non-secure writes to SOFT_RESET, MIPS_WRAPPER_CFG, and MIPS_REMAP*.
	 *   2. Series8XE 2-register SOFT_RESET (0x100) + SOFT_RESET2 (0x108) staged release,
	 *      holding only MIPS bit 32 in reset while configuring SLC/BIF/MIPS.
	 *   3. Configure SLC (0x3828/0x3800), AXI_ACE_LITE, BIF_CAT_BASE0, MIPS_WRAPPER_CFG
	 *      (0x1cf80 -> Rogue regs at MIPS 0xcf800000), MIPS_REMAP1/2/3/5, GARTEN_WRAPPER_CFG=0.
	 *   4. Release MIPS reset and verify boot_sync (bootdata+0x104 == 1) & MIPS_DEBUG_STATUS.
	 */
	wr32(RGX_BASE + RGX_CR_SYS_BUS_SECURE, 0u);
	(void)rd32(RGX_BASE + RGX_CR_SYS_BUS_SECURE);

	rgx_wr64(RGX_CR_SOFT_RESET, 0x000001f860000000ULL);
	(void)rgx_rd64(RGX_CR_SOFT_RESET);
	rgx_wr64(RGX_CR_SOFT_RESET, 0x000001f968114800ULL);
	rgx_wr64(RGX_CR_SOFT_RESET2, 0x207ULL);
	(void)rgx_rd64(RGX_CR_SOFT_RESET2);
	rgx_wr64(RGX_CR_SOFT_RESET, 0x000001f960000000ULL);
	rgx_wr64(RGX_CR_SOFT_RESET2, 0ULL);
	(void)rgx_rd64(RGX_CR_SOFT_RESET2);
	rgx_wr64(RGX_CR_SOFT_RESET, 0x0000000100000000ULL); /* hold only MIPS bit 32 */
	(void)rgx_rd64(RGX_CR_SOFT_RESET);

	rgx_wr64(RGX_CR_SLC_CTRL_BYPASS, 0ULL);
	rgx_wr64(RGX_CR_SLC_CTRL_MISC, 0x00200001ULL);
	rgx_wr64(0x0bb8u, 0ULL);                                /* RGX_CR_SLC_CTRL_BYPASS (legacy) */
	wr32(RGX_BASE + 0x0bf8u, 1u);                           /* RGX_CR_BIF_CTRL */
	rgx_wr64(RGX_CR_AXI_ACE_LITE_CFG, 0x000000008882af00ULL);

	/* Force all Rogue clock domains ON (01b per domain) so RGX_CR_TIMER ticks & MIPS executes */
	rgx_wr64(RGX_CR_CLK_CTRL, 0x0015550015155555ULL);
	(void)rgx_rd64(RGX_CR_CLK_CTRL);

	rgx_wr64(RGX_CR_MIPS_WRAPPER_CFG, 0x1cf80ULL);          /* regbank at MIPS 0xcf800000, microMIPS boot */
	rgx_wr64(RGX_CR_MIPS_REMAP1_CFG1, 0x1fc00001ULL);
	rgx_wr64(RGX_CR_MIPS_REMAP1_CFG2, bc | 0xcULL);
	rgx_wr64(RGX_CR_MIPS_REMAP5_CFG1, 0x00000001ULL);
	rgx_wr64(RGX_CR_MIPS_REMAP5_CFG2, bc | 0xcULL);
	rgx_wr64(RGX_CR_MIPS_REMAP2_CFG1, 0x1fc01001ULL);
	rgx_wr64(RGX_CR_MIPS_REMAP2_CFG2, bdp | 0xcULL);
	rgx_wr64(RGX_CR_MIPS_REMAP3_CFG1, 0x1fc02001ULL);
	rgx_wr64(RGX_CR_MIPS_REMAP3_CFG2, ec | 0xcULL);
	rgx_wr64(0x1200u, pt_pa & 0xfffffff000ULL);             /* RGX_CR_BIF_CAT_BASE0 */
	rgx_wr64(0x30f0u, pt_pa & 0xfffffff000ULL);             /* RGX_CR_MIPS_GARTEN_CAT_BASE */
	rgx_wr64(RGX_CR_GARTEN_WRAPPER_CFG, 0ULL);              /* RGXStart 0x571480: GARTEN_IDLE = MIPS */
	wr32(RGX_BASE + RGX_CR_MIPS_WRAPPER_NMI, 0u);
	__builtin_arm_dsb(0xf);
	delay(32);

	uint64_t t0 = rgx_rd64(RGX_CR_TIMER);
	rgx_wr64(RGX_CR_SOFT_RESET, 0ULL);
	(void)rgx_rd64(RGX_CR_SOFT_RESET);
	rgx_wr64(RGX_CR_CLK_CTRL, 0x0015550015155555ULL);
	(void)rgx_rd64(RGX_CR_CLK_CTRL);
	__builtin_arm_dsb(0xf);
	delay(32);
	wr32(RGX_BASE + RGX_CR_MIPS_IRQ_ENABLE, 1u);
	__builtin_arm_dsb(0xf);
	g_mips_started = true;
	delay(50000);

	/* liveness: count modified words in g_data[0..0x2000) and check boot_sync at 0xbfc01104 */
	g510_gpu_dma_flush(FW_CODE_SIZE, FW_DATA_SIZE);
	uint32_t changed_words = 0;
	if (pre_data != NULL) {
		for (uint32_t k = 0; k < 0x2000u / 4u; k++) {
			uint32_t v = le32(g_data + k * 4u);
			if (v != pre_data[k]) {
				changed_words++;
			}
		}
		kfree_data(pre_data, 0x2000u);
	}
	uint32_t boot_sync = le32(bootdata + 0x104u);
	uint32_t dbg_fault = rd32(RGX_BASE + RGX_CR_MIPS_DEBUG_FAULT);
	uint64_t dbg_sta = rgx_rd64(RGX_CR_MIPS_DEBUG_STATUS);
	SAY("gpu boot: %u segments, %u PTEs, code pa 0x%llx data pa 0x%llx pt pa 0x%llx\n", loaded, ptes,
	    (unsigned long long)page_pa(g_code), (unsigned long long)page_pa(g_data), (unsigned long long)page_pa(g_pt));
	SAY("gpu boot: SYS_BUS_SECURE=%u, TIMER 0x%llx -> 0x%llx, CLK_STA=0x%016llx, boot_sync=%u, DBG_FAULT=0x%08x, DBG_STA=0x%016llx, changed_words=%u\n",
	    rd32(RGX_BASE + RGX_CR_SYS_BUS_SECURE),
	    (unsigned long long)t0, (unsigned long long)rgx_rd64(RGX_CR_TIMER),
	    (unsigned long long)rgx_rd64(RGX_CR_CLK_STATUS),
	    boot_sync, dbg_fault, (unsigned long long)dbg_sta, changed_words);
}

static void
gpu_do_status(char *out, size_t len, size_t *o)
{
	uint32_t vcore_dbg = 0;
	uint32_t vcore_mv = 0;
	if (mtk_pwrap_read(PMIC_VCORE_DBG0, &vcore_dbg) == 0) {
		vcore_mv = (518750u + (vcore_dbg & 0x7fu) * 6250u) / 1000u;
	}
	uint32_t cfg1 = rd32(CLK_CFG_1);
	uint32_t spm_sta = rd32(SPM_PWR_STATUS);
	bool on = hw_is_powered();
	uint32_t cg = (spm_sta & STA_MFG) ? rd32(MFG_CG_CON) : 0xffffffffu;

	SAY("gpu (G510 PowerVR Rogue GE8320): power=%s mfgpll=%u MHz mux=%u pdn=%u spm=0x%08x(A=%u M=%u C0=%u) cg=0x%x vcore=%u mV\n",
	    on ? "ON" : "off", mfgpll_read_mhz(), cfg1 & MFG_MUX_MASK, (cfg1 & MFG_PDN_BIT) ? 1u : 0u,
	    spm_sta, (spm_sta & STA_MFG_ASYNC) ? 1u : 0u, (spm_sta & STA_MFG) ? 1u : 0u,
	    (spm_sta & STA_MFG_CORE0) ? 1u : 0u, cg, vcore_mv);
	if (on) {
		uint32_t b = 0, v = 0, n = 0, c = 0;
		uint64_t cid = 0, crev = 0;
		read_bvnc(&b, &v, &n, &c, &cid, &crev);
		SAY("  BVNC %u.%u.%u.%u CORE_ID=0x%016llx REV=0x%016llx CLK_STA=0x%016llx EVT=0x%08x\n",
		    b, v, n, c, (unsigned long long)cid, (unsigned long long)crev,
		    (unsigned long long)rgx_rd64(RGX_CR_CLK_STATUS), rd32(RGX_BASE + RGX_CR_EVENT_STATUS));
		if (g_mips_started && g_bootdata != NULL) {
			g510_gpu_dma_flush(FW_CODE_SIZE, FW_DATA_SIZE);
			uint32_t fault = le32(g_bootdata + 0x104u);
			SAY("  mips=running fault=%u MIPS_EXC=0x%016llx\n",
			    fault, (unsigned long long)rgx_rd64(RGX_CR_MIPS_EXC_STATUS));
		} else {
			SAY("  mips=not booted\n");
		}
	}
	SAY("  fw: %s (%u bytes)\n", g_fw_path, g_fw_size);
}

void
g510_gpu_link(const char *args, char *out, size_t outLen)
{
	size_t pos = 0;
	size_t *o = &pos;
	size_t len = outLen;
	if (len == 0) {
		return;
	}
	out[0] = 0;
	while (*args == ' ') {
		args++;
	}

	lck_mtx_lock(&g510_gpu_lock);
	if (*args == 0 || strncmp(args, "status", 6) == 0) {
		gpu_do_status(out, len, o);
	} else if (strncmp(args, "mfg", 3) == 0) {
		SAY("mfg: MFGPLL CON0=0x%08x CON1=0x%08x PWR=0x%08x (%u MHz)\n",
		    rd32(MFGPLL_CON0), rd32(MFGPLL_CON1), rd32(MFGPLL_PWR_CON0), mfgpll_read_mhz());
		SAY("mfg: CLK_CFG_1=0x%08x INFRA_STA1=0x%08x SPM_STA=0x%08x (2nd=0x%08x)\n",
		    rd32(CLK_CFG_1), rd32(INFRA_TOPAXI_PROTECTSTA1), rd32(SPM_PWR_STATUS), rd32(SPM_PWR_STATUS_2ND));
		SAY("mfg: ASYNC=0x%08x MFG=0x%08x CORE0=0x%08x\n",
		    rd32(SPM_MFG_ASYNC_PWR_CON), rd32(SPM_MFG_PWR_CON), rd32(SPM_MFG_CORE0_PWR_CON));
	} else if (strncmp(args, "on", 2) == 0) {
		gpu_do_on(out, len, o);
	} else if (strncmp(args, "off", 3) == 0) {
		gpu_do_off(out, len, o);
	} else if (strncmp(args, "regs", 4) == 0) {
		if (!hw_is_powered()) {
			SAY("gpu regs: GPU off (run `gpu on` first)\n");
		} else {
			uint32_t b = 0, v = 0, n = 0, c = 0;
			uint64_t cid = 0, crev = 0;
			read_bvnc(&b, &v, &n, &c, &cid, &crev);
			uint32_t prod = (b >= 21u) ? rd32(RGX_CR_PRODUCT_ID) : 0u;
			SAY("rgx: BVNC=%u.%u.%u.%u CORE_ID=0x%016llx CORE_REV=0x%016llx PROD=0x%08x\n",
			    b, v, n, c, (unsigned long long)cid, (unsigned long long)crev, prod);
			SAY("rgx: CLK_CTRL=0x%016llx CLK_STA=0x%016llx TIMER=0x%016llx\n",
			    (unsigned long long)rgx_rd64(RGX_CR_CLK_CTRL),
			    (unsigned long long)rgx_rd64(RGX_CR_CLK_STATUS),
			    (unsigned long long)rgx_rd64(RGX_CR_TIMER));
			SAY("rgx: SOFT_RESET=0x%016llx EVENT_STATUS=0x%08x\n",
			    (unsigned long long)rgx_rd64(RGX_CR_SOFT_RESET),
			    rd32(RGX_BASE + RGX_CR_EVENT_STATUS));
		}
	} else if (strncmp(args, "reset", 5) == 0) {
		if (!hw_is_powered()) {
			SAY("gpu reset: GPU off (run `gpu on` first)\n");
		} else {
			rgx_wr64(RGX_CR_SOFT_RESET, 0xffffffffffffffffULL);
			__builtin_arm_dsb(0xf);
			delay(50);
			rgx_wr64(RGX_CR_SOFT_RESET, 0ULL);
			__builtin_arm_dsb(0xf);
			delay(50);
			uint32_t b = 0, v = 0, n = 0, c = 0;
			read_bvnc(&b, &v, &n, &c, NULL, NULL);
			SAY("gpu reset: pulsed SOFT_RESET -> BVNC=%u.%u.%u.%u CLK_STA=0x%016llx\n",
			    b, v, n, c, (unsigned long long)rgx_rd64(RGX_CR_CLK_STATUS));
		}
	} else if (strncmp(args, "freq", 4) == 0) {
		const char *p = args + 4;
		while (*p == ' ') p++;
		uint32_t mhz = 0;
		while (*p >= '0' && *p <= '9') {
			mhz = mhz * 10u + (uint32_t)(*p - '0');
			p++;
		}
		if (mhz == 0u) {
			SAY("gpu freq: %u MHz (usage: gpu freq <200..680>)\n", mfgpll_read_mhz());
		} else {
			gpu_do_freq(mhz, out, len, o);
		}
	} else if (strncmp(args, "fw", 2) == 0) {
		gpu_do_fw(out, len, o);
	} else if (strncmp(args, "boot", 4) == 0) {
		gpu_do_boot(out, len, o);
	} else {
		SAY("usage: gpu [status | mfg | on | off | regs | reset | freq <200..680> | fw | boot]\n");
	}
	lck_mtx_unlock(&g510_gpu_lock);
}
#endif
