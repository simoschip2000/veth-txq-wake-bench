#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Resolve kernel addresses in perf script output with a copy of
/proc/kallsyms, for a host where kptr_restrict keeps perf from doing it.

Usage: perf script ... | ksym.py KALLSYMS

Every hex address of 16 digits followed by [unknown] becomes
symbol+offset, with [module] for module symbols. The copy must come from
the same boot as the perf data, as KASLR moves the kernel at every boot.
"""

import bisect
import re
import sys


def load(path):
    syms = []
    with open(path) as f:
        for line in f:
            parts = line.split()
            if len(parts) < 3 or parts[1] not in "tTwW":
                continue
            addr = int(parts[0], 16)
            if addr == 0:
                continue
            mod = parts[3] if len(parts) > 3 else ""
            syms.append((addr, parts[2], mod))
    syms.sort()
    return [s[0] for s in syms], syms


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    addrs, syms = load(sys.argv[1])
    pat = re.compile(r"\b(ffff[0-9a-f]{12}) \[unknown\]")

    def sub(m):
        a = int(m.group(1), 16)
        i = bisect.bisect_right(addrs, a) - 1
        if i < 0:
            return m.group(0)
        base, name, mod = syms[i]
        off = a - base
        # past the last symbol of a module or the kernel text
        if off > 0x100000:
            return m.group(0)
        return f"{m.group(1)} {name}+0x{off:x}" + (f" {mod}" if mod else "")

    for line in sys.stdin:
        sys.stdout.write(pat.sub(sub, line))


if __name__ == "__main__":
    main()
