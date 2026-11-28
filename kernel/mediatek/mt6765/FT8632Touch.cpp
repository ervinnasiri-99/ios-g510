/*
 * SPDX-License-Identifier: MIT
 * Xiaomi Redmi 9C (angelica / MT6765G): FocalTech FT8006S (0x8632 AA / 0x8642 AB)
 * flashless TDDI touchscreen driver over bit-banged SPI3 GPIO.
 *
 * Matches ADT node 'touch' ("focaltech,ft8006s") as a MappleHIDTouch subclass.
 * Hardware pins (verified from live Redmi 9C device tree & pinctrl-mtk-mt6765.h):
 *   MOSI = GPIO 23, MISO = GPIO 21, CLK = GPIO 24, CS = GPIO 22
 *   RST  = GPIO 174, INT = GPIO 0 (EINT 13, edge-falling)
 *   Panel = 720x1600
 *
 * Boot-args:
 *   mp_fts_touch=0  leave the touch controller disabled
 *   mp_touchlog=1   log finger down/up events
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

#define GPIO_DIR_SET            0x004
#define GPIO_DIR_CLR            0x008
#define GPIO_DOUT_SET           0x104
#define GPIO_DOUT_CLR           0x108
#define GPIO_DIN                0x200
#define GPIO_MODE               0x300

#define FTS_SPI_WRITE_CMD       0x00
#define FTS_SPI_READ_CMD        0xA0    /* 0x80 | DATA_CRC_EN (0x20) */
#define FTS_SPI_DUMMY_BYTES     3
#define FTS_SPI_RETRIES         3
#define FTS_CS_HIGH_US          150

#define FTS_CMD_START1          0x55
#define FTS_CMD_READ_ID         0x90
#define FTS_CMD_SET_PRAM_ADDR   0xAD
#define FTS_CMD_WRITE_PRAM      0xAE
#define FTS_CMD_START_APP       0x08
#define FTS_CMD_ECC_CALC        0xCC
#define FTS_CMD_ECC_READ        0xCD
#define FTS_CMD_ECC_FINISH      0xCE
#define FTS_ECC_OK_VAL          0xA5
#define FTS_AL2_FCS_COEF        0x8408u

#define FTS_REG_CHIP_ID         0xA3
#define FTS_REG_FW_VER          0xA6

#define FTS_APP_INFO_OFF        0x100
#define FTS_FW_MAX_BYTES        (128u * 1024u)
#define FTS_PRAM_CHUNK          2048u
#define FTS_SPI_BUF_CAP         (FTS_PRAM_CHUNK + 32u)

#define FTS_MAX_FINGERS         10
#define FTS_ONE_TCH_LEN         6
#define FTS_TOUCH_DATA_LEN      (3 + FTS_MAX_FINGERS * FTS_ONE_TCH_LEN)

#define FTS_STALE_MS            150
#define FTS_WATCH_MS            1000
#define FTS_RELOAD_GAP_MS       2000
#define FTS_MAX_RESENDS         5

class FT8632Touch : public MappleHIDTouch {
	OSDeclareDefaultStructors(FT8632Touch);

public:
	virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
	virtual void free(void) APPLE_KEXT_OVERRIDE;
	virtual IOWorkLoop *getWorkLoop(void) const APPLE_KEXT_OVERRIDE;

protected:
	virtual OSString *getProduct() APPLE_KEXT_OVERRIDE { return OSString::withCString("FT8006S"); }
	virtual UInt32 getVendorID() APPLE_KEXT_OVERRIDE { return 0x2808; } /* FocalTech */
	virtual UInt32 getProductID() APPLE_KEXT_OVERRIDE { return 0x8632; }

private:
	static void interruptOccurred(OSObject *owner, IOInterruptEventSource *src, int count);
	static void timerFired(OSObject *owner, IOTimerEventSource *src);

