/*
 * SPDX-License-Identifier: MIT
 * Xiaomi Redmi 9C (angelica / MT6765G, ARMv8.0-A Cortex-A53):
 * EL0 software emulator for ARMv8.1-A LSE atomics (CAS, CASP, SWP, LDADD,
 * LDCLR, LDEOR, LDSET, LDSMAX, LDSMIN, LDUMAX, LDUMIN) and ARMv8.3-A LDAPR.
 *
 * Apple iOS 16.7.16 (d22ap / A11 Bionic ARMv8.2-A) userland & dyld_shared_cache
 * emit ARMv8.1 LSE atomics which trap as ESR_EC_UNCATEGORIZED on Cortex-A53.
 * Emulating them in handle_uncategorized() lets unmodified iOS 16 userland run
 * cleanly on ARMv8.0-A hardware.
 */
#if defined(MT6765_ANGELICA)
#include <kern/locks.h>

static LCK_GRP_DECLARE(angelica_lse_grp, "angelica_lse");
static LCK_MTX_DECLARE(angelica_lse_mtx, &angelica_lse_grp);
uint64_t angelica_lse_count = 0;
uint64_t angelica_last_uabort_pc = 0;
uint64_t angelica_last_uabort_far = 0;
uint64_t angelica_last_uabort_lr = 0;
uint64_t angelica_last_uabort_task = 0;
uint32_t angelica_last_uabort_esr = 0;
uint32_t angelica_last_uabort_insn = 0;
uint32_t angelica_last_postsig_pid = 0;
uint32_t angelica_last_postsig_signum = 0;
static uint32_t angelica_sigill_logged = 0;

static inline uint64_t
angelica_reg_get(arm_saved_state_t *state, unsigned int r)
{
	arm_saved_state64_t *ss = saved_state64(state);
	if (r < 29u) {
		return ss->x[r];
	}
	if (r == 29u) {
		return ss->fp;
	}
	if (r == 30u) {
		return ss->lr;
	}
	return 0ULL;
}

static inline uint64_t
angelica_base_get(arm_saved_state_t *state, unsigned int rn)
{
	return (rn == 31u) ? saved_state64(state)->sp : angelica_reg_get(state, rn);
}

static inline void
angelica_reg_set(arm_saved_state_t *state, unsigned int rt, uint64_t val)
{
	arm_saved_state64_t *ss = saved_state64(state);
	if (rt < 29u) {
		ss->x[rt] = val;
	} else if (rt == 29u) {
		ss->fp = val;
	} else if (rt == 30u) {
		ss->lr = val;
	}
}

static inline uint64_t
angelica_mask_for_bytes(unsigned int bytes)
{
	switch (bytes) {
	case 1: return 0xffULL;
	case 2: return 0xffffULL;
	case 4: return 0xffffffffULL;
	default: return ~0ULL;
	}
}

static inline int64_t
angelica_sext(uint64_t v, unsigned int bytes)
{
	switch (bytes) {
	case 1: return (int64_t)(int8_t)v;
	case 2: return (int64_t)(int16_t)v;
	case 4: return (int64_t)(int32_t)v;
	default: return (int64_t)v;
	}
}

