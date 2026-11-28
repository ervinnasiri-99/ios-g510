/*
 * SPDX-License-Identifier: MIT
 * MediaTek MT6765G (Helio G35) MSDC0 eMMC 5.1 polled-PIO transport for Open Mapple `bsd/dev/mtk_ufs.c`.
 *
 * Included inside `bsd/dev/mtk_ufs.c` under `#if defined(MT6765_ANGELICA)`.
 * Reuses LK's already-trained MSDC0 controller (`0x11230000`) & 8-bit eMMC bus (RCA=1, TRAN state).
 * All writes are refused unless `mp_ufsrw=1` is explicitly passed AND strictly fenced to
 * `[su.first_block, su.first_block + su.nblocks)`.
 */

#define MSDC_CFG                0x00u
#define MSDC_IOCON              0x04u
#define MSDC_PS                 0x08u
#define MSDC_INT                0x10u
#define MSDC_INTEN              0x0cu
#define MSDC_FIFOCS             0x14u
#define MSDC_TXDATA             0x18u
#define MSDC_RXDATA             0x1cu
#define SDC_CFG                 0x30u
#define SDC_CMD                 0x34u
#define SDC_ARG                 0x38u
#define SDC_STS                 0x3cu
#define SDC_RESP0               0x40u
#define SDC_BLK_NUM             0x50u

#define MSDC_CFG_CKPDN          (1u << 1)
#define MSDC_CFG_PIO            (1u << 3)
#define MSDC_CFG_CKSTB          (1u << 7)
#define MSDC_FIFOCS_CLR         (1u << 31)
#define MSDC_FIFOCS_RXCNT(v)    ((v) & 0xffu)
#define MSDC_FIFOCS_TXCNT(v)    (((v) >> 16) & 0xffu)

#define MSDC_INT_ACMDRDY        (1u << 3)
#define MSDC_INT_ACMDTMO        (1u << 4)
#define MSDC_INT_ACMDCRCERR     (1u << 5)
#define MSDC_INT_CMDRDY         (1u << 8)
#define MSDC_INT_CMDTMO         (1u << 9)
#define MSDC_INT_RSPCRCERR      (1u << 10)
#define MSDC_INT_XFER_COMPL     (1u << 12)
#define MSDC_INT_DATTMO         (1u << 14)
#define MSDC_INT_DATCRCERR      (1u << 15)

#define SDC_STS_SDCBUSY         (1u << 0)
#define SDC_STS_CMDBUSY         (1u << 1)

#define MSDC_CMD_RSPTYP_R1      (1u << 7)
#define MSDC_CMD_DTYPE_SINGLE   (1u << 11)
#define MSDC_CMD_DTYPE_MULTI    (2u << 11)
#define MSDC_CMD_RW_WRITE       (1u << 13)
#define MSDC_CMD_AUTOCMD12      (1u << 28)

#define MSDC_EMMC_RCA           (1u << 16)
#define MSDC_CHUNK_SECTORS      64u /* 32 KiB per CMD18/CMD25 PIO burst */

static int
msdc_wait_bits_clear(uint32_t reg, uint32_t mask, uint32_t timeout_us)
{
	for (uint32_t i = 0; i < timeout_us; i++) {
		if ((ufs_rd(reg) & mask) == 0) {
			return 0;
		}
		delay(1);
	}
	return ETIMEDOUT;
}

static int
msdc_fifo_clear(void)
{
	ufs_wr(MSDC_FIFOCS, ufs_rd(MSDC_FIFOCS) | MSDC_FIFOCS_CLR);
	return msdc_wait_bits_clear(MSDC_FIFOCS, MSDC_FIFOCS_CLR, 100000u);
}

