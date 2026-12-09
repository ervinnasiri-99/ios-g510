/*
 * SPDX-License-Identifier: MIT
 * General Mobile GM 21 Plus (G510 / MT6765G): Novatek NT36525B (`NVT-ts`)
 * flashless in-cell TDDI touchscreen driver over MediaTek SPI0 (0x1100a000).
 *
 * Matches ADT node 'touch' ("novatek,nt36525-spi") as a MappleHIDTouch subclass.
 * Hardware (verified from live G510 /proc/interrupts, DTBO, and panel FW v7):
 *   SPI0 = 0x1100a000 (GPIO 29..32 func 1), Mode 0 (CPOL=0, CPHA=0), MSB first
 *   RST  = GPIO 174, INT = GPIO 0 (EINT 0, IRQ_EDGE_FALLING)
 *   Panel = 720x1600, max 10 fingers, 65-byte report at SRAM 0x21c00 (64 B + 2's comp csum)
 *   Host-download firmware: /usr/share/firmware/novatek/NT36525B_BOE_06528_HDp_Koobee_K6511_0x07_TP_20220907.bin
 *
 * Boot-args:
 *   mp_nvt_touch=0   leave the touch controller disabled
 *   mp_touchlog=1    log finger down/up events
 */
#include <pexpert/arm64/board_config.h>

#if defined(MT6765_ANGELICA)
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/IOInterruptEventSource.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <kern/clock.h>
#include <pexpert/pexpert.h>

#include "MappleHIDTouch.h"
#include "../MTKIO.h"

extern "C" int angelica_read_fw_file(const char *path, void *buf, uint32_t max_len, uint32_t *out_len);
extern "C" void g510_nvt_touch_link(char *out, size_t len);
extern "C" void mt6781_cpufreq_ui_activity(void);

/* MT6765 GPIO & TOPCKGEN & INFRACFG */
#define G510_TOPCKGEN_PA        0x10000000ULL
#define G510_INFRACFG_PA        0x10001000ULL
#define G510_GPIO_PA            0x10005000ULL

#define TOPCK_CLK_CFG_UPDATE    0x004
#define TOPCK_CLK_CFG_2_CLR     0x068
#define TOPCK_SPI_SEL_MASK      ((3u << 24) | (1u << 31))
#define TOPCK_SPI_UPD_BIT       (1u << 11)
#define INFRA_SW_CG_1_CLR       0x08c
#define INFRA_CG1_SPI0_BIT      (1u << 1)

#define GPIO_DIR_SET            0x004
#define GPIO_DIR_CLR            0x008
#define GPIO_DOUT_SET           0x104
#define GPIO_DOUT_CLR           0x108
#define GPIO_DIN                0x200
#define GPIO_MODE               0x300

/* MT6765 SPI0 (mediatek,mt6765-spi, enhance_timing) */
#define SPI_CFG0                0x00
#define SPI_CFG1                0x04
#define SPI_TX_DATA             0x10
#define SPI_RX_DATA             0x14
#define SPI_CMD                 0x18
#define SPI_STATUS0             0x1c
#define SPI_STATUS1             0x20
#define SPI_PAD_SEL             0x24
#define SPI_CFG2                0x28

#define SPI_CMD_ACT             (1u << 0)
#define SPI_CMD_RESUME          (1u << 1)
#define SPI_CMD_RST             (1u << 2)
#define SPI_CMD_PAUSE_EN        (1u << 4)
#define SPI_CMD_TXMSBF          (1u << 12)
#define SPI_CMD_RXMSBF          (1u << 13)
#define SPI_STATUS0_FINISH      (1u << 0)
#define SPI_STATUS0_PAUSE       (1u << 1)
#define SPI_STATUS1_IDLE        (1u << 0)
#define SPI_FIFO_MAX            32u
#define SPI_TICKS               3u      /* 26 MHz / 6 = ~4.3 MHz */

/* Novatek NT36525B SRAM & BLD HW-CRC register map (verified from G510 panel FW v7) */
#define NVT_EVENT_BUF_ADDR      0x021c00u
#define NVT_RESET_STATE_ADDR    0x021c60u
#define NVT_HS_SUB_CMD_ADDR     0x021c50u
#define NVT_FW_VER_ADDR         0x021c78u
#define NVT_SWRST_N8_ADDR       0x03f0feu
#define NVT_SPI_RD_FAST_ADDR    0x03f310u
#define NVT_BLD_SPE_PUPS_ADDR   0x03f10du
#define NVT_ILM_DES_ADDR        0x03f128u
#define NVT_DLM_DES_ADDR        0x03f12cu
#define NVT_ILM_LEN_ADDR        0x03f118u
#define NVT_DLM_LEN_ADDR        0x03f130u
#define NVT_G_ILM_CRC_ADDR      0x03f100u
#define NVT_G_DLM_CRC_ADDR      0x03f104u
#define NVT_BLD_CRC_EN_ADDR     0x03f30eu

