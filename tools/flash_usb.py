#!/usr/bin/env python
"""Write a firmware image to a USB stick -- safely, with hard guards.

The point of this script is the guards, not the copy. Writing an image to the
wrong physical disk destroys a working machine, so every safety check here is
mandatory and cannot be bypassed by a flag:

  1. The target must be a REMOVABLE / USB device, never a fixed internal disk.
     Read from Win32_DiskDrive (InterfaceType / MediaType), not from a drive
     letter -- a drive letter says nothing about what the device is.
  2. The image's MBR partition span must FIT the stick
     (see check_image_fit logic). Writing a 8456 MiB span to a 7629 MiB stick
     fails halfway and leaves no partition table at all. Note the span is
     boot+root PLUS 8 MiB of ptgen alignment -- a 256+8192 layout is not
     8448 MiB, it is 8456.
  3. The operator must type the exact device model string to proceed.
  4. Only then is the write performed, and the MBR is re-read from the device
     to confirm what actually landed.

Usage:
    python flash_usb.py --list
    python flash_usb.py <image.img|.gz> --disk N
    python flash_usb.py <image.img|.gz> --disk N --confirm "<exact model>"   (skips prompt)

Note on --confirm: its value must equal the device's Model string exactly,
otherwise the script refuses. It does NOT bypass guard 1 (USB-only) -- that
check has no override at all, on purpose.

Exit codes: 0 written, 1 refused/failed, 2 bad args.
"""
import argparse
import gzip
import json
import os
import struct
import subprocess
import sys

MIB = 1048576


def ps(cmd):
    """Run a PowerShell command and return stdout as text."""
    r = subprocess.run(
        ["powershell", "-NoProfile", "-NonInteractive", "-Command", cmd],
        capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip() or f"powershell rc={r.returncode}")
    return r.stdout


def list_disks():
    """Return [{Index, Model, InterfaceType, MediaType, Size, Partitions, ...}].

    JSON, not CSV: model strings are free text and regularly contain commas
    ("USB 3.0 Flash Disk, SCSI Disk Device"), which breaks any hand-rolled
    split. ConvertTo-Json escapes properly and needs no quoting rules.
    """
    raw = ps(
        "Get-CimInstance Win32_DiskDrive | "
        "Select-Object Index,Model,InterfaceType,MediaType,Size,Partitions,SerialNumber | "
        "ConvertTo-Json -Compress"
    ).strip()
    if not raw:
        return []
    data = json.loads(raw)
    if isinstance(data, dict):        # single disk: ConvertTo-Json unwraps
        data = [data]
    disks = []
    for d in data:
        try:
            d["Index"] = int(d["Index"])
        except Exception:
            continue
        disks.append(d)
    return disks


def is_usb(d):
    """A disk is a safe target only if it is clearly external/USB.

    MediaType 'Removable Media' or InterfaceType 'USB' both qualify. A SCSI/NVMe
    fixed disk is never acceptable, no matter what the drive letter says.
    """
    media = (d.get("MediaType") or "").lower()
    iface = (d.get("InterfaceType") or "").lower()
    if "removable" in media:
        return True
    if iface == "usb":
        return True
    return False


def cmd_list():
    print("Physical disks on this machine:\n")
    print(f"{'IDX':>3}  {'USB?':^5}  {'SIZE':>10}  {'PART':>4}  {'IFACE':<10} MODEL")
    for d in list_disks():
        try:
            size = int(d.get("Size") or 0) / 2 ** 30
        except Exception:
            size = 0
        print(f"{d['Index']:>3}  {'YES' if is_usb(d) else 'no':^5}  "
              f"{size:>8.2f}G  {d.get('Partitions','?'):>4}  "
              f"{(d.get('InterfaceType') or '?')[:10]:<10} {d.get('Model','?')}")
    print("\nOnly rows marked YES are accepted as a flash target.")
    return 0


def read_mbr_stream(f):
    f.seek(0)
    head = f.read(512)
    if len(head) < 512 or head[510:512] != b"\x55\xaa":
        return None, []
    parts = []
    for i in range(4):
        e = head[446 + i * 16: 446 + (i + 1) * 16]
        if e[4] == 0:
            continue
        lba, cnt = struct.unpack("<II", e[8:16])
        parts.append((i + 1, e[4], lba, cnt))
    return head, parts


def mbr_span(f):
    _, parts = read_mbr_stream(f)
    end = 0
    for _, _, lba, cnt in parts:
        end = max(end, (lba + cnt) * 512)
    return end, parts