	inline uint32_t rd(uint32_t off) { return *(volatile uint32_t *)(fGPIO + off); }
	inline void wr(uint32_t off, uint32_t v)
	{
		*(volatile uint32_t *)(fGPIO + off) = v;
		__asm__ volatile ("dsb sy" ::: "memory");
	}
	inline void pinSet(uint32_t pin, bool high)
	{
		wr((high ? GPIO_DOUT_SET : GPIO_DOUT_CLR) + 0x10 * (pin / 32), 1u << (pin % 32));
	}
	inline uint32_t pinGet(uint32_t pin)
	{
		return (rd(GPIO_DIN + 0x10 * (pin / 32)) >> (pin % 32)) & 1;
	}
	void pinMode(uint32_t pin, uint32_t func);
	void pinsInit(void);
	void resetPulse(void);

	void spiRaw(const uint8_t *tx, uint8_t *rx, uint32_t len);
	static uint16_t crcKermit(const uint8_t *data, uint32_t len);
	static uint16_t calcHostECC(const uint8_t *data, uint32_t len);
	bool ftsWrite(const uint8_t *buf, uint32_t len);
	bool ftsRead(uint8_t addr, uint8_t *data, uint32_t datalen);

	bool enterBoot(uint8_t *idh, uint8_t *idl);
	bool loadFirmwareFromDisk(void);
	bool downloadPRAM(void);
	void tryBringUp(const char *why);

	void readReport(void);
	void liftAll(const char *why);
	void watch(void);

	IOWorkLoop             *fWorkLoop;
	IOInterruptEventSource *fInterrupt;
	IOTimerEventSource     *fTimer;
	IOMemoryMap            *fGPIOMap;
	vm_offset_t             fGPIO;

	uint8_t                *fTxBuf;
	uint8_t                *fRxBuf;
	uint8_t                *fFWBuf;
	uint32_t                fFWLen;

	uint32_t                fMO, fMI, fCLK, fCS, fRST, fINT;
	uint32_t                fPanelW, fPanelH;
	uint32_t                fLog;

	uint8_t                 fRomIdH, fRomIdL;
	bool                    fHaveFW, fAlive;
	uint32_t                fResends, fIrqs, fReports, fErrors;
	uint64_t                fLastTry, fReloadGap;
	uint32_t                fDownMap;
	uint32_t                fLastX[FTS_MAX_FINGERS], fLastY[FTS_MAX_FINGERS];
};

OSDefineMetaClassAndStructors(FT8632Touch, MappleHIDTouch);

static uint32_t
ftsDtU32(IOService *provider, const char *key, unsigned int index, uint32_t dflt)
{
	OSData *d = OSDynamicCast(OSData, provider->getProperty(key));
	return (d != NULL && d->getLength() >= 4 * (index + 1)) ?
	       ((const uint32_t *)d->getBytesNoCopy())[index] : dflt;
}

IOWorkLoop *
FT8632Touch::getWorkLoop(void) const
{
	return fWorkLoop;
}

void
FT8632Touch::pinMode(uint32_t pin, uint32_t func)
{
	uint32_t reg = GPIO_MODE + 0x10 * (pin / 8);
	uint32_t shift = (pin % 8) * 4;
	wr(reg, (rd(reg) & ~(0xfu << shift)) | (func << shift));
}

void
FT8632Touch::pinsInit(void)
{
	pinSet(fCS, true);
	pinSet(fCLK, false);
	pinSet(fMO, false);
	pinSet(fRST, true);
	wr(GPIO_DIR_SET + 0x10 * (fCS / 32), 1u << (fCS % 32));
	wr(GPIO_DIR_SET + 0x10 * (fCLK / 32), 1u << (fCLK % 32));
	wr(GPIO_DIR_SET + 0x10 * (fMO / 32), 1u << (fMO % 32));
	wr(GPIO_DIR_SET + 0x10 * (fRST / 32), 1u << (fRST % 32));
	wr(GPIO_DIR_CLR + 0x10 * (fMI / 32), 1u << (fMI % 32));
	pinMode(fCS, 0);
	pinMode(fCLK, 0);
	pinMode(fMO, 0);
	pinMode(fMI, 0);
	pinMode(fRST, 0);
}

void
FT8632Touch::resetPulse(void)
{
	pinSet(fRST, false);
	IOSleep(5);
	pinSet(fRST, true);
	IOSleep(12);
}

