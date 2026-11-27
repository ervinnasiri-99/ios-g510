# SPDX-License-Identifier: MIT
# Xiaomi Redmi 9C (`angelica` / `M2006C3MG`) board table for Open Mapple's host-side `mkadt.py`.
# Verified from live `/proc/device-tree` & `atag,videolfb` on M2006C3MG.

# 3 GiB physical DRAM: 0x40000000 .. 0xFFFFFFFF.
# All EL3 ATF (0x47d80000), ramoops (0x47c90000), LK framebuffer (0x7ec50000), and TEE secmem
# (0x7fc00000..0x7fe00000) carveouts reside below 0x80000000, leaving 0x80000000 .. 0xFE000000
# (1,984 MiB) as a clean contiguous window for XNU.
RAM = (0x80000000, 0xfe000000 - 0x80000000)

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
    IRQ_EDGE_RISING, IRQ_LEVEL_HIGH = a.IRQ_EDGE_RISING, a.IRQ_LEVEL_HIGH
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
        node('keypad', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-keypad')),
            ('reg', io(0x10010000, 0x1000)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(0x49, IRQ_EDGE_RISING)),
            ('keymap', u32(1, HID_CSMR_VOLUME_DOWN)),
        ]),
        node('eint', [
            ('AAPL,phandle', u32(eint_ph)),
            ('compatible', cstr('mediatek,mt6781-eint')),
            ('reg', io(0x1000b000, 0x1000)),
            ('interrupt-controller', b''),
            ('#interrupt-cells', u32(2)),
            ('interrupt-parent', u32(gic_ph)),
            ('interrupts', spi(0xba, IRQ_LEVEL_HIGH)),
        ]),
        node('pwrap', [
            ph(),
            ('compatible', cstr('mediatek,mt6781-pwrap')),
            ('reg', io(0x1000d000, 0x1000)),
        ], [node('pmic', [
            ph(),
            ('compatible', cstr('mediatek,mt6358-pmic')),
            ('interrupt-parent', u32(eint_ph)),
            ('interrupts', u32(144, IRQ_LEVEL_HIGH)),
        ], [node('keys', [
            ph(),
            ('compatible', cstr('mediatek,mt6358-keys')),
            ('keymap', u32(0, HID_CSMR_POWER, 1, HID_CSMR_VOLUME_UP)),
        ])])]),
    ]