static int
msdc_send_status(uint32_t *resp_out)
{
	if (msdc_wait_bits_clear(SDC_STS, SDC_STS_CMDBUSY, 50000u) != 0) {
		printf("MSDC0: CMD13 busy sts=0x%x\n", ufs_rd(SDC_STS));
		return ETIMEDOUT;
	}
	ufs_wr(MSDC_INT, ufs_rd(MSDC_INT));
	ufs_wr(SDC_ARG, MSDC_EMMC_RCA);
	ufs_wr(SDC_CMD, 13u | MSDC_CMD_RSPTYP_R1);
	for (uint32_t i = 0; i < 50000u; i++) {
		uint32_t st = ufs_rd(MSDC_INT);
		if (st & (MSDC_INT_CMDTMO | MSDC_INT_RSPCRCERR)) {
			ufs_wr(MSDC_INT, st);
			printf("MSDC0: CMD13 err int=0x%x sts=0x%x\n", st, ufs_rd(SDC_STS));
			return EIO;
		}
		if (st & MSDC_INT_CMDRDY) {
			ufs_wr(MSDC_INT, MSDC_INT_CMDRDY);
			if (resp_out) {
				*resp_out = ufs_rd(SDC_RESP0);
			}
			return 0;
		}
		delay(1);
	}
	printf("MSDC0: CMD13 timeout int=0x%x sts=0x%x cfg=0x%x\n",
	    ufs_rd(MSDC_INT), ufs_rd(SDC_STS), ufs_rd(MSDC_CFG));
	return ETIMEDOUT;
}

static int
msdc_wait_tran(void)
{
	for (uint32_t i = 0; i < 5000u; i++) {
		uint32_t resp = 0;
		int err = msdc_send_status(&resp);
		if (err) {
			return err;
		}
		/* Bit 8 = READY_FOR_DATA, bits [12:9] = CURRENT_STATE (4 = TRAN) */
		if ((resp & (1u << 8)) && (((resp >> 9) & 0xfu) == 4u)) {
			return 0;
		}
		delay(100);
	}
	return ETIMEDOUT;
}

static int
ufs_take_over_host(void)
{
	uint32_t cfg = ufs_rd(MSDC_CFG);
	uint32_t ps = ufs_rd(MSDC_PS);
	uint32_t scfg = ufs_rd(SDC_CFG);
	uint32_t sts = ufs_rd(SDC_STS);
	printf("MSDC0: cfg=0x%08x ps=0x%08x sdc_cfg=0x%08x sdc_sts=0x%08x\n",
	    cfg, ps, scfg, sts);

	ufs_wr(MSDC_INTEN, 0);
	/* Ensure eMMC bus clock is un-gated (CKPDN=1) and PIO mode is active, then wait for CKSTB */
	ufs_wr(MSDC_CFG, cfg | MSDC_CFG_CKPDN | MSDC_CFG_PIO);
	for (uint32_t i = 0; i < 50000u; i++) {
		if (ufs_rd(MSDC_CFG) & MSDC_CFG_CKSTB) {
			break;
		}
		delay(1);
	}
	ufs_wr(MSDC_INT, ufs_rd(MSDC_INT));
	if (msdc_fifo_clear() != 0) {
		printf("MSDC0: FIFO clear timeout\n");
		return EIO;
	}
	uint32_t resp = 0;
	int err = msdc_send_status(&resp);
	printf("MSDC0: CMD13 (RCA=1) err=%d resp=0x%08x state=%u cfg_now=0x%08x\n",
	    err, resp, (resp >> 9) & 0xfu, ufs_rd(MSDC_CFG));
	return err;
}