void
FT8632Touch::spiRaw(const uint8_t *tx, uint8_t *rx, uint32_t len)
{
	pinSet(fCS, false);
	(void)pinGet(fMI);
	for (uint32_t i = 0; i < len; i++) {
		uint8_t out = tx[i];
		uint8_t in = 0;
		for (int bit = 7; bit >= 0; bit--) {
			pinSet(fMO, (out >> bit) & 1);
			pinSet(fCLK, true);
			in = (uint8_t)((in << 1) | pinGet(fMI));
			pinSet(fCLK, false);
			(void)pinGet(fMI);
		}
		if (rx != NULL) {
			rx[i] = in;
		}
	}
	pinSet(fCS, true);
	IODelay(FTS_CS_HIGH_US);
}

uint16_t
FT8632Touch::crcKermit(const uint8_t *data, uint32_t len)
{
	uint16_t crc = 0xFFFF;
	for (uint32_t i = 0; i < len; i++) {
		crc ^= data[i];
		for (int j = 0; j < 8; j++) {
			if (crc & 0x01) {
				crc = (uint16_t)((crc >> 1) ^ 0x8408);
			} else {
				crc >>= 1;
			}
		}
	}
	return crc;
}

uint16_t
FT8632Touch::calcHostECC(const uint8_t *data, uint32_t len)
{
	uint16_t ecc = 0;
	for (uint32_t i = 0; i + 1 < len; i += 2) {
		ecc ^= (uint16_t)(((uint16_t)data[i] << 8) | data[i + 1]);
		for (int j = 0; j < 16; j++) {
			if (ecc & 0x01) {
				ecc = (uint16_t)((ecc >> 1) ^ FTS_AL2_FCS_COEF);
			} else {
				ecc >>= 1;
			}
		}
	}
	return ecc;
}

bool
FT8632Touch::ftsWrite(const uint8_t *buf, uint32_t len)
{
	if (buf == NULL || len == 0) {
		return false;
	}
	uint32_t datalen = len - 1;
	uint32_t txlen = 4 + (datalen > 0 ? FTS_SPI_DUMMY_BYTES + datalen : 0);
	if (txlen > FTS_SPI_BUF_CAP) {
		return false;
	}

	bzero(fTxBuf, txlen);
	fTxBuf[0] = buf[0];
	fTxBuf[1] = FTS_SPI_WRITE_CMD;
	fTxBuf[2] = (uint8_t)((datalen >> 8) & 0xFF);
	fTxBuf[3] = (uint8_t)(datalen & 0xFF);
	if (datalen > 0) {
		bcopy(&buf[1], &fTxBuf[4 + FTS_SPI_DUMMY_BYTES], datalen);
	}

	for (int attempt = 0; attempt < FTS_SPI_RETRIES; attempt++) {
		spiRaw(fTxBuf, fRxBuf, txlen);
		if ((fRxBuf[3] & 0xA0) == 0) {
			return true;
		}
	}
	return false;
}

bool
FT8632Touch::ftsRead(uint8_t addr, uint8_t *data, uint32_t datalen)
{
	if (data == NULL || datalen == 0) {
		return false;
	}
	uint32_t dp = 4 + FTS_SPI_DUMMY_BYTES;
	uint32_t txlen = dp + datalen + 2;
	if (txlen > FTS_SPI_BUF_CAP) {
		return false;
	}

	bzero(fTxBuf, txlen);
	fTxBuf[0] = addr;
	fTxBuf[1] = FTS_SPI_READ_CMD;
	fTxBuf[2] = (uint8_t)((datalen >> 8) & 0xFF);
	fTxBuf[3] = (uint8_t)(datalen & 0xFF);

	for (int attempt = 0; attempt < FTS_SPI_RETRIES; attempt++) {
		spiRaw(fTxBuf, fRxBuf, txlen);
		if ((fRxBuf[3] & 0xA0) == 0) {
			uint16_t gotCrc = (uint16_t)(((uint16_t)fRxBuf[dp + datalen + 1] << 8) | fRxBuf[dp + datalen]);
			uint16_t expCrc = crcKermit(&fRxBuf[dp], datalen);
			if (gotCrc == expCrc) {
				bcopy(&fRxBuf[dp], data, datalen);
				return true;
			}
		}
	}
	return false;
}

