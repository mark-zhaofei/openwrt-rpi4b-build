#!/usr/bin/env python
"""Decide, from the MBR itself, whether a firmware image fits a given USB stick.

The rule that this script encodes -- and the one that was written down wrong in
docs/USB-RESCUE.md at first -- is:

    An image fits iff the MBR's partition span fits, NOT the file size.

A squashfs-factory.img.gz unzips to 168.3 MiB while its MBR declares 584.0 MiB
of partitions (last sector (147456+1048576)*512 = 612,368,384 B); a card-sized
256+8192 layout declares 8456 MiB. Note 8456, not 8448: ptgen starts every
partition at the next 8 MiB boundary *after* the previous one ends, so with a
256 MiB boot partition p2 begins at 264 MiB (see ALIGN_SECTORS below, and the
LAYOUT mode). Writing that to an 8 GB stick fails even though the file on disk
looks small -- short by 826.6 MiB against a 7629 MiB stick. So read the MBR.

Usage:
    python check_image_fit.py <image.img|image.img.gz> [stick_bytes]
    python check_image_fit.py --layout [boot_mib] [root_mib] [stick_bytes]

In LAYOUT mode nothing is read from disk: the same arithmetic ptgen uses is
applied to the sizes you pass, so you can size a stick *before* spending an
hour on a build. Defaults are the rescue pair 256 + 3072.

stick_bytes defaults to the marketing capacity of a "8 GB" stick,
8*10**9 (= 7629 MiB = 7.45 GiB). Real usable space is a bit less; this script
therefore also prints the margin so you can judge.

Exit codes: 0 fits, 1 does not fit, 2 cannot parse / bad arguments.
"""
import gzip
import os
import struct
import sys

DEFAULT_STICK = 8 * 10 ** 9      # "8 GB" as printed on the box

# gen_rpi_sdcard_img.sh calls ptgen with "-l 4096", where -l is in KiB.
# 4096 KiB / 512 = 8192 sectors. ptgen then sets start = (prev_end // div + 1) * div,
# i.e. it always steps forward to the NEXT boundary even when prev_end is already
# aligned -- that is where the extra 8 MiB comes from. Verified sector-for-sector
# against the real v24.10.8 squashfs-factory and ext4-factory images:
#   ptgen(64, 512) -> p1=8192, p2=147456, span=1196032 sectors = 612,368,384 B
# which is exactly what their MBRs say.
ALIGN_KB = 4096
ALIGN_SECTORS = ALIGN_KB * 1024 // 512
SECTOR = 512


