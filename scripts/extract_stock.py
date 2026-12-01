#!/usr/bin/env python3
"""Host-only dev script: split an Android Boot Image v2 for G510 analysis.

Never shipped to or run on the device. Writes only into the git-ignored
backups/ directory. Vendor blobs are never committed.
"""
import gzip
import hashlib
import pathlib
import struct
import sys


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: extract_stock.py <boot.img>", file=sys.stderr)
        return 2
    src = pathlib.Path(sys.argv[1])
    out = pathlib.Path("backups/stock")
    out.mkdir(parents=True, exist_ok=True)
    raw = src.read_bytes()
    if raw[:8] != b"ANDROID!":
        print("not an Android boot image", file=sys.stderr)
        return 1
    page = struct.unpack_from("<I", raw, 36)[0]
    version = struct.unpack_from("<I", raw, 40)[0]
    if version != 2:
        print(f"expected header v2, got v{version}", file=sys.stderr)
        return 1
    kernel_size = struct.unpack_from("<I", raw, 8)[0]
    ramdisk_size = struct.unpack_from("<I", raw, 16)[0]
    dtb_size = struct.unpack_from("<I", raw, 1648)[0]
    sizes = [kernel_size, ramdisk_size, dtb_size]
    names = ["kernel.gz", "ramdisk.gz", "dtb.img"]
    off = page
    for name, size in zip(names, sizes):
        part = raw[off : off + size]
        dest = out / name
        dest.write_bytes(part)
        print(f"{name}: {len(part)} B sha256={hashlib.sha256(part).hexdigest()}")
        off += (size + page - 1) // page * page
    kernel = (out / "kernel.gz").read_bytes()
    if kernel[:2] == b"\x1f\x8b":
        image = gzip.decompress(kernel)
    else:
        image = kernel
    (out / "android.Image").write_bytes(image)
    print(
        f"android.Image: {len(image)} B sha256={hashlib.sha256(image).hexdigest()} "
        f"arm64={image[0x38:0x3C] == b'ARM\x64'}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