bool
FT8632Touch::enterBoot(uint8_t *idh, uint8_t *idl)
{
	uint8_t cmd = FTS_CMD_START1;
	uint8_t id[2] = { 0, 0 };

	for (int tries = 0; tries < 5; tries++) {
		resetPulse();
		for (int j = 0; j < 3; j++) {
			if (!ftsWrite(&cmd, 1)) {
				continue;
			}
			IOSleep(12);
			if (ftsRead(FTS_CMD_READ_ID, id, 2)) {
				if (id[0] == 0x86 && (id[1] == 0x32 || id[1] == 0x42)) {
					if (idh) {
						*idh = id[0];
					}
					if (idl) {
						*idl = id[1];
					}
					return true;
				}
			}
		}
	}
	return false;
}

bool
FT8632Touch::loadFirmwareFromDisk(void)
{
	if (fHaveFW) {
		return true;
	}
	if (fFWBuf == NULL) {
		return false;
	}

	const char *primary = (fRomIdL == 0x42) ?
	    "/usr/standalone/firmware/focaltech_ab_ts_fw_helitai.bin" :
	    "/usr/standalone/firmware/focaltech_aa_ts_fw_helitai.bin";
	const char *fallback = (fRomIdL == 0x42) ?
	    "/usr/standalone/firmware/focaltech_aa_ts_fw_helitai.bin" :
	    "/usr/standalone/firmware/focaltech_ab_ts_fw_helitai.bin";

	uint32_t got = 0;
	const char *used = primary;
	int err = angelica_read_fw_file(primary, fFWBuf, FTS_FW_MAX_BYTES, &got);
	if (err != 0) {
		used = fallback;
		err = angelica_read_fw_file(fallback, fFWBuf, FTS_FW_MAX_BYTES, &got);
	}
	if (err != 0 || got < 0x120) {
		return false;
	}

	fFWLen = got;
	fHaveFW = true;
	IOLog("FT8632: loaded firmware %s (%u bytes)\n", used, fFWLen);
	return true;
}

