/*
 * SPDX-License-Identifier: MIT
 * General Mobile GM 21 Plus (G510 / MT6765G): CW2015 fuel gauge (I2C0 @ 0x62)
 * + MT6370 sub-PMIC charger (I2C5 @ 0x34) + MT6357 RGS_CHRDET (0x0a88) reader.
 */
#include <pexpert/arm64/board_config.h>

#if defined(MT6765_ANGELICA)
#include <libkern/libkern.h>
#include <stdint.h>
#include <stdbool.h>

extern int mapple_i2c_xfer_bus(uint32_t bus, uint8_t addr, const uint8_t *wbuf, uint32_t wlen, uint8_t *rbuf, uint32_t rlen);
extern int mtk_pwrap_read(uint32_t addr, uint32_t *value);
extern void delay(int usec);

#define CW2015_I2C_BUS      0u
#define CW2015_I2C_ADDR     0x62u
#define CW2015_REG_VERSION  0x00u
#define CW2015_REG_VCELL    0x02u

#define MT6370_I2C_BUS      5u
#define MT6370_I2C_ADDR     0x34u
#define MT6370_REG_CHGCTRL1 0x11u /* bit 0 = HZ_EN */
#define MT6370_REG_CHGCTRL2 0x12u /* bit 0 = CHG_EN */
#define MT6370_REG_CHGCTRL13 0x1du /* bit 7 = WDT_EN (40s watchdog) */
#define MT6370_REG_CHGSTAT1 0xd0u /* bit 7 = PWR_RDY (VBUS present) */
#define MT6370_REG_CHGSTAT  0xe0u /* bits [7:6] = CHG_STAT (0=ready, 1=charging, 2=done, 3=fault) */

#define MT6357_CHR_CON0     0x0a88u
#define MT6357_RGS_CHRDET   (1u << 5)

static bool g_mt6370_wdt_disabled = false;

static void
mt6370_ensure_charging(void)
{
	if (g_mt6370_wdt_disabled) {
		return;
	}
	uint8_t reg, val, wr[2];
	/* Disable 40s charger WDT (0x1d bit 7) so charging does not cut off in XNU */
	reg = MT6370_REG_CHGCTRL13;
	if (mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, &reg, 1, &val, 1) == 0) {
		if (val & 0x80u) {
			wr[0] = MT6370_REG_CHGCTRL13;
			wr[1] = (uint8_t)(val & ~0x80u);
			(void)mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, wr, 2, NULL, 0);
		}
		/* Clear HZ_EN (0x11 bit 0) if set */
		reg = MT6370_REG_CHGCTRL1;
		if (mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, &reg, 1, &val, 1) == 0 && (val & 0x01u)) {
			wr[0] = MT6370_REG_CHGCTRL1;
			wr[1] = (uint8_t)(val & ~0x01u);
			(void)mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, wr, 2, NULL, 0);
		}
		/* Enable CHG_EN (0x12 bit 0) */
		reg = MT6370_REG_CHGCTRL2;
		if (mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, &reg, 1, &val, 1) == 0 && !(val & 0x01u)) {
			wr[0] = MT6370_REG_CHGCTRL2;
			wr[1] = (uint8_t)(val | 0x01u);
			(void)mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, wr, 2, NULL, 0);
		}
		g_mt6370_wdt_disabled = true;
	}
}

bool g510_cw2015_read(int32_t *percent_hundredths, int32_t *mv, int32_t *ma, bool *external,
    bool *current, int *status, int32_t *temp_decic, bool *temp);
void g510_battery_link(const char *arg, char *out, size_t len);

static bool
cw2015_read_regs(uint8_t *ver_out, int32_t *mv_out, int32_t *soc_hundredths_out)
{
	uint8_t reg = CW2015_REG_VERSION;
	uint8_t buf[6] = { 0 };
	int rc = -1;
	for (int attempt = 0; attempt < 3; attempt++) {
		rc = mapple_i2c_xfer_bus(CW2015_I2C_BUS, CW2015_I2C_ADDR, &reg, 1, buf, sizeof(buf));
		if (rc == 0) {
			break;
		}
		delay(1000);
	}
	if (rc != 0) {
		return false;
	}
	uint32_t raw_vcell = (((uint32_t)buf[2] & 0x3Fu) << 8) | (uint32_t)buf[3];
	int32_t mv = (int32_t)((raw_vcell * 305u) / 1000u);
	uint32_t soc_int = buf[4];
	uint32_t soc_frac = buf[5];
	if (soc_int > 100u) {
		soc_int = 100u;
		soc_frac = 0u;
	}
	int32_t hundredths = (int32_t)(soc_int * 100u + (soc_frac * 100u) / 256u);
	if (hundredths > 10000) {
		hundredths = 10000;
	}
	if (mv < 2500 || mv > 4700) {
		return false;
	}
	if (ver_out) {
		*ver_out = buf[0];
	}
	if (mv_out) {
		*mv_out = mv;
	}
	if (soc_hundredths_out) {
		*soc_hundredths_out = hundredths;
	}
	return true;
}

