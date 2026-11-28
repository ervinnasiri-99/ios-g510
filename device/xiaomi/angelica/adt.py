# SPDX-License-Identifier: MIT
# Xiaomi Redmi 9C (`angelica` / `M2006C3MG`) board table for Open Mapple's host-side `mkadt.py`.
# Verified from live `/proc/device-tree` & `atag,videolfb` on M2006C3MG.

# 3 GiB physical DRAM: 0x40000000 .. 0xFFFFFFFF.
# Verified live from `/proc/iomem` in OrangeFox Recovery on M2006C3MG:
#   - 0x80000000 .. 0xFB7FFFFF (1,976 MiB) sits above ATF/ramoops/LK-FB and below the
#     0xFB800000..0xFFFFFFFF reserved tail.
#   - All 9 internal MediaTek LK mblock EMI-MPU holes inside 0x80000000..0xD0000000
#     (64 KiB aligned, ~17.94 MiB total) are populated in `mapple_holes[]` (`mapple_mem4g_init`),
#     excluding them from `pmap_startup()`, `pmap_next_page_hi()`, `pa_valid()`, and `physmap`,
#     leaving ~1,958 MiB of 100% EMI-MPU-clean writable DRAM for XNU & iOS 16.7.16 dyld_shared_cache.
RAM = (0x80000000, 0xfb800000 - 0x80000000)

# LK video-mode panel (`ft8006s_vdo_hdp_boe_helitai_drv`): 720x1600 @ 60.15 Hz, 736px padded pitch = 2944 B.
FB = dict(base=0x7ec50000, width=720, height=1600, stride=2944)
FB['size'] = (FB['stride'] * FB['height'] + 0x3fff) & ~0x3fff

ECID = 0x414E474C0000009C  # 'ANGL' + 9C synthetic ECID
PRODUCT_NAME = 'Redmi 9C'
DISPLAY_GAMUT = 'sRGB'
ABOUT = dict(serial='MAPPLE0000000000', model='M2006C3MG', region='Global', regulatory='M2006C3MG')


def devices(a, ph, phandle, gic_ph, ecid, flags):
    """/arm-io devices for Xiaomi Redmi 9C (angelica / MT6765G)."""
    node, cstr, u32, spi, io = a.node, a.cstr, a.u32, a.spi, a.io
    IRQ_EDGE_RISING, IRQ_EDGE_FALLING, IRQ_LEVEL_HIGH = (
        a.IRQ_EDGE_RISING,
        a.IRQ_EDGE_FALLING,
        a.IRQ_LEVEL_HIGH,
    )
    HID_CSMR_POWER, HID_CSMR_VOLUME_UP, HID_CSMR_VOLUME_DOWN = (
        a.HID_CSMR_POWER,
        a.HID_CSMR_VOLUME_UP,
        a.HID_CSMR_VOLUME_DOWN,
    )
    eint_ph = next(phandle)
    return [
        node('emmc-log', [
            ph(),
            ('compatible', cstr('angelica,emmc-log')),
            ('reg', io(0x11230000, 0x10000)),
            ('log-lba', u32(0x03a35fdf)),
            ('log-sectors', u32(0x7000)),
        ]),
        # MT6765 EINT controller (/eint@1000b000, GIC SPI 171 = 0xab level-high)
        node('eint', [
            ('AAPL,phandle', u32(eint_ph)),
            ('compatible', cstr('mediatek,mt6781-eint')),
            ('interrupt-controller', b''),
            ('#interrupt-cells', u32(2)),
            ('reg', io(0x1000b000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(171, IRQ_LEVEL_HIGH)),
        ]),
        # MT6765 GPIO controller (/gpio@10005000); allow FT8632 SPI3 + RST output pins
        node('gpio', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-gpio')),
            ('reg', io(0x10005000, 0x1000)),
            ('output-pins', u32(22, 23, 24, 174)),
        ]),
        # MT6765 keypad (/kp@10010000, GIC SPI 180 edge-rising) -> Volume Down
        node('keypad', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-keypad')),
            ('reg', io(0x10010000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(180, IRQ_EDGE_RISING)),
            ('keymap', u32(0, HID_CSMR_VOLUME_DOWN, 1, HID_CSMR_VOLUME_DOWN)),
        ]),
        # MT6765 PMIC wrapper (/pwrap@1000d000) -> MT6357 PMIC (EINT 144) -> Power & Volume Up keys
        node('pwrap', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-pwrap')),
            ('reg', io(0x1000d000, 0x1000)),
        ], [
            node('pmic', [
                ph(),
                ('compatible', cstr('mediatek,mt6366-pmic')),
                ('interrupt-parent', u32(eint_ph)),
                ('interrupts', u32(144, IRQ_LEVEL_HIGH)),
            ], [
                node('keys', [
                    ph(),
                    ('compatible', cstr('mediatek,mt6366-keys')),
                    ('keymap', u32(0, HID_CSMR_POWER, 1, HID_CSMR_VOLUME_UP)),
                ]),
            ]),
        ]),
        # FocalTech FT8006S / FT8632 flashless TDDI touch over SPI3 bit-bang GPIO (720x1600)
        # MOSI=23, MISO=21, CLK=24, CS=22, RST=174, INT=GPIO0 (EINT 13 edge-falling)
        node('touch', [
            ph(),
            ('compatible', cstr('focaltech,ft8006s')),
            ('spi-gpios', u32(23, 21, 24, 22)),
            ('reset-gpios', u32(174)),
            ('int-gpio', u32(0)),
            ('interrupt-parent', u32(eint_ph)),
            ('interrupts', u32(13, IRQ_EDGE_FALLING)),
            ('panel-size', u32(720, 1600)),
        ]),
    ]