bool
FT8632Touch::downloadPRAM(void)
{
	if (!fHaveFW || fFWLen < 0x120) {
		return false;
	}

	uint16_t codeLen = (uint16_t)(((uint16_t)fFWBuf[FTS_APP_INFO_OFF + 0] << 8) | fFWBuf[FTS_APP_INFO_OFF + 1]);
	uint16_t codeLenN = (uint16_t)(((uint16_t)fFWBuf[FTS_APP_INFO_OFF + 2] << 8) | fFWBuf[FTS_APP_INFO_OFF + 3]);
	if ((uint16_t)(codeLen + codeLenN) != 0xFFFF || codeLen == 0 || codeLen > fFWLen) {
		IOLog("FT8632: invalid PRAM header len=0x%04x len_n=0x%04x (file=%u)\n", codeLen, codeLenN, fFWLen);
		return false;
	}

	uint8_t idh = 0, idl = 0;
	if (!enterBoot(&idh, &idl)) {
		IOLog("FT8632: enterBoot failed\n");
		return false;
	}
	fRomIdH = idh;
	fRomIdL = idl;

	/* Write PRAM starting at 0x000000 in FTS_PRAM_CHUNK chunks */
	uint8_t pkt[1 + FTS_PRAM_CHUNK];
	for (uint32_t off = 0; off < codeLen; off += FTS_PRAM_CHUNK) {
		uint32_t n = (codeLen - off < FTS_PRAM_CHUNK) ? (codeLen - off) : FTS_PRAM_CHUNK;
		uint8_t setAddr[4] = {
			FTS_CMD_SET_PRAM_ADDR,
			(uint8_t)((off >> 16) & 0xFF),
			(uint8_t)((off >> 8) & 0xFF),
			(uint8_t)(off & 0xFF),
		};
		if (!ftsWrite(setAddr, sizeof(setAddr))) {
			IOLog("FT8632: set PRAM addr 0x%x failed\n", off);
			return false;
		}
		pkt[0] = FTS_CMD_WRITE_PRAM;
		bcopy(&fFWBuf[off], &pkt[1], n);
		if (!ftsWrite(pkt, 1 + n)) {
			IOLog("FT8632: write PRAM off 0x%x len %u failed\n", off, n);
			return false;
		}
	}

	/* Verify PRAM ECC */
	uint16_t hostEcc = calcHostECC(fFWBuf, codeLen);
	uint8_t eccCmd[7] = {
		FTS_CMD_ECC_CALC,
		0x00, 0x00, 0x00,
		(uint8_t)((codeLen >> 16) & 0xFF),
		(uint8_t)((codeLen >> 8) & 0xFF),
		(uint8_t)(codeLen & 0xFF),
	};
	if (!ftsWrite(eccCmd, sizeof(eccCmd))) {
		IOLog("FT8632: ECC trigger failed\n");
		return false;
	}
	IOSleep(2);

	uint8_t fin = 0;
	bool eccDone = false;
	for (int i = 0; i < 100; i++) {
		if (ftsRead(FTS_CMD_ECC_FINISH, &fin, 1) && fin == FTS_ECC_OK_VAL) {
			eccDone = true;
			break;
		}
		IOSleep(1);
	}
	if (!eccDone) {
		IOLog("FT8632: ECC wait timeout (val=0x%02x)\n", fin);
		return false;
	}

	uint8_t tpEccRaw[2] = { 0, 0 };
	if (!ftsRead(FTS_CMD_ECC_READ, tpEccRaw, 2)) {
		IOLog("FT8632: ECC read failed\n");
		return false;
	}
	uint16_t tpEcc = (uint16_t)(((uint16_t)tpEccRaw[0] << 8) | tpEccRaw[1]);
	if (tpEcc != hostEcc) {
		IOLog("FT8632: ECC mismatch tp=0x%04x host=0x%04x\n", tpEcc, hostEcc);
		return false;
	}

	/* Start app from PRAM */
	uint8_t startCmd = FTS_CMD_START_APP;
	if (!ftsWrite(&startCmd, 1)) {
		IOLog("FT8632: START_APP command failed\n");
		return false;
	}
	IOSleep(50);

	uint8_t chipId = 0, fwVer = 0;
	(void)ftsRead(FTS_REG_CHIP_ID, &chipId, 1);
	(void)ftsRead(FTS_REG_FW_VER, &fwVer, 1);
	IOLog("FT8632: PRAM booted OK (rom=0x%02x%02x len=%u ecc=0x%04x chip=0x%02x fw=0x%02x)\n",
	    fRomIdH, fRomIdL, codeLen, tpEcc, chipId, fwVer);
	return true;
}

void
FT8632Touch::tryBringUp(const char *why)
{
	if (!fHaveFW && !loadFirmwareFromDisk()) {
		return;
	}
	if (fResends >= FTS_MAX_RESENDS) {
		return;
	}
	fResends++;
	fLastTry = mach_absolute_time();
	IOLog("FT8632: firmware download #%u (%s)\n", fResends, why);
	if (downloadPRAM()) {
		fAlive = true;
		fResends = 0;
	}
}

void
FT8632Touch::liftAll(const char *why)
{
	for (uint32_t f = 0; f < FTS_MAX_FINGERS; f++) {
		if (fDownMap & (1u << f)) {
			if (fLog) {
				IOLog("FT8632: f%u up %u,%u%s\n", f, fLastX[f], fLastY[f], why);
			}
			touch((int)f, false, (int)fLastX[f], (int)fLastY[f]);
		}
	}
	fDownMap = 0;
}

