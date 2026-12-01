#!/usr/bin/env python3
"""Host-only dev script: print nodes/properties from a flattened device tree.

Never shipped to or run on the device.
"""
import struct
import sys

BEGIN, END, PROP, NOP, END_ALL = 1, 2, 3, 4, 9


def u32(buf, off):
    return struct.unpack_from(">I", buf, off)[0]


def main():
    if len(sys.argv) < 2:
        print("usage: parse_fdt.py <dtb> [substring]", file=sys.stderr)
        return 2
    data = open(sys.argv[1], "rb").read()
    if u32(data, 0) != 0xD00DFEED:
        print("not an FDT blob", file=sys.stderr)
        return 1
    off_struct = u32(data, 8)
    off_strings = u32(data, 12)
    needle = sys.argv[2].lower() if len(sys.argv) > 2 else ""

    stack = []
    off = off_struct
    while off + 4 <= len(data):
        tag = u32(data, off)
        off += 4
        if tag == BEGIN:
            name_end = data.index(b"\0", off)
            stack.append(data[off:name_end].decode("utf-8", "replace"))
            off = (name_end + 4) & ~3
        elif tag == END:
            if stack:
                stack.pop()
        elif tag == PROP:
            size, nameoff = u32(data, off), u32(data, off + 4)
            off += 8
            value = data[off : off + size]
            off = (off + size + 3) & ~3
            name_end = data.index(b"\0", off_strings + nameoff)
            name = data[off_strings + nameoff : name_end].decode("utf-8", "replace")
            path = "/" + "/".join(stack)
            if not needle or needle in path.lower() or needle in name.lower():
                words = [
                    f"0x{u32(value, i):08x}" for i in range(0, len(value) - 3, 4)
                ]
                text = value.rstrip(b"\0").decode("utf-8", "replace") if value else ""
                print(f"{path} :: {name} = {' '.join(words) if words else repr(text)}")
        elif tag == NOP:
            continue
        elif tag == END_ALL:
            break
        else:
            print(f"bad tag {tag:#x} at {off:#x}", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