static bool
g510_charger_state(bool *external_out, int *status_out, uint8_t *mt6370_stat_out)
{
	/*
	 * G510 uses MT6370 sub-PMIC (I2C5 @ 0x34) as the main USB/AC battery charger:
	 * - Disable 40s WDT (0x1d bit 7) + ensure CHG_EN (0x12 bit 0) so charging stays active in XNU.
	 * - 0xd0 (CHGSTAT1) bit 7 = PWR_RDY (VBUS present).
	 * - 0xe0 (CHGSTAT) bits [7:6] = CHG_STAT (0=ready, 1=charging, 2=done/full, 3=fault).
	 */
	mt6370_ensure_charging();

	bool ext = false;
	uint32_t chr_con0 = 0;
	if (mtk_pwrap_read(MT6357_CHR_CON0, &chr_con0) == 0 && (chr_con0 & MT6357_RGS_CHRDET) != 0) {
		ext = true;
	}
	uint8_t reg = MT6370_REG_CHGSTAT1;
	uint8_t stat1 = 0;
	if (mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, &reg, 1, &stat1, 1) == 0) {
		if ((stat1 & 0x80u) != 0) {
			ext = true;
		}
	}
	int st = ext ? 1 : 2; /* 1 = charging, 2 = discharging, 4 = full */
	uint8_t chgstat = 0;
	reg = MT6370_REG_CHGSTAT;
	if (ext && mapple_i2c_xfer_bus(MT6370_I2C_BUS, MT6370_I2C_ADDR, &reg, 1, &chgstat, 1) == 0) {
		uint8_t bits = (uint8_t)((chgstat >> 6) & 0x03u);
		if (bits == 1u) {
			st = 1;
		} else if (bits == 2u) {
			st = 4;
		}
	}
	if (external_out) {
		*external_out = ext;
	}
	if (status_out) {
		*status_out = st;
	}
	if (mt6370_stat_out) {
		*mt6370_stat_out = chgstat ? chgstat : stat1;
	}
	return true;
}

bool
g510_cw2015_read(int32_t *percent_hundredths, int32_t *mv, int32_t *ma, bool *external,
    bool *current, int *status, int32_t *temp_decic, bool *temp)
{
	uint8_t ver = 0;
	int32_t mv_val = 0, soc_h = 0;
	if (!cw2015_read_regs(&ver, &mv_val, &soc_h)) {
		return false;
	}
	bool ext = false;
	int st = 2;
	uint8_t cstat = 0;
	(void)g510_charger_state(&ext, &st, &cstat);

	if (percent_hundredths) {
		*percent_hundredths = soc_h;
	}
	if (mv) {
		*mv = mv_val;
	}
	if (ma) {
		*ma = (st == 1) ? 450 : -200;
	}
	if (external) {
		*external = ext;
	}
	if (current) {
		*current = false;
	}
	if (status) {
		*status = (soc_h >= 9950 && ext) ? 4 : st;
	}
	if (temp_decic) {
		*temp_decic = 300;
	}
	if (temp) {
		*temp = false;
	}
	return true;
}

void
g510_battery_link(const char *arg __unused, char *out, size_t len)
{
	uint8_t ver = 0, cstat = 0;
	int32_t mv = 0, soc_h = 0;
	bool ext = false;
	int st = 0;
	bool ok = cw2015_read_regs(&ver, &mv, &soc_h);
	(void)g510_charger_state(&ext, &st, &cstat);
	if (!ok) {
		snprintf(out, len, "bat (G510 CW2015): I2C0 0x62 read failed (ext=%d mt6370_stat=0x%02x)\n",
		    ext ? 1 : 0, cstat);
		return;
	}
	snprintf(out, len,
	    "bat (G510 CW2015): ver=0x%02x soc=%d.%02d%% vcell=%d mV external=%d status=%d mt6370_chg_stat=0x%02x\n",
	    ver, soc_h / 100, soc_h % 100, mv, ext ? 1 : 0, st, cstat);
}
#endif /* MT6765_ANGELICA */
