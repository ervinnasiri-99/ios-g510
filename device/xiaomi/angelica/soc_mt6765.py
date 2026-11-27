# SPDX-License-Identifier: MIT
# MediaTek MT6765G (Helio G35) SoC definition for Open Mapple's host-side `mkadt.py`.
# Every MMIO base & IRQ verified via live `/proc/device-tree` inspection on M2006C3MG (`angelica`).

NAMES = dict(
    platform='mapple,platform',
    io='mapple-io',
    display='mapple,display',
    fbcon='mapple-fbcon',
    ufs='mapple-ufs',
    firmware='mapple-shim',
)
ROOT_COMPAT = 'qcom,sm7150'
CPU_COMPAT = ('qcom,kryo470', 'ARM,v8')

# Verified from /proc/device-tree/interrupt-controller@0c000000/reg on angelica:
# GICD = 0x0c000000 (0x40000), GICR = 0x0c100000 (0x200000 — differs from MT6781's 0x0c040000!)
GICD = (0x0c000000, 0x40000)
GICR = (0x0c100000, 0x200000)

TIMEBASE = 13000000
VTIMER_INTID = 27                      # /proc/device-tree/timer/interrupts PPI 11 => 16 + 11 = 27
CPU_HZ = (1800000000, 2300000000)      # 4x 1.8 GHz + 4x 2.3 GHz ARM Cortex-A53
BIG_FROM = 4
# Placeholder node entry required by mkadt.py schema; angelica uses MSDC0 (0x11230000) eMMC
UFS = ('mediatek,mt6765-msdc', 0x11230000, 0x10000)
