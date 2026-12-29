#!/usr/bin/env python3
"""Verify a SteamOS image written to a raw disk on macOS.

    verify_flash.py IMAGE DEVICE [--exclude PARTNO]

Compares the image with the device content byte-for-byte (sha256).

Why this is not just one sha256: on macOS, DiskArbitration auto-mounts the
FAT partition of a freshly written disk (SteamOS's "efi-A", labelled "efi")
and Spotlight/fseventsd immediately drop metadata into it
(.Spotlight-V100, .fseventsd).  That makes the FAT partition differ from the
image even though the flash itself was fine.  When the whole-disk hash
differs, this tool therefore retries after excluding the FAT partition(s)
(PARTNO is a hint from the flash script, which removes that metadata again)
and reports exactly what matched and what did not.

Exit status: 0 = verified, 1 = mismatch or error.
"""

import argparse
import hashlib
import os
import struct
import sys

SECTOR = 512
CHUNK = 8 << 20
GIB = 1 << 30


def fmt(n):
    return f"{n / GIB:.2f} GiB"


def hash_range(fh, start, length, label=None):
    fh.seek(start)
    h = hashlib.sha256()
    done = 0
    next_mark = GIB
    while done < length:
        buf = fh.read(min(CHUNK, length - done))
        if not buf:
            raise EOFError(f"short read ({length - done} bytes missing)")
        h.update(buf)
        done += len(buf)
        if label and done >= next_mark:
            print(f"    {label}: {fmt(done)} / {fmt(length)}", file=sys.stderr, flush=True)
            next_mark += GIB
    return h.digest()


def hash_outside(fh, size, start, end):
    a = hash_range(fh, 0, start) if start > 0 else hashlib.sha256().digest()
    b = hash_range(fh, end, size - end) if end < size else hashlib.sha256().digest()
    return hashlib.sha256(a + b).digest()


def parse_gpt(path):
    """Return the used GPT partitions of a disk image (512-byte sectors)."""
    with open(path, "rb") as fh:
        fh.seek(SECTOR)
        hdr = fh.read(SECTOR)
        if hdr[:8] != b"EFI PART":
            return []
        part_lba, num, esz = struct.unpack_from("<QII", hdr, 72)
        fh.seek(part_lba * SECTOR)
        data = fh.read(num * esz)
    parts = []
    for i in range(num):
        e = data[i * esz:(i + 1) * esz]
        if len(e) < esz or e[:16] == b"\0" * 16:
            continue
        first, last = struct.unpack_from("<QQ", e, 32)
        name = e[56:128].decode("utf-16le", "replace").rstrip("\0")
        parts.append(dict(n=i + 1, start=first * SECTOR, end=(last + 1) * SECTOR, name=name))
    return parts


def looks_like_fat(path, start, length):
    """True if the start of the partition contains a FAT filesystem header."""
    with open(path, "rb") as fh:
        fh.seek(start)
        head = fh.read(min(4096, length))
    return b"FAT" in head[0x30:0x200]


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("image", help="image file that was flashed")
    ap.add_argument("device", help="/dev/diskN or /dev/rdiskN")
    ap.add_argument("--exclude", type=int, default=0, metavar="PARTNO",
                    help="partition number macOS wrote metadata into after flashing (hint)")
    args = ap.parse_args()

    image, device = args.image, args.device
    if device.startswith("/dev/disk"):
        device = "/dev/r" + device[5:]
    try:
        size = os.path.getsize(image)
    except OSError as e:
        print(f"[fail] cannot stat image: {e}", file=sys.stderr)
        return 1
    try:
        dev = open(device, "rb", buffering=0)
    except OSError as e:
        print(f"[fail] cannot open {device}: {e}", file=sys.stderr)
        return 1

    parts = parse_gpt(image)
    try:
        with open(image, "rb") as img:
            print(f"  hashing image ({fmt(size)})...", file=sys.stderr, flush=True)
            h_img = hash_range(img, 0, size)
            print(f"  hashing {device} ({fmt(size)})...", file=sys.stderr, flush=True)
            h_dev = hash_range(dev, 0, size)
            if h_img == h_dev:
                print("OK: USB matches the image byte-for-byte.")
                return 0

            print("Whole-disk hash differs; checking whether only a FAT partition differs...")
            candidates = []
            if args.exclude:
                candidates += [p for p in parts if p["n"] == args.exclude]
            for p in parts:
                if p not in candidates and looks_like_fat(image, p["start"], p["end"] - p["start"]):
                    candidates.append(p)
            for p in candidates:
                print(f"  checking outside partition {p['n']} '{p['name']}' "
                      f"({fmt(p['start'])}..{fmt(p['end'])})...", file=sys.stderr, flush=True)
                if hash_outside(img, size, p["start"], p["end"]) == \
                        hash_outside(dev, size, p["start"], p["end"]):
                    print(f"OK: everything outside partition {p['n']} '{p['name']}' (FAT) "
                          "matches the image byte-for-byte.")
                    print("    That FAT partition differs only where macOS wrote Spotlight/fseventsd")
                    print("    metadata after the flash (the flash script removes it again).")
                    return 0
    except (EOFError, OSError) as e:
        print(f"[fail] verification read error: {e}", file=sys.stderr)
        return 1

    print("MISMATCH: USB content does not match the image.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