#define NVT_FW_MAX_BYTES        (160u * 1024u)
#define NVT_MAX_PARTS           32u
#define NVT_MAX_FINGERS         10u
#define NVT_POINT_DATA_LEN      65u     /* 64 payload + 1 two's-complement checksum */
#define NVT_STALE_MS            150
#define NVT_WATCH_MS            1000
#define NVT_MAX_RESENDS         5

struct nvt_part {
	uint32_t bin_addr;
	uint32_t sram_addr;
	uint32_t len_m1;
	uint32_t crc;
};

class NVT36525Touch : public MappleHIDTouch {
	OSDeclareDefaultStructors(NVT36525Touch);

public:
	virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
	virtual void free(void) APPLE_KEXT_OVERRIDE;
	virtual IOWorkLoop *getWorkLoop(void) const APPLE_KEXT_OVERRIDE;
	void diag(char *out, size_t len);

protected:
	virtual OSString *getProduct() APPLE_KEXT_OVERRIDE { return OSString::withCString("NT36525B"); }
	virtual UInt32 getVendorID() APPLE_KEXT_OVERRIDE { return 0x0603; } /* Novatek */
	virtual UInt32 getProductID() APPLE_KEXT_OVERRIDE { return 0x3652; }

private:
	static void interruptOccurred(OSObject *owner, IOInterruptEventSource *src, int count);
	static void timerFired(OSObject *owner, IOTimerEventSource *src);

	inline uint32_t spiRd(uint32_t off) { return *(volatile uint32_t *)(fSPI + off); }
	inline void spiWr(uint32_t off, uint32_t v)
	{
		*(volatile uint32_t *)(fSPI + off) = v;
		__asm__ volatile ("dsb sy" ::: "memory");
	}
	inline uint32_t gpioRd(uint32_t off) { return *(volatile uint32_t *)(fGPIO + off); }
	inline void gpioWr(uint32_t off, uint32_t v)
	{
		*(volatile uint32_t *)(fGPIO + off) = v;
		__asm__ volatile ("dsb sy" ::: "memory");
	}
	inline void pinSet(uint32_t pin, bool high)
	{
		gpioWr((high ? GPIO_DOUT_SET : GPIO_DOUT_CLR) + 0x10 * (pin / 32), 1u << (pin % 32));
	}
	inline uint32_t pinGet(uint32_t pin)
	{
		return (gpioRd(GPIO_DIN + 0x10 * (pin / 32)) >> (pin % 32)) & 1u;
	}
	void pinMode(uint32_t pin, uint32_t func);

	void spiInitHW(void);
	bool spiXfer(const uint8_t *tx, uint8_t *rx, uint32_t len);
	bool nvtSetPage(uint32_t addr);
	bool nvtWriteReg(uint32_t addr, uint8_t val);
	bool nvtWriteBytes(uint32_t addr, const uint8_t *data, uint32_t len);
	bool nvtReadBytes(uint32_t addr, uint8_t *out, uint32_t len);
	bool nvtWriteSram(uint32_t sram_addr, const uint8_t *data, uint32_t len);
	bool nvtSetBldCrc(uint32_t des_reg, uint32_t sram_addr, uint32_t len_reg, uint32_t len_m1,
	    uint32_t crc_reg, uint32_t crc);

	bool loadFirmwareFromDisk(void);
	bool downloadFirmware(void);
	void tryBringUp(const char *why);
	void readReport(void);
	void liftAll(const char *why);
	void watch(void);

	IOWorkLoop             *fWorkLoop;
	IOInterruptEventSource *fInterrupt;
	IOTimerEventSource     *fTimer;
	IOMemoryMap            *fSPIMap;
	IOMemoryMap            *fGPIOMap;
	IOMemoryMap            *fTopCKMap;
	IOMemoryMap            *fInfraMap;
	vm_offset_t             fSPI;
	vm_offset_t             fGPIO;
	vm_offset_t             fTopCK;
	vm_offset_t             fInfra;

