# SPDX-License-Identifier: MIT
# General Mobile GM 21 Plus (`G510` / `k65v1_64_bsp`) board table for Open Mapple's host `mkadt.py`.
# Every physical address and IRQ below was verified from live `/proc/iomem`, `/proc/device-tree`,
# `/sys/bus/spi/devices/spi1.0`, and `/dev/block/by-name` on the connected G510.

# 4 GiB physical DRAM (`0x40000000 .. 0x13FFFFFFF`).
# Give XNU the 2,160 MiB span `0xA0000000 .. 0x127000000` (above LK FB `0x7E250000` and modem `0x8E000000..0x9E000000`,
# and strictly below the `0x127000000..0x13FFFFFFF` high reserved carveout).
# Internal MediaTek mblock EMI-MPU holes inside `0xA0000000..0x127000000` are populated in `mapple_holes[]`
# by `kernel/mediatek/mt6765/apply-g510-xnu.sh`.
RAM = (0xa0000000, 0x127000000 - 0xa0000000)

# Live `/proc/device-tree/chosen/atag,videolfb`:
# `nt36525_hdp_dsi_vdo_boe_drip_incell` DSI video-mode panel, 720x1600 @ 59.42 Hz, stride 2944 B.
FB = dict(base=0x7e250000, width=720, height=1600, stride=2944)
FB['size'] = (FB['stride'] * FB['height'] + 0x3fff) & ~0x3fff

ECID = 0x4735313000000021  # 'G510' + 21 synthetic ECID (no personal/device serial)
PRODUCT_NAME = 'GM 21 Plus'
DISPLAY_GAMUT = 'sRGB'
ABOUT = dict(serial='MAPPLEG510000000', model='G510', region='TR', regulatory='G510')


def devices(a, ph, phandle, gic_ph, ecid, flags):
    """/arm-io devices for General Mobile GM 21 Plus (G510 / MT6765G)."""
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
        # 8-slot NEGRBLOG persistent disk log in `flashinfo` (`mmcblk0p46`, LBA 0x07334000, 32,768 sectors)
        node('emmc-log', [
            ph(),
            ('compatible', cstr('g510,emmc-log')),
            ('reg', io(0x11230000, 0x10000)),
            ('log-lba', u32(0x07334000)),
            ('log-sectors', u32(0x8000)),
        ]),
        node('eint', [
            ('AAPL,phandle', u32(eint_ph)),
            ('compatible', cstr('mediatek,mt6781-eint')),
            ('interrupt-controller', b''),
            ('#interrupt-cells', u32(2)),
            ('reg', io(0x1000b000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(171, IRQ_LEVEL_HIGH)),
        ]),
        node('gpio', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-gpio')),
            ('reg', io(0x10005000, 0x1000)),
            ('output-pins', u32(174)),
        ]),
        node('keypad', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-keypad')),
            ('reg', io(0x10010000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(180, IRQ_EDGE_RISING)),
            ('keymap', u32(0, HID_CSMR_VOLUME_DOWN, 1, HID_CSMR_VOLUME_DOWN)),
        ]),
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
        # I2C0 (`0x11007000`, GIC SPI 84): CellWise CW2015 fuel gauge at 0x62
        node('i2c0', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-i2c')),
            ('reg', io(0x11007000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(84, IRQ_LEVEL_HIGH)),
            ('bus-id', u32(0)),
            ('clock-div', u32(5)),
            ('source-clock', u32(136500000)),
            ('clock-frequency', u32(100000)),
        ]),
        # I2C5 (`0x11016000`, GIC SPI 130): MediaTek MT6370 sub-PMIC (charger/BLED) at 0x34
        node('i2c5', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-i2c')),
            ('reg', io(0x11016000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(130, IRQ_LEVEL_HIGH)),
            ('bus-id', u32(5)),
            ('clock-div', u32(5)),
            ('source-clock', u32(136500000)),
            ('clock-frequency', u32(100000)),
        ]),
        # Novatek NT36525B (`NVT-ts`) in-cell TDDI touch on `spi0@1100a000` (Linux `spi1.0`, EINT 0 falling, 720x1600)
        node('touch', [
            ph(),
            ('compatible', cstr('novatek,nt36525-spi')),
            ('reg', io(0x1100a000, 0x1000)),
            ('reset-gpios', u32(174)),
            ('int-gpio', u32(0)),
            ('interrupt-parent', u32(eint_ph)),
            ('interrupts', u32(0, IRQ_EDGE_FALLING)),
            ('panel-size', u32(720, 1600)),
        ]),
    ]