void
FT8632Touch::readReport(void)
{
	if (!fAlive) {
		return;
	}
	uint8_t buf[FTS_TOUCH_DATA_LEN];
	bzero(buf, sizeof(buf));
	buf[0] = 0x01;

	bool ok = ftsRead(0x01, &buf[1], FTS_TOUCH_DATA_LEN - 1);
	if ((buf[2] == 0xEF && buf[3] == 0xEF && buf[4] == 0xEF) || (!ok && buf[1] == 0xEF)) {
		IOLog("FT8632: firmware lost (0xEF sentinel), scheduling reload\n");
		liftAll(" (fw lost)");
		fAlive = false;
		fTimer->setTimeoutMS(10);
		return;
	}
	if (!ok || (buf[1] & 0xF0) != 0x90) {
		fErrors++;
		return;
	}
	if (buf[2] == 0xFF && buf[3] == 0xFF && buf[4] == 0xFF && buf[5] == 0xFF && buf[6] == 0xFF) {
		liftAll(" (all-ff)");
		return;
	}

	uint8_t pointNum = buf[2] & 0x0F;
	if (pointNum > FTS_MAX_FINGERS) {
		return;
	}

	fReports++;
	uint32_t seenMap = 0;
	for (uint32_t i = 0; i < FTS_MAX_FINGERS; i++) {
		uint32_t base = 3 + i * FTS_ONE_TCH_LEN;
		uint8_t id = (uint8_t)(buf[base + 2] >> 4);
		if (id >= FTS_MAX_FINGERS) {
			break;
		}
		uint8_t ev = (uint8_t)(buf[base + 0] >> 6);
		uint32_t x = (uint32_t)(((uint32_t)(buf[base + 0] & 0x0F) << 8) | buf[base + 1]);
		uint32_t y = (uint32_t)(((uint32_t)(buf[base + 2] & 0x0F) << 8) | buf[base + 3]);
		if (x >= fPanelW) {
			x = fPanelW - 1;
		}
		if (y >= fPanelH) {
			y = fPanelH - 1;
		}
		if (ev == 0 || ev == 2) {
			seenMap |= (1u << id);
			fLastX[id] = x;
			fLastY[id] = y;
			if (fLog && !(fDownMap & (1u << id))) {
				IOLog("FT8632: f%u down %u,%u\n", id, x, y);
			}
			touch((int)id, true, (int)x, (int)y);
		}
	}

	for (uint32_t f = 0; f < FTS_MAX_FINGERS; f++) {
		if ((fDownMap & (1u << f)) && !(seenMap & (1u << f))) {
			if (fLog) {
				IOLog("FT8632: f%u up %u,%u\n", f, fLastX[f], fLastY[f]);
			}
			touch((int)f, false, (int)fLastX[f], (int)fLastY[f]);
		}
	}
	fDownMap = seenMap;
	if (fDownMap != 0) {
		fTimer->setTimeoutMS(FTS_STALE_MS);
	}
}

void
FT8632Touch::watch(void)
{
	liftAll(" (stale)");

	if (!fAlive) {
		uint64_t now = mach_absolute_time();
		if (fLastTry == 0 || now - fLastTry >= fReloadGap) {
			tryBringUp(fHaveFW ? "reload" : "initial rootfs load");
		}
	} else if (!pinGet(fINT)) {
		readReport();
	}

	if (fDownMap != 0) {
		fTimer->setTimeoutMS(FTS_STALE_MS);
	} else {
		fTimer->setTimeoutMS(FTS_WATCH_MS);
	}
}