def ptgen_layout(boot_mib, root_mib):
    """Replicate gen_rpi_sdcard_img.sh's -l 4096 partition arithmetic."""
    prev_end = 0
    out = []
    for size_mib in (boot_mib, root_mib):
        start = (prev_end // ALIGN_SECTORS + 1) * ALIGN_SECTORS
        end = start + size_mib * 1024 * 1024 // SECTOR
        out.append((start, end - start))
        prev_end = end
    return out


def layout_mode(args):
    defaults = [256, 3072, DEFAULT_STICK]
    vals = defaults[:]
    for i, a in enumerate(args[:3]):
        try:
            vals[i] = int(a)
        except ValueError:
            print("ERROR: expected an integer MiB (or bytes for the stick), got %r" % a)
            return 2
    boot_mib, root_mib, stick = vals
    if boot_mib <= 0 or root_mib <= 0 or stick <= 0:
        print("ERROR: sizes must be positive (boot_mib=%d root_mib=%d stick=%d)"
              % (boot_mib, root_mib, stick))
        return 2

    parts = ptgen_layout(boot_mib, root_mib)
    print("ptgen prediction (-l %d KiB -> %d-sector alignment)" % (ALIGN_KB, ALIGN_SECTORS))
    print("  boot partition : %d MiB requested" % boot_mib)
    print("  rootfs partition: %d MiB requested" % root_mib)
    print()
    span = 0
    for i, (start, cnt) in enumerate(parts, 1):
        span = (start + cnt) * SECTOR
        print("  p%d: start=%8d s (%6.1f MiB) size=%8d s (%7.1f MiB)"
              % (i, start, start * SECTOR / 1048576, cnt, cnt * SECTOR / 1048576))
    print()
    print("  MBR span ends at %s bytes (%.1f MiB)" % (format(span, ","), span / 1048576))
    print("  NOT boot+root = %d MiB -- alignment adds %.1f MiB"
          % (boot_mib + root_mib, span / 1048576 - boot_mib - root_mib))
    margin = stick - span
    if margin >= 0:
        print("VERDICT: FITS - margin %s B (%.1f MiB)" % (format(margin, ","), margin / 1048576))
        return 0
    print("VERDICT: DOES NOT FIT - short by %s B (%.1f MiB)"
          % (format(-margin, ","), -margin / 1048576))
    return 1


def open_maybe_gz(path):
    with open(path, "rb") as f:
        magic = f.read(2)
    if magic == b"\x1f\x8b":
        return gzip.open(path, "rb")
    return open(path, "rb")


def read_mbr(path):
    with open_maybe_gz(path) as f:
        head = f.read(512)
    if len(head) < 512:
        raise ValueError("file shorter than one sector")
    if head[510:512] != b"\x55\xaa":
        raise ValueError("MBR boot signature 0x55AA missing - not an MBR image")
    parts = []
    for i in range(4):
        e = head[446 + i * 16: 446 + (i + 1) * 16]
        ptype = e[4]
        if ptype == 0:
            continue
        lba, cnt = struct.unpack("<II", e[8:16])
        parts.append({
            "n": i + 1,
            "type": ptype,
            "start_lba": lba,
            "sectors": cnt,
        })
    return head, parts


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--layout":
        return layout_mode(sys.argv[2:])
    if len(sys.argv) < 2 or sys.argv[1] in ("-h", "--help"):
        print(__doc__)
        return 2 if len(sys.argv) < 2 else 0
    path = sys.argv[1]
    stick = DEFAULT_STICK
    if len(sys.argv) > 2:
        try:
            stick = int(sys.argv[2])
        except ValueError:
            print("ERROR: stick_bytes must be an integer, got %r" % sys.argv[2])
            return 2
    if not os.path.isfile(path):
        print("ERROR: no such file: %s" % path)
        return 2

    try:
        head, parts = read_mbr(path)
    except Exception as e:
        print(f"ERROR: {e}")
        return 2

    print(f"image      : {path}")
    try:
        sz = os.path.getsize(path)
        with open(path, "rb") as f:
            magic = f.read(2)
        kind = "gzip" if magic == b"\x1f\x8b" else "raw"
        print(f"file size  : {sz:,} bytes ({sz/1048576:.1f} MiB) [{kind}]")
    except Exception:
        pass
    print(f"stick      : {stick:,} bytes ({stick/2**30:.2f} GiB = {stick//1048576} MiB)")
    print()
    print("partitions declared in the MBR:")
    end_bytes = 0
    for p in parts:
        s = p["start_lba"] * 512
        e = (p["start_lba"] + p["sectors"]) * 512
        end_bytes = max(end_bytes, e)
        print(f"  p{p['n']}: type=0x{p['type']:02x} "
              f"start={s:>10,} B ({s/1048576:7.1f} MiB) "
              f"size={p['sectors']*512:>12,} B ({p['sectors']*512/1048576:7.1f} MiB)")
    if not parts:
        print("  (no partitions found - nothing to write)")
        return 2

    span = end_bytes
    print()
    print(f"MBR span ends at {span:,} bytes ({span/1048576:.1f} MiB)")
    margin = stick - span
    if margin >= 0:
        print(f"VERDICT: FITS - margin {margin:,} B ({margin/1048576:.1f} MiB)")
        if margin < 512 * 1024 * 1024:
            print("         margin under 512 MiB: some tools refuse, and the")
            print("         FAT32 data area of p1 may end up unusably small.")
        return 0
    print(f"VERDICT: DOES NOT FIT - short by {-margin:,} B ({-margin/1048576:.1f} MiB)")
    print()
    print("Fix: rebuild the image with a smaller CONFIG_TARGET_ROOTFS_PARTSIZE.")
    print("     the MBR span must be <= %d MiB. 256+3072 spans 3336 MiB (3328 of" % (stick//1048576))
    print("     partitions + 8 of ptgen alignment) and is the recommended pair for")
    print("     an 8 GB stick -- rootfs content is only ~100 MiB.")
    print("     Run 'python %s --layout <boot_mib> <root_mib>' to size it first."
          % os.path.basename(__file__))
    return 1


if __name__ == "__main__":
    sys.exit(main())