static int
msdc_read_chunk(uint32_t lba, uint32_t count, uint32_t *dst)
{
	if (msdc_wait_bits_clear(SDC_STS, SDC_STS_SDCBUSY | SDC_STS_CMDBUSY, 500000u) != 0) {
		printf("MSDC0: busy before read lba=0x%x\n", lba);
		return ETIMEDOUT;
	}
	ufs_wr(MSDC_CFG, ufs_rd(MSDC_CFG) | MSDC_CFG_PIO);
	if (msdc_fifo_clear() != 0) {
		return EIO;
	}
	ufs_wr(MSDC_INT, ufs_rd(MSDC_INT));
	ufs_wr(SDC_BLK_NUM, count);
	ufs_wr(SDC_ARG, lba);

	uint32_t cmd = (count > 1u)
	    ? (18u | MSDC_CMD_RSPTYP_R1 | MSDC_CMD_DTYPE_MULTI | (UFS_BLOCK << 16) | MSDC_CMD_AUTOCMD12)
	    : (17u | MSDC_CMD_RSPTYP_R1 | MSDC_CMD_DTYPE_SINGLE | (UFS_BLOCK << 16));
	ufs_wr(SDC_CMD, cmd);

	for (uint32_t i = 0; i < 500000u; i++) {
		uint32_t st = ufs_rd(MSDC_INT);
		if (st & (MSDC_INT_CMDTMO | MSDC_INT_RSPCRCERR)) {
			ufs_wr(MSDC_INT, st);
			printf("MSDC0: read cmd err int=0x%x lba=0x%x\n", st, lba);
			return EIO;
		}
		if (st & MSDC_INT_CMDRDY) {
			ufs_wr(MSDC_INT, MSDC_INT_CMDRDY);
			break;
		}
		if (i == 499999u) {
			printf("MSDC0: read cmd timeout lba=0x%x\n", lba);
			return ETIMEDOUT;
		}
		delay(1);
	}

	uint32_t words = count * (UFS_BLOCK / 4u);
	for (uint32_t w = 0; w < words; w++) {
		uint32_t spin = 0;
		while (MSDC_FIFOCS_RXCNT(ufs_rd(MSDC_FIFOCS)) < 4u) {
			uint32_t st = ufs_rd(MSDC_INT);
			if (st & (MSDC_INT_DATTMO | MSDC_INT_DATCRCERR | MSDC_INT_ACMDTMO | MSDC_INT_ACMDCRCERR)) {
				ufs_wr(MSDC_INT, st);
				printf("MSDC0: read data err int=0x%x lba=0x%x w=%u/%u\n", st, lba, w, words);
				return EIO;
			}
			if (++spin > 2000000u) {
				printf("MSDC0: read FIFO timeout lba=0x%x w=%u/%u\n", lba, w, words);
				return ETIMEDOUT;
			}
		}
		dst[w] = ufs_rd(MSDC_RXDATA);
	}

	for (uint32_t i = 0; i < 500000u; i++) {
		uint32_t st = ufs_rd(MSDC_INT);
		if (st & (MSDC_INT_DATTMO | MSDC_INT_DATCRCERR | MSDC_INT_ACMDTMO | MSDC_INT_ACMDCRCERR)) {
			ufs_wr(MSDC_INT, st);
			printf("MSDC0: read compl err int=0x%x lba=0x%x\n", st, lba);
			return EIO;
		}
		if (st & MSDC_INT_XFER_COMPL) {
			ufs_wr(MSDC_INT, st);
			break;
		}
		delay(1);
	}
	return msdc_wait_bits_clear(SDC_STS, SDC_STS_SDCBUSY, 500000u);
}

static int
ufs_read_blocks(uint64_t lba, uint32_t count)
{
	if (lba > UINT32_MAX || count == 0 || count > BOUNCE_SIZE / UFS_BLOCK) {
		return EINVAL;
	}
	uint32_t *dst = (uint32_t *)(su.dma + DMA_BOUNCE);
	for (uint32_t done = 0; done < count;) {
		uint32_t n = MIN(count - done, MSDC_CHUNK_SECTORS);
		int err = msdc_read_chunk((uint32_t)(lba + done), n, dst + done * (UFS_BLOCK / 4u));
		if (err) {
			return err;
		}
		done += n;
	}
	return 0;
}