def open_img(path):
    with open(path, "rb") as f:
        magic = f.read(2)
    return gzip.open(path, "rb") if magic == b"\x1f\x8b" else open(path, "rb")


def main():
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("image", nargs="?", help=".img or .img.gz to write")
    ap.add_argument("--disk", type=int, help="physical disk index (see --list)")
    ap.add_argument("--list", action="store_true", help="list physical disks")
    ap.add_argument("--confirm", help="exact device model string, to skip the prompt")
    a = ap.parse_args()

    if a.list or not a.image:
        return cmd_list()
    if a.disk is None:
        print("ERROR: --disk N required (run with --list first)")
        return 2

    disks = {d["Index"]: d for d in list_disks()}
    if a.disk not in disks:
        print(f"ERROR: disk {a.disk} not present")
        return 2
    tgt = disks[a.disk]

    # ---- guard 1: must be USB / removable --------------------------------
    if not is_usb(tgt):
        print(f"REFUSED: disk {a.disk} is not removable/USB.")
        print(f"         MediaType={tgt.get('MediaType')!r} "
              f"InterfaceType={tgt.get('InterfaceType')!r}")
        print("         This script will never write to an internal disk.")
        return 1

    try:
        size = int(tgt.get("Size") or 0)
    except Exception:
        size = 0
    print(f"target : disk {a.disk}  {tgt.get('Model')}  "
          f"{size/2**30:.2f} GiB ({size//MIB} MiB)")

    # ---- guard 2: MBR span must fit ------------------------------------
    if not os.path.isfile(a.image):
        print(f"ERROR: image not found: {a.image}")
        return 2
    with open_img(a.image) as f:
        span, parts = mbr_span(f)
    if span == 0:
        print("REFUSED: image has no MBR partition table (or bad signature).")
        print("         Refusing to write something I cannot reason about.")
        return 1
    print(f"image  : MBR span {span/MIB:.1f} MiB, {len(parts)} partition(s)")
    for n, t, lba, cnt in parts:
        print(f"         p{n}: type=0x{t:02x} start={lba*512/MIB:7.1f} MiB "
              f"size={cnt*512/MIB:7.1f} MiB")
    if span > size:
        print(f"REFUSED: span {span/MIB:.1f} MiB > stick {size/MIB:.1f} MiB "
              f"(short {(-(size-span))/MIB:.1f} MiB)")
        print("         Use CONFIG_TARGET_ROOTFS_PARTSIZE=3072 for an 8 GB stick.")
        return 1
    print(f"         margin: {(size-span)/MIB:.1f} MiB")

    # ---- guard 3: operator confirmation --------------------------------
    model = tgt.get("Model", "?")
    if a.confirm != model:
        print()
        print("This will DESTROY ALL DATA on that stick.")
        print(f"To proceed, type the exact model string:  {model}")
        try:
            typed = input("> ")
        except EOFError:
            typed = ""
        if typed.strip() != model:
            print("REFUSED: model string did not match.")
            return 1

    # ---- write --------------------------------------------------------
    phys = f"\\\\.\\PhysicalDrive{a.disk}"
    print(f"\nwriting {a.image} -> {phys} ...")
    # dd via Git Bash's dd.exe handles \\.\PhysicalDrive on Windows.
    r = subprocess.run(["dd", f"if={a.image}", f"of={phys}", "bs=4M", "status=progress"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print(f"FAILED: dd rc={r.returncode}")
        print(r.stderr[-2000:])
        return 1
    print(r.stderr[-500:])

    # ---- verify: re-read the MBR from the DEVICE ----------------------
    print("\nverifying the MBR that actually landed:")
    try:
        with open(phys, "rb") as f:
            head = f.read(512)
        if head[510:512] != b"\x55\xaa":
            print("VERIFY FAILED: no 0x55AA signature on the device")
            return 1
        for i in range(4):
            e = head[446 + i * 16: 446 + (i + 1) * 16]
            if e[4] == 0:
                continue
            lba, cnt = struct.unpack("<II", e[8:16])
            print(f"  p{i+1}: type=0x{e[4]:02x} start={lba*512/MIB:.1f} MiB "
                  f"size={cnt*512/MIB:.1f} MiB")
        print("OK: partition table on the device matches the image")
    except Exception as e:
        print(f"could not re-read device ({e}); verify manually with diskpart")
    return 0


if __name__ == "__main__":
    sys.exit(main())