	uint8_t                *fFWBuf;
	uint32_t                fFWLen;
	uint32_t                fRST, fINT;
	uint32_t                fPanelW, fPanelH;
	uint32_t                fLog;
	uint8_t                 fFwVer;
	bool                    fHaveFW, fAlive;
	uint32_t                fResends, fIrqs, fReports, fBad, fSpiErrs;
	uint64_t                fLastTry, fLastReportAt;
	uint32_t                fDownMap;
	uint32_t                fLastX[NVT_MAX_FINGERS], fLastY[NVT_MAX_FINGERS];
};

OSDefineMetaClassAndStructors(NVT36525Touch, MappleHIDTouch);

static NVT36525Touch *gNvtTouch;

static uint32_t
nvtDtU32(IOService *provider, const char *key, unsigned int index, uint32_t dflt)
{
	OSData *d = OSDynamicCast(OSData, provider->getProperty(key));
	return (d != NULL && d->getLength() >= 4 * (index + 1)) ?
	       ((const uint32_t *)d->getBytesNoCopy())[index] : dflt;
}

static uint32_t
le32(const uint8_t *p)
{
	return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static IOMemoryMap *
mapPhysPage(uint64_t pa, uint64_t len)
{
	IOMemoryDescriptor *md = IOMemoryDescriptor::withPhysicalAddress(pa, len, kIODirectionInOut);
	if (md == NULL) {
		return NULL;
	}
	IOMemoryMap *m = md->map(kIOMapInhibitCache);
	md->release();
	return m;
}

IOWorkLoop *
NVT36525Touch::getWorkLoop(void) const
{
	return fWorkLoop;
}

void
NVT36525Touch::pinMode(uint32_t pin, uint32_t func)
{
	uint32_t reg = GPIO_MODE + 0x10 * (pin / 8);
	uint32_t shift = (pin % 8) * 4;
	gpioWr(reg, (gpioRd(reg) & ~(0xfu << shift)) | (func << shift));
}

void
NVT36525Touch::spiInitHW(void)
{
	/* Ensure SPI0 source clock (26 MHz XO) & infra clock gate are open */
	if (fTopCK != 0) {
		*(volatile uint32_t *)(fTopCK + TOPCK_CLK_CFG_2_CLR) = TOPCK_SPI_SEL_MASK;
		__asm__ volatile ("dsb sy" ::: "memory");
		*(volatile uint32_t *)(fTopCK + TOPCK_CLK_CFG_UPDATE) = TOPCK_SPI_UPD_BIT;
		__asm__ volatile ("dsb sy" ::: "memory");
		IODelay(5);
	}
	if (fInfra != 0) {
		*(volatile uint32_t *)(fInfra + INFRA_SW_CG_1_CLR) = INFRA_CG1_SPI0_BIT;
		__asm__ volatile ("dsb sy" ::: "memory");
	}
	__asm__ volatile ("dsb sy" ::: "memory");

	/* Ensure GPIO 29..32 are in func 1 (SPI0_MI/CSB/MO/CLK), RST output high, INT input */
	for (uint32_t pin = 29; pin <= 32; pin++) {
		pinMode(pin, 1);
	}
	pinSet(fRST, true);
	gpioWr(GPIO_DIR_SET + 0x10 * (fRST / 32), 1u << (fRST % 32));
	pinMode(fRST, 0);
	gpioWr(GPIO_DIR_CLR + 0x10 * (fINT / 32), 1u << (fINT % 32));
	pinMode(fINT, 0);

	spiWr(SPI_CMD, SPI_CMD_RST);
	spiWr(SPI_CMD, 0);
	spiWr(SPI_CFG2, ((SPI_TICKS - 1u) << 0) | ((SPI_TICKS - 1u) << 16));
	spiWr(SPI_CFG0, ((SPI_TICKS - 1u) << 0) | ((SPI_TICKS - 1u) << 16));
	spiWr(SPI_PAD_SEL, 0);
}

bool
NVT36525Touch::spiXfer(const uint8_t *tx, uint8_t *rx, uint32_t len)
{
	if (len == 0 || len > SPI_FIFO_MAX) {
		return false;
	}
	const uint32_t base_cmd = SPI_CMD_TXMSBF | SPI_CMD_RXMSBF; /* Mode 0: CPOL=0, CPHA=0 */
	const uint32_t words = (len + 3u) / 4u;

	for (int retry = 0; retry < 4; retry++) {
		/* Wait for SPI0 controller idle before programming next transfer */
		for (uint32_t w = 0; w < 5000; w++) {
			if (spiRd(SPI_STATUS1) & SPI_STATUS1_IDLE) {
				break;
			}
			IODelay(1);
		}
		if (retry > 0) {
			spiWr(SPI_CMD, SPI_CMD_RST);
			IODelay(10);
			spiWr(SPI_CMD, 0);
			IODelay(10);
		}
		(void)spiRd(SPI_STATUS0);
		spiWr(SPI_CFG2, ((SPI_TICKS - 1u) << 0) | ((SPI_TICKS - 1u) << 16));
		spiWr(SPI_CFG0, ((SPI_TICKS - 1u) << 0) | ((SPI_TICKS - 1u) << 16));
		spiWr(SPI_PAD_SEL, 0);
		spiWr(SPI_CFG1, ((len - 1u) << 16) | (0u << 8) | ((SPI_TICKS - 1u) << 0));
		spiWr(SPI_CMD, base_cmd);

		for (uint32_t w = 0; w < words; w++) {
			uint32_t v = 0;
			for (uint32_t b = 0; b < 4; b++) {
				uint32_t i = w * 4 + b;
				uint8_t byte = (tx != NULL && i < len) ? tx[i] : 0x00;
				v |= (uint32_t)byte << (8u * b);
			}
			spiWr(SPI_TX_DATA, v);
		}

		spiWr(SPI_CMD, base_cmd | SPI_CMD_ACT);

		bool ok = false;
		for (uint32_t spin = 0; spin < 50000; spin++) {
			if (spiRd(SPI_STATUS0) & SPI_STATUS0_FINISH) {
				ok = true;
				break;
			}
			IODelay(1);
		}
		if (!ok) {
			fSpiErrs++;
			continue;
		}

		for (uint32_t w = 0; w < words; w++) {
			uint32_t v = spiRd(SPI_RX_DATA);
			for (uint32_t b = 0; b < 4; b++) {
				uint32_t i = w * 4 + b;
				if (rx != NULL && i < len) {
					rx[i] = (uint8_t)(v >> (8u * b));
				}
			}
		}
		return true;
	}
	return false;
}

bool
NVT36525Touch::nvtSetPage(uint32_t addr)
{
	uint8_t tx[3] = {
		(uint8_t)(0xFFu | 0x80u),
		(uint8_t)((addr >> 15) & 0xFFu),
		(uint8_t)((addr >> 7) & 0xFFu),
	};
	return spiXfer(tx, NULL, 3);
}

bool
NVT36525Touch::nvtWriteReg(uint32_t addr, uint8_t val)
{
	if (!nvtSetPage(addr)) {
		return false;
	}
	uint8_t tx[2] = { (uint8_t)((addr & 0x7Fu) | 0x80u), val };
	return spiXfer(tx, NULL, 2);
}

bool
NVT36525Touch::nvtWriteBytes(uint32_t addr, const uint8_t *data, uint32_t len)
{
	if (len == 0 || len > 31) {
		return false;
	}
	if (!nvtSetPage(addr)) {
		return false;
	}
	uint8_t tx[32];
	tx[0] = (uint8_t)((addr & 0x7Fu) | 0x80u);
	memcpy(tx + 1, data, len);
	return spiXfer(tx, NULL, len + 1);
}

bool
NVT36525Touch::nvtReadBytes(uint32_t addr, uint8_t *out, uint32_t len)
{
	uint32_t off = 0;
	while (off < len) {
		uint32_t cur = addr + off;
		uint32_t page_rem = 0x80u - (cur & 0x7Fu);
		uint32_t chunk = len - off;
		if (chunk > page_rem) {
			chunk = page_rem;
		}
		if (chunk > 30u) {
			chunk = 30u;
		}
		if (!nvtSetPage(cur)) {
			return false;
		}
		uint8_t tx[32];
		uint8_t rx[32];
		bzero(tx, chunk + 2u);
		tx[0] = (uint8_t)(cur & 0x7Fu); /* bit 7 = 0 for SPI READ */
		if (!spiXfer(tx, rx, chunk + 2u)) {
			return false;
		}
		/* rx[0] = addr phase, rx[1] = 1 dummy byte, rx[2..] = payload */
		memcpy(out + off, rx + 2, chunk);
		off += chunk;
	}
	return true;
}

bool
NVT36525Touch::nvtWriteSram(uint32_t sram_addr, const uint8_t *data, uint32_t len)
{
	uint32_t off = 0;
	while (off < len) {
		uint32_t cur = sram_addr + off;
		uint32_t page_rem = 0x80u - (cur & 0x7Fu);
		uint32_t chunk = len - off;
		if (chunk > page_rem) {
			chunk = page_rem;
		}
		if (chunk > 31u) {
			chunk = 31u;
		}
		if (!nvtWriteBytes(cur, data + off, chunk)) {
			return false;
		}
		off += chunk;
	}
	return true;
}

bool
NVT36525Touch::nvtSetBldCrc(uint32_t des_reg, uint32_t sram_addr, uint32_t len_reg, uint32_t len_m1,
    uint32_t crc_reg, uint32_t crc)
{
	uint8_t b3[3] = { (uint8_t)sram_addr, (uint8_t)(sram_addr >> 8), (uint8_t)(sram_addr >> 16) };
	uint8_t l2[2] = { (uint8_t)len_m1, (uint8_t)(len_m1 >> 8) };
	uint8_t c4[4] = { (uint8_t)crc, (uint8_t)(crc >> 8), (uint8_t)(crc >> 16), (uint8_t)(crc >> 24) };
	return nvtWriteBytes(des_reg, b3, 3) &&
	       nvtWriteBytes(len_reg, l2, 2) &&
	       nvtWriteBytes(crc_reg, c4, 4);
}

bool
NVT36525Touch::loadFirmwareFromDisk(void)
{
	static const char *kPaths[] = {
		"/usr/share/firmware/novatek/NT36525B_BOE_06528_HDp_Koobee_K6511_0x07_TP_20220907.bin",
		"/usr/share/firmware/novatek/novatek_ts_fw.bin",
	};
	for (unsigned i = 0; i < sizeof(kPaths) / sizeof(kPaths[0]); i++) {
		uint32_t sz = 0;
		int err = angelica_read_fw_file(kPaths[i], fFWBuf, NVT_FW_MAX_BYTES, &sz);
		if (err == 0 && sz >= 0x10000) {
			fFWLen = sz;
			fHaveFW = true;
			IOLog("NVT: loaded %s (%u bytes)\n", kPaths[i], sz);
			return true;
		}
	}
	return false;
}

bool
NVT36525Touch::downloadFirmware(void)
{
	if (!fHaveFW || fFWLen < 0x10000) {
		return false;
	}

	/* Locate 4K-aligned end flag "NVT" or "MOD" */
	uint32_t need_size = 0;
	for (uint32_t sz = fFWLen & ~0xFFFu; sz >= 0x1000u; sz -= 0x1000u) {
		const uint8_t *tag = fFWBuf + sz - 3;
		if ((tag[0] == 'N' && tag[1] == 'V' && tag[2] == 'T') ||
		    (tag[0] == 'M' && tag[1] == 'O' && tag[2] == 'D')) {
			need_size = sz;
			break;
		}
	}
	if (need_size < 0x2000u) {
		IOLog("NVT: firmware end flag NVT/MOD not found\n");
		return false;
	}
	uint8_t ver = fFWBuf[need_size - 0x1000u];
	uint8_t ver_bar = fFWBuf[need_size - 0x0FFFu];
	if ((uint8_t)(ver + ver_bar) != 0xFFu) {
		IOLog("NVT: bad FW_VER checksum (0x%02x + 0x%02x)\n", ver, ver_bar);
		return false;
	}

	/* Parse Novatek host-download partition table (ILM, DLM, primary P00.., overlay M00..) */
	uint32_t hdr_end = le32(fFWBuf);
	uint32_t part_base = (hdr_end >= 0x30u) ? ((hdr_end - 0x30u) / 0x10u) : 0u;
	uint8_t ovl_info = fFWBuf[0x28];
	uint32_t m_num = (ovl_info & 0x10u) ? (ovl_info & 0x0Fu) : 0u;
	uint32_t total = 2u + part_base + m_num;
	if (total > NVT_MAX_PARTS) {
		total = NVT_MAX_PARTS;
	}

	struct nvt_part parts[NVT_MAX_PARTS];
	bzero(parts, sizeof(parts));
	uint32_t dlm_bin_addr = le32(fFWBuf + 0x0c);

	for (uint32_t i = 0; i < total; i++) {
		if (i < 2u) {
			parts[i].bin_addr  = le32(fFWBuf + i * 12u + 0u);
			parts[i].sram_addr = le32(fFWBuf + i * 12u + 4u);
			parts[i].len_m1    = le32(fFWBuf + i * 12u + 8u);
			parts[i].crc       = le32(fFWBuf + 0x18u + i * 4u);
		} else if (i < 2u + part_base) {
			uint32_t off = 0x30u + (i - 2u) * 16u;
			parts[i].sram_addr = le32(fFWBuf + off + 0u);
			parts[i].len_m1    = le32(fFWBuf + off + 4u);
			parts[i].bin_addr  = le32(fFWBuf + off + 8u);
			parts[i].crc       = le32(fFWBuf + off + 12u);
		} else {
			uint32_t off = dlm_bin_addr + (i - (2u + part_base)) * 16u;
			if (off + 16u <= fFWLen) {
				parts[i].sram_addr = le32(fFWBuf + off + 0u);
				parts[i].len_m1    = le32(fFWBuf + off + 4u);
				parts[i].bin_addr  = le32(fFWBuf + off + 8u);
				parts[i].crc       = le32(fFWBuf + off + 12u);
			}
		}
	}

	for (int attempt = 0; attempt < 3; attempt++) {
		/* Bootloader reset (0x69 to SWRST_N8_ADDR) + disable SPI fast read */
		if (!nvtWriteReg(NVT_SWRST_N8_ADDR, 0x69u)) {
			IOLog("NVT: attempt %d failed at swrst\n", attempt + 1);
			continue;
		}
		IOSleep(5);
		(void)nvtWriteReg(NVT_SPI_RD_FAST_ADDR, 0x00u);

		bool write_ok = true;
		for (uint32_t i = 0; i < total; i++) {
			if (parts[i].len_m1 == 0) {
				continue;
			}
			uint32_t blen = parts[i].len_m1 + 1u;
			if (parts[i].bin_addr + blen > fFWLen) {
				continue;
			}
			if (!nvtWriteSram(parts[i].sram_addr, fFWBuf + parts[i].bin_addr, blen)) {
				IOLog("NVT: attempt %d failed at sram part %u (0x%x len %u)\n",
				    attempt + 1, i, parts[i].sram_addr, blen);
				write_ok = false;
				break;
			}
		}
		if (!write_ok) {
			continue;
		}
		IOLog("NVT: attempt %d SRAM upload complete, enabling HW BLD CRC\n", attempt + 1);

		/* Configure BLD HW-CRC for ILM (part 0) & DLM (part 1) */
		(void)nvtSetBldCrc(NVT_ILM_DES_ADDR, parts[0].sram_addr, NVT_ILM_LEN_ADDR, parts[0].len_m1,
		    NVT_G_ILM_CRC_ADDR, parts[0].crc);
		(void)nvtSetBldCrc(NVT_DLM_DES_ADDR, parts[1].sram_addr, NVT_DLM_LEN_ADDR, parts[1].len_m1,
		    NVT_G_DLM_CRC_ADDR, parts[1].crc);

		/* Enable BLD CRC (0x3f30e |= 0x80) */
		uint8_t crc_en = 0;
		if (nvtReadBytes(NVT_BLD_CRC_EN_ADDR, &crc_en, 1)) {
			(void)nvtWriteReg(NVT_BLD_CRC_EN_ADDR, (uint8_t)(crc_en | 0x80u));
		}

		/* Clear FW reset state & send boot ready handshake */
		(void)nvtWriteReg(NVT_RESET_STATE_ADDR, 0x00u);
		(void)nvtWriteReg(NVT_HS_SUB_CMD_ADDR, 0xAEu);
		(void)nvtWriteReg(NVT_BLD_SPE_PUPS_ADDR, 0x01u);
		IOSleep(5);

		/* Poll EVENT_BUF_RESET_STATE_ADDR (0x21c60) for >= 0xA0 */
		uint8_t st = 0;
		for (int poll = 0; poll < 50; poll++) {
			if (nvtReadBytes(NVT_RESET_STATE_ADDR, &st, 1) && st >= 0xA0u && st <= 0xA5u) {
				fFwVer = ver;
				fAlive = true;
				IOLog("NVT: firmware booted (ver=0x%02x, state=0x%02x, attempt=%d)\n",
				    ver, st, attempt + 1);
				return true;
			}
			IOSleep(10);
		}
		IOLog("NVT: boot_ready poll failed (state=0x%02x, attempt=%d)\n", st, attempt + 1);
	}
	return false;
}

void
NVT36525Touch::tryBringUp(const char *why)
{
	if (!fHaveFW && !loadFirmwareFromDisk()) {
		return;
	}
	if (fResends >= NVT_MAX_RESENDS) {
		return;
	}
	fResends++;
	fLastTry = mach_absolute_time();
	IOLog("NVT: bring-up (%s, try %u/%u)\n", why, fResends, NVT_MAX_RESENDS);
	if (downloadFirmware()) {
		if (fInterrupt != NULL) {
			fInterrupt->enable();
		}
	}
}

void
NVT36525Touch::liftAll(const char *why)
{
	if (fDownMap == 0) {
		return;
	}
	if (fLog) {
		IOLog("NVT: lift all (%s)\n", why);
	}
	for (uint32_t slot = 0; slot < NVT_MAX_FINGERS; slot++) {
		if (fDownMap & (1u << slot)) {
			touch((int)slot, false, (int)fLastX[slot], (int)fLastY[slot]);
		}
	}
	fDownMap = 0;
}

void
NVT36525Touch::readReport(void)
{
	if (!fAlive) {
		return;
	}
	uint8_t pkt[NVT_POINT_DATA_LEN];
	if (!nvtReadBytes(NVT_EVENT_BUF_ADDR, pkt, NVT_POINT_DATA_LEN)) {
		fBad++;
		return;
	}

	/* Check FW recovery / heartbeat markers (0x77..0x77 = ESD alive, ignore) */
	bool is_hb = true;
	for (int i = 0; i < 6; i++) {
		if (pkt[i] != 0x77u) {
			is_hb = false;
			break;
		}
	}
	if (is_hb) {
		return;
	}

	/* Two's-complement checksum over bytes 0..63 compared against byte 64 */
	uint8_t sum = 0;
	for (int i = 0; i < 64; i++) {
		sum = (uint8_t)(sum + pkt[i]);
	}
	if ((uint8_t)(0u - sum) != pkt[64]) {
		fBad++;
		return;
	}

	uint32_t next_map = 0;
	uint32_t cur_x[NVT_MAX_FINGERS];
	uint32_t cur_y[NVT_MAX_FINGERS];

	for (uint32_t i = 0; i < NVT_MAX_FINGERS; i++) {
		uint32_t off = i * 6u;
		uint8_t b0 = pkt[off];
		uint8_t id = (uint8_t)(b0 >> 3);
		uint8_t st = (uint8_t)(b0 & 0x07u);
		if (id == 0 || id > NVT_MAX_FINGERS || (st != 1u && st != 2u)) {
			continue;
		}
		uint32_t x = ((uint32_t)pkt[off + 1] << 4) | ((uint32_t)pkt[off + 3] >> 4);
		uint32_t y = ((uint32_t)pkt[off + 2] << 4) | ((uint32_t)pkt[off + 3] & 0x0Fu);
		if (x >= fPanelW) {
			x = fPanelW - 1u;
		}
		if (y >= fPanelH) {
			y = fPanelH - 1u;
		}
		uint32_t slot = (uint32_t)(id - 1u);
		next_map |= (1u << slot);
		cur_x[slot] = x;
		cur_y[slot] = y;
	}

	/* Report lifts first, then active contacts via MappleHIDTouch::touch() */
	for (uint32_t slot = 0; slot < NVT_MAX_FINGERS; slot++) {
		bool was = (fDownMap & (1u << slot)) != 0;
		bool now = (next_map & (1u << slot)) != 0;
		if (was && !now) {
			touch((int)slot, false, (int)fLastX[slot], (int)fLastY[slot]);
		} else if (now) {
			fLastX[slot] = cur_x[slot];
			fLastY[slot] = cur_y[slot];
			touch((int)slot, true, (int)cur_x[slot], (int)cur_y[slot]);
		}
	}

	if (next_map != 0 || fDownMap != 0) {
		mt6781_cpufreq_ui_activity();
	}
	if (fLog && next_map != fDownMap) {
		IOLog("NVT: fingers mask 0x%x -> 0x%x\n", fDownMap, next_map);
	}
	fDownMap = next_map;
	fReports++;
	fLastReportAt = mach_absolute_time();
}

void
NVT36525Touch::watch(void)
{
	if (!fAlive) {
		tryBringUp("rootfs-ready");
	} else if (fDownMap != 0) {
		uint64_t ns = 0;
		absolutetime_to_nanoseconds(mach_absolute_time() - fLastReportAt, &ns);
		if (ns > (uint64_t)NVT_STALE_MS * 1000000ULL) {
			liftAll("stale");
		}
	}
	if (fTimer != NULL) {
		fTimer->setTimeoutMS(NVT_WATCH_MS);
	}
}

void
NVT36525Touch::interruptOccurred(OSObject *owner, IOInterruptEventSource *src __unused, int count __unused)
{
	NVT36525Touch *self = OSDynamicCast(NVT36525Touch, owner);
	if (self != NULL) {
		self->fIrqs++;
		self->readReport();
	}
}

void
NVT36525Touch::timerFired(OSObject *owner, IOTimerEventSource *src __unused)
{
	NVT36525Touch *self = OSDynamicCast(NVT36525Touch, owner);
	if (self != NULL) {
		self->watch();
	}
}

bool
NVT36525Touch::start(IOService *provider)
{
	uint32_t en = 1;
	PE_parse_boot_argn("mp_nvt_touch", &en, sizeof(en));
	if (en == 0) {
		IOLog("NVT: disabled by mp_nvt_touch=0\n");
		return false;
	}
	fLog = 0;
	PE_parse_boot_argn("mp_touchlog", &fLog, sizeof(fLog));

	fWorkLoop = IOWorkLoop::workLoop();
	if (fWorkLoop == NULL || !MappleHIDTouch::start(provider)) {
		return false;
	}

	fSPIMap = provider->mapDeviceMemoryWithIndex(0);
	fGPIOMap = mapPhysPage(G510_GPIO_PA, 0x1000);
	fTopCKMap = mapPhysPage(G510_TOPCKGEN_PA, 0x1000);
	fInfraMap = mapPhysPage(G510_INFRACFG_PA, 0x1000);
	if (fSPIMap == NULL || fGPIOMap == NULL) {
		IOLog("NVT: cannot map SPI0/GPIO registers\n");
		return false;
	}
	fSPI = (vm_offset_t)fSPIMap->getVirtualAddress();
	fGPIO = (vm_offset_t)fGPIOMap->getVirtualAddress();
	fTopCK = fTopCKMap ? (vm_offset_t)fTopCKMap->getVirtualAddress() : 0;
	fInfra = fInfraMap ? (vm_offset_t)fInfraMap->getVirtualAddress() : 0;

	fRST = nvtDtU32(provider, "reset-gpios", 0, 174);
	fINT = nvtDtU32(provider, "int-gpio", 0, 0);
	fPanelW = nvtDtU32(provider, "panel-size", 0, 720);
	fPanelH = nvtDtU32(provider, "panel-size", 1, 1600);

	fFWBuf = (uint8_t *)IOMallocData(NVT_FW_MAX_BYTES);
	if (fFWBuf == NULL) {
		IOLog("NVT: cannot allocate firmware buffer\n");
		return false;
	}

	spiInitHW();

	fInterrupt = IOInterruptEventSource::interruptEventSource(this, &NVT36525Touch::interruptOccurred, provider, 0);
	fTimer = IOTimerEventSource::timerEventSource(this, &NVT36525Touch::timerFired);
	if (fInterrupt == NULL || fTimer == NULL ||
	    fWorkLoop->addEventSource(fInterrupt) != kIOReturnSuccess ||
	    fWorkLoop->addEventSource(fTimer) != kIOReturnSuccess) {
		IOLog("NVT: cannot register interrupt/timer\n");
		return false;
	}

	gNvtTouch = this;
	IOLog("NVT: NT36525B SPI0 driver ready (%ux%u, rst=%u, int=%u)\n", fPanelW, fPanelH, fRST, fINT);
	registerService();
	fTimer->setTimeoutMS(1500);
	return true;
}

void
NVT36525Touch::free(void)
{
	if (gNvtTouch == this) {
		gNvtTouch = NULL;
	}
	if (fTimer != NULL) {
		fTimer->cancelTimeout();
		if (fWorkLoop != NULL) {
			fWorkLoop->removeEventSource(fTimer);
		}
	}
	if (fInterrupt != NULL) {
		fInterrupt->disable();
		if (fWorkLoop != NULL) {
			fWorkLoop->removeEventSource(fInterrupt);
		}
	}
	OSSafeReleaseNULL(fTimer);
	OSSafeReleaseNULL(fInterrupt);
	OSSafeReleaseNULL(fSPIMap);
	OSSafeReleaseNULL(fGPIOMap);
	OSSafeReleaseNULL(fTopCKMap);
	OSSafeReleaseNULL(fInfraMap);
	if (fFWBuf != NULL) {
		IOFreeData(fFWBuf, NVT_FW_MAX_BYTES);
		fFWBuf = NULL;
	}
	MappleHIDTouch::free();
	OSSafeReleaseNULL(fWorkLoop);
}

void
NVT36525Touch::diag(char *out, size_t len)
{
	snprintf(out, len,
	    "touch (NT36525B SPI0): INT=%s fw=%s (ver=0x%02x) irqs=%u reports=%u bad=%u spi_errs=%u resends=%u\n",
	    pinGet(fINT) ? "high" : "low",
	    fAlive ? "ready" : (fHaveFW ? "loaded-not-ready" : "missing-file"),
	    fFwVer, fIrqs, fReports, fBad, fSpiErrs, fResends);
}

extern "C" void
g510_nvt_touch_link(char *out, size_t len)
{
	if (gNvtTouch == NULL) {
		snprintf(out, len, "touch: NVT36525Touch not started\n");
		return;
	}
	gNvtTouch->diag(out, len);
}
#endif /* MT6765_ANGELICA */