static int
msdc_write_chunk(uint32_t lba, uint32_t count, const uint32_t *src)
{
	if (msdc_wait_bits_clear(SDC_STS, SDC_STS_SDCBUSY | SDC_STS_CMDBUSY, 500000u) != 0) {
		return ETIMEDOUT;
	}
	ufs_wr(MSDC_CFG, ufs_rd(MSDC_CFG) | MSDC_CFG_PIO);
	if (msdc_fifo_clear() != 0) {
		return EIO;
	}
	ufs_wr(MSDC_INT, ufs_rd(MSDC_INT));
	ufs_wr(SDC_BLK_NUM, count);
	ufs_wr(SDC_ARG, lba);

	uint32_t cmd = (count > 1u)
	    ? (25u | MSDC_CMD_RSPTYP_R1 | MSDC_CMD_DTYPE_MULTI | MSDC_CMD_RW_WRITE | (UFS_BLOCK << 16) | MSDC_CMD_AUTOCMD12)
	    : (24u | MSDC_CMD_RSPTYP_R1 | MSDC_CMD_DTYPE_SINGLE | MSDC_CMD_RW_WRITE | (UFS_BLOCK << 16));
	ufs_wr(SDC_CMD, cmd);

	for (uint32_t i = 0; i < 500000u; i++) {
		uint32_t st = ufs_rd(MSDC_INT);
		if (st & (MSDC_INT_CMDTMO | MSDC_INT_RSPCRCERR)) {
			ufs_wr(MSDC_INT, st);
			return EIO;
		}
		if (st & MSDC_INT_CMDRDY) {
			ufs_wr(MSDC_INT, MSDC_INT_CMDRDY);
			break;
		}
		if (i == 499999u) {
			return ETIMEDOUT;
		}
		delay(1);
	}

	uint32_t words = count * (UFS_BLOCK / 4u);
	for (uint32_t w = 0; w < words; w++) {
		uint32_t spin = 0;
		while (MSDC_FIFOCS_TXCNT(ufs_rd(MSDC_FIFOCS)) > 124u) {
			uint32_t st = ufs_rd(MSDC_INT);
			if (st & (MSDC_INT_DATTMO | MSDC_INT_DATCRCERR | MSDC_INT_ACMDTMO | MSDC_INT_ACMDCRCERR)) {
				ufs_wr(MSDC_INT, st);
				return EIO;
			}
			if (++spin > 2000000u) {
				return ETIMEDOUT;
			}
		}
		ufs_wr(MSDC_TXDATA, src[w]);
	}

	for (uint32_t i = 0; i < 500000u; i++) {
		uint32_t st = ufs_rd(MSDC_INT);
		if (st & (MSDC_INT_DATTMO | MSDC_INT_DATCRCERR | MSDC_INT_ACMDTMO | MSDC_INT_ACMDCRCERR)) {
			ufs_wr(MSDC_INT, st);
			return EIO;
		}
		if (st & MSDC_INT_XFER_COMPL) {
			ufs_wr(MSDC_INT, st);
			break;
		}
		delay(1);
	}
	int err = msdc_wait_bits_clear(SDC_STS, SDC_STS_SDCBUSY, 500000u);
	return err ? err : msdc_wait_tran();
}

static int
ufs_write_blocks(uint64_t lba, uint32_t count)
{
	if (!su.writable || !su.nblocks || count == 0 || count > BOUNCE_SIZE / UFS_BLOCK ||
	    lba < su.first_block || lba - su.first_block >= su.nblocks ||
	    count > su.nblocks - (lba - su.first_block) || lba + count - 1 > UINT32_MAX) {
		printf("MSDC0: refusing write of %u sectors at 0x%llx\n", count, lba);
		return EPERM;
	}
	const uint32_t *src = (const uint32_t *)(su.dma + DMA_BOUNCE);
	for (uint32_t done = 0; done < count;) {
		uint32_t n = MIN(count - done, MSDC_CHUNK_SECTORS);
		int err = msdc_write_chunk((uint32_t)(lba + done), n, src + done * (UFS_BLOCK / 4u));
		if (err) {
			return err;
		}
		done += n;
	}
	return 0;
}

static int
ufs_sync_cache(void)
{
	return msdc_wait_tran();
}