bool
FT8632Touch::start(IOService *provider)
{
	uint32_t on = 1;
	PE_parse_boot_argn("mp_fts_touch", &on, sizeof(on));
	if (!on) {
		return false;
	}
	PE_parse_boot_argn_alias("mp_touchlog", "touchlog", &fLog, sizeof(fLog));

	fMO = ftsDtU32(provider, "spi-gpios", 0, 23);
	fMI = ftsDtU32(provider, "spi-gpios", 1, 21);
	fCLK = ftsDtU32(provider, "spi-gpios", 2, 24);
	fCS = ftsDtU32(provider, "spi-gpios", 3, 22);
	fRST = ftsDtU32(provider, "reset-gpios", 0, 174);
	fINT = ftsDtU32(provider, "int-gpio", 0, 0);
	fPanelW = ftsDtU32(provider, "panel-size", 0, 720);
	fPanelH = ftsDtU32(provider, "panel-size", 1, 1600);
	clock_interval_to_absolutetime_interval(FTS_RELOAD_GAP_MS, kMillisecondScale, &fReloadGap);

	MTKGPIO *gpio = MTKGPIO::wait();
	fWorkLoop = IOWorkLoop::workLoop();
	if (gpio != NULL) {
		fGPIOMap = gpio->getProvider()->mapDeviceMemoryWithIndex(0);
	}
	fTxBuf = (uint8_t *)IOMallocData(FTS_SPI_BUF_CAP);
	fRxBuf = (uint8_t *)IOMallocData(FTS_SPI_BUF_CAP);
	fFWBuf = (uint8_t *)IOMallocData(FTS_FW_MAX_BYTES);
	if (fGPIOMap == NULL || fWorkLoop == NULL || fTxBuf == NULL || fRxBuf == NULL || fFWBuf == NULL) {
		IOLog("FT8632: failed to map GPIO or allocate buffers\n");
		return false;
	}
	fGPIO = (vm_offset_t)fGPIOMap->getVirtualAddress();
	pinsInit();

	uint8_t idh = 0, idl = 0;
	if (enterBoot(&idh, &idl)) {
		fRomIdH = idh;
		fRomIdL = idl;
		IOLog("FT8632: detected ROM ID 0x%02x%02x (%s) on SPI3 GPIO %u/%u/%u/%u RST=%u INT=%u\n",
		    idh, idl, idl == 0x42 ? "AB" : "AA", fMO, fMI, fCLK, fCS, fRST, fINT);
	} else {
		IOLog("FT8632: ROM boot probe did not answer yet (GPIO %u/%u/%u/%u RST=%u); will retry after root mount\n",
		    fMO, fMI, fCLK, fCS, fRST);
	}

	if (!MappleHIDTouch::start(provider)) {
		return false;
	}

	fTimer = IOTimerEventSource::timerEventSource(this, &FT8632Touch::timerFired);
	fInterrupt = IOInterruptEventSource::interruptEventSource(this, &FT8632Touch::interruptOccurred, provider, 0);
	if (fTimer == NULL || fInterrupt == NULL ||
	    fWorkLoop->addEventSource(fTimer) != kIOReturnSuccess ||
	    fWorkLoop->addEventSource(fInterrupt) != kIOReturnSuccess) {
		IOLog("FT8632: failed to attach timer/interrupt\n");
		return false;
	}
	fInterrupt->enable();
	fTimer->setTimeoutMS(FTS_WATCH_MS);
	return true;
}

void
FT8632Touch::free(void)
{
	if (fInterrupt != NULL) {
		fInterrupt->disable();
		if (fWorkLoop != NULL) {
			fWorkLoop->removeEventSource(fInterrupt);
		}
	}
	if (fTimer != NULL) {
		fTimer->cancelTimeout();
		if (fWorkLoop != NULL) {
			fWorkLoop->removeEventSource(fTimer);
		}
	}
	OSSafeReleaseNULL(fInterrupt);
	OSSafeReleaseNULL(fTimer);
	if (fTxBuf != NULL) {
		IOFreeData(fTxBuf, FTS_SPI_BUF_CAP);
		fTxBuf = NULL;
	}
	if (fRxBuf != NULL) {
		IOFreeData(fRxBuf, FTS_SPI_BUF_CAP);
		fRxBuf = NULL;
	}
	if (fFWBuf != NULL) {
		IOFreeData(fFWBuf, FTS_FW_MAX_BYTES);
		fFWBuf = NULL;
	}
	OSSafeReleaseNULL(fGPIOMap);
	MappleHIDTouch::free();
	OSSafeReleaseNULL(fWorkLoop);
}

void
FT8632Touch::interruptOccurred(OSObject *owner, IOInterruptEventSource *src __unused, int count __unused)
{
	FT8632Touch *self = OSDynamicCast(FT8632Touch, owner);
	if (self != NULL) {
		self->fIrqs++;
		self->readReport();
	}
}

void
FT8632Touch::timerFired(OSObject *owner, IOTimerEventSource *src __unused)
{
	FT8632Touch *self = OSDynamicCast(FT8632Touch, owner);
	if (self != NULL) {
		self->watch();
	}
}

#endif /* MT6765_ANGELICA */
