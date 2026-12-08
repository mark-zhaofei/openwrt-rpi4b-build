#!/usr/bin/env python
"""Verify that every symbol in staging/diffconfig actually survived `make defconfig`.

Why this exists: `make defconfig` silently DROPS
  (a) symbols that are not defined anywhere in the Kconfig tree, and
  (b) symbols whose `depends on` is unsatisfied -- and in case (b) it does not
      even emit a `# CONFIG_X is not set` line, the symbol simply vanishes.
      That second case bit us: `perf` and `ply` are absent from the baseline
      config.full entirely, because @KERNEL_PERF_EVENTS / @KERNEL_BPF_EVENTS
      were off, so their Kconfig entries were invisible.

So the checker distinguishes three states per expected symbol:
      PRESENT  -> "CONFIG_X=..." with the expected value      => PASS
      NOTSET   -> "# CONFIG_X is not set"                     => PASS (wanted n)
      ABSENT   -> the symbol appears nowhere at all           => FAIL

Usage:
    python verify_config.py <config file> [-v]

Exit 0 only if every expected symbol is in the right state.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DIFFCONFIG = os.path.join(HERE, "build-repo-draft", "staging", "diffconfig")


def parse_diffconfig(path):
    """Return [(symbol, expected)] where expected is 'y'/'n'/string/int."""
    out = []
    for raw in open(path, encoding="utf-8"):
        line = raw.strip()
        if not line:
            continue
        # ORDER MATTERS: check "is not set" BEFORE skipping '#' lines.
        # diffconfig writes a deliberate =n as `# CONFIG_X is not set`, so an
        # early `if line.startswith('#'): continue` swallows those three lines
        # (ip-tiny, tc-tiny, bpftool-full) and the checker then never verifies
        # the very symbols that matter most.
        m = re.match(r"#\s*CONFIG_([^ ]+) is not set", line)
        if m:
            out.append((m.group(1), "n"))
            continue
        if line.startswith("#"):
            continue                      # a prose comment, not a symbol
        if line.startswith("CONFIG_") and "=" in line:
            sym, val = line.split("=", 1)
            out.append((sym.replace("CONFIG_", "", 1), val.strip().strip('"').strip()))
    return out


def parse_config(path):
    """Return dict sym -> value, with 'is not set' recorded as 'n'.

    NOTE the regex must NOT be \\w+: package symbols are full of '-' and '.'
    (kmod-usb-storage, ip-tiny, libusb-1.0-0, luci-i18n-base-zh-cn). Using \\w+
    here silently classified every such symbol as ABSENT instead of NOTSET,
    which would make this checker report false failures forever.
    """
    vals = {}
    for raw in open(path, encoding="utf-8", errors="replace"):
        line = raw.strip()
        m = re.match(r"#\s*CONFIG_([^ ]+) is not set", line)
        if m:
            vals[m.group(1)] = "n"
            continue
        if line.startswith("CONFIG_") and "=" in line:
            sym, val = line.split("=", 1)
            vals[sym.replace("CONFIG_", "", 1)] = val.strip().strip('"')
    return vals


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    cfg = sys.argv[1]
    verbose = "-v" in sys.argv
    if not os.path.isfile(cfg):
        print(f"ERROR: config not found: {cfg}")
        return 2

    want = parse_diffconfig(DIFFCONFIG)
    have = parse_config(cfg)
    print(f"diffconfig : {len(want)} symbols expected")
    print(f"config     : {cfg} ({len(have)} symbols parsed)")
    print()

    bad = []
    for sym, exp in want:
        got = have.get(sym)
        full = "CONFIG_" + sym
        if got is None:
            bad.append((sym, exp, "ABSENT", "symbol does not exist in the config at all"))
        elif got == exp:
            if verbose:
                print(f"  PASS  {full:<52} = {got}")
        elif exp == "n" and got == "y":
            bad.append((sym, exp, "WRONG", f"is y, must be n"))
        elif exp == "y" and got == "n":
            bad.append((sym, exp, "WRONG", "is n, must be y"))
        else:
            bad.append((sym, exp, "WRONG", f"{got!r} != {exp!r}"))

    if bad:
        print("### FAILURES ###")
        for sym, exp, kind, why in bad:
            print(f"  [{kind:5s}] CONFIG_{sym}")
            print(f"           expected {exp!r}, {why}")
        print()
        print(f"RESULT: {len(bad)} of {len(want)} symbols did NOT survive defconfig")
        print()
        print("Most likely causes, in order:")
        print("  1. symbol not defined in the Kconfig tree -> silently dropped.")
        print("     Check with: grep -rn 'config <name>' <repo>/config/ <repo>/package/")
        print("  2. `depends on` unsatisfied (often @KERNEL_* gates) -> also dropped,")
        print("     and the symbol disappears entirely instead of becoming 'is not set'.")
        print("  3. multi-variant package: you set the non-default variant but the")
        print("     DEFAULT_VARIANT is still =y and wins the ALTERNATIVES symlink.")
        return 1

    print(f"RESULT: all {len(want)} symbols survived defconfig, values as expected")
    return 0


if __name__ == "__main__":
    sys.exit(main())