static boolean_t
angelica_emulate_el0_insn(arm_saved_state_t *state, uint32_t insn)
{
	if (!PSR64_IS_USER64(get_saved_state_cpsr(state))) {
		return FALSE;
	}

	unsigned int rt = insn & 0x1fu;
	unsigned int rn = (insn >> 5) & 0x1fu;
	unsigned int rs = (insn >> 16) & 0x1fu;
	/*
	 * Strip ARM64 Top-Byte-Ignore (TBI0, bits [63:56]): hardware EL0 loads/atomics
	 * ignore bits [63:56] under TCR_TBI0_TOPBYTE_IGNORED, whereas XNU's copyin()/copyout()
	 * copy_validate() compares user_addr against vm_map_max() without masking TBI.
	 */
	uint64_t addr = angelica_base_get(state, rn) & 0x00ffffffffffffffULL;

	/* 1. ARMv8.3 LDAPR / LDAPRH / LDAPRB: size[31:30] 111000 101 11111 110000 Rn Rt */
	if ((insn & 0x3ffffc00u) == 0x38bfc000u) {
		unsigned int bytes = 1u << ((insn >> 30) & 3u);
		uint64_t val = 0;
		if (copyin((user_addr_t)addr, &val, bytes) != 0) {
			return FALSE;
		}
		__asm__ volatile ("dmb ishld" ::: "memory");
		angelica_reg_set(state, rt, val & angelica_mask_for_bytes(bytes));
		goto done;
	}

	/* 2. ARMv8.1 CAS / CASA / CASL / CASAL: size[31:30] 0010001 L 1 Rs o0 11111 Rn Rt */
	if ((insn & 0x3fa07c00u) == 0x08a07c00u) {
		unsigned int bytes = 1u << ((insn >> 30) & 3u);
		uint64_t mask = angelica_mask_for_bytes(bytes);
		uint64_t cmp = angelica_reg_get(state, rs) & mask;
		uint64_t rep = angelica_reg_get(state, rt) & mask;
		uint64_t old = 0;

		lck_mtx_lock(&angelica_lse_mtx);
		int err = copyin((user_addr_t)addr, &old, bytes);
		if (err == 0) {
			old &= mask;
			if (old == cmp) {
				err = copyout(&rep, (user_addr_t)addr, bytes);
			}
		}
		lck_mtx_unlock(&angelica_lse_mtx);
		if (err != 0) {
			return FALSE;
		}
		angelica_reg_set(state, rs, old);
		goto done;
	}

	/* 3. ARMv8.1 CASP / CASPA / CASPL / CASPAL: 0 sz[30] 0010000 L 1 Rs o0 11111 Rn Rt */
	if ((insn & 0xbfa07c00u) == 0x08207c00u) {
		boolean_t is64 = ((insn >> 30) & 1u) != 0;
		if ((rs & 1u) != 0 || (rt & 1u) != 0) {
			return FALSE;
		}
		if (is64) {
			uint64_t old[2] = { 0, 0 };
			uint64_t cmp[2] = { angelica_reg_get(state, rs), angelica_reg_get(state, rs + 1u) };
			uint64_t rep[2] = { angelica_reg_get(state, rt), angelica_reg_get(state, rt + 1u) };
			lck_mtx_lock(&angelica_lse_mtx);
			int err = copyin((user_addr_t)addr, old, 16);
			if (err == 0 && old[0] == cmp[0] && old[1] == cmp[1]) {
				err = copyout(rep, (user_addr_t)addr, 16);
			}
			lck_mtx_unlock(&angelica_lse_mtx);
			if (err != 0) {
				return FALSE;
			}
			angelica_reg_set(state, rs, old[0]);
			angelica_reg_set(state, rs + 1u, old[1]);
		} else {
			uint32_t old[2] = { 0, 0 };
			uint32_t cmp[2] = { (uint32_t)angelica_reg_get(state, rs), (uint32_t)angelica_reg_get(state, rs + 1u) };
			uint32_t rep[2] = { (uint32_t)angelica_reg_get(state, rt), (uint32_t)angelica_reg_get(state, rt + 1u) };
			lck_mtx_lock(&angelica_lse_mtx);
			int err = copyin((user_addr_t)addr, old, 8);
			if (err == 0 && old[0] == cmp[0] && old[1] == cmp[1]) {
				err = copyout(rep, (user_addr_t)addr, 8);
			}
			lck_mtx_unlock(&angelica_lse_mtx);
			if (err != 0) {
				return FALSE;
			}
			angelica_reg_set(state, rs, old[0]);
			angelica_reg_set(state, rs + 1u, old[1]);
		}
		goto done;
	}

	/* 4. ARMv8.1 SWP / SWPA / SWPL / SWPAL: size[31:30] 111000 A R 1 Rs 1 000 00 Rn Rt */
	if ((insn & 0x3f20fc00u) == 0x38208000u) {
		unsigned int bytes = 1u << ((insn >> 30) & 3u);
		uint64_t mask = angelica_mask_for_bytes(bytes);
		uint64_t src = angelica_reg_get(state, rs) & mask;
		uint64_t old = 0;

		lck_mtx_lock(&angelica_lse_mtx);
		int err = copyin((user_addr_t)addr, &old, bytes);
		if (err == 0) {
			err = copyout(&src, (user_addr_t)addr, bytes);
		}
		lck_mtx_unlock(&angelica_lse_mtx);
		if (err != 0) {
			return FALSE;
		}
		angelica_reg_set(state, rt, old & mask);
		goto done;
	}

	/* 5. ARMv8.1 LDADD / LDCLR / LDEOR / LDSET / LDSMAX / LDSMIN / LDUMAX / LDUMIN (+ ST* aliases) */
	if ((insn & 0x3f208c00u) == 0x38200000u) {
		unsigned int bytes = 1u << ((insn >> 30) & 3u);
		unsigned int opc = (insn >> 12) & 7u;
		uint64_t mask = angelica_mask_for_bytes(bytes);
		uint64_t src = angelica_reg_get(state, rs) & mask;
		uint64_t old = 0, res = 0;

		lck_mtx_lock(&angelica_lse_mtx);
		int err = copyin((user_addr_t)addr, &old, bytes);
		if (err == 0) {
			old &= mask;
			switch (opc) {
			case 0: res = (old + src) & mask; break;                                                /* LDADD */
			case 1: res = (old & ~src) & mask; break;                                               /* LDCLR */
			case 2: res = (old ^ src) & mask; break;                                                /* LDEOR */
			case 3: res = (old | src) & mask; break;                                                /* LDSET */
			case 4: res = (angelica_sext(old, bytes) > angelica_sext(src, bytes)) ? old : src; break; /* LDSMAX */
			case 5: res = (angelica_sext(old, bytes) < angelica_sext(src, bytes)) ? old : src; break; /* LDSMIN */
			case 6: res = (old > src) ? old : src; break;                                           /* LDUMAX */
			case 7: res = (old < src) ? old : src; break;                                           /* LDUMIN */
			}
			err = copyout(&res, (user_addr_t)addr, bytes);
		}
		lck_mtx_unlock(&angelica_lse_mtx);
		if (err != 0) {
			return FALSE;
		}
		angelica_reg_set(state, rt, old);
		goto done;
	}

	angelica_last_uabort_pc = get_saved_state_pc(state);
	angelica_last_uabort_far = 0;
	angelica_last_uabort_lr = saved_state64(state)->lr;
	angelica_last_uabort_esr = 0;
	angelica_last_uabort_insn = insn;
	if (angelica_sigill_logged < 24u) {
		angelica_sigill_logged++;
		printf("ANGELICA EL0 SIGILL: pc=0x%llx insn=0x%08x\n",
		    (unsigned long long)angelica_last_uabort_pc, insn);
	}
	return FALSE;

done:
	if (angelica_lse_count == 0) {
		printf("ANGELICA EL0 LSE EMU: active (first pc=0x%llx insn=0x%08x)\n",
		    (unsigned long long)get_saved_state_pc(state), insn);
	}
	angelica_lse_count++;
	saved_state64(state)->pc += 4ULL;
	return TRUE;
}
#endif /* MT6765_ANGELICA */
