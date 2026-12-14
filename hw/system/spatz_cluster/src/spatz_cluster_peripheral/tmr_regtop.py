#!/usr/bin/env python3
# Copyright 2026 ETH Zurich and University of Bologna.
# Solderpad Hardware License, Version 0.51, see LICENSE for details.
# SPDX-License-Identifier: SHL-0.51
"""Post-process regtool's reg_top: swap every `prim_subreg` for the
triplicated `spatz_prim_subreg_tmr` and OR their faults onto `tmr_fault_o`.

Idempotent: running it on an already-processed file leaves it unchanged.
Usage: tmr_regtop.py <reg_top.sv>
"""
import re
import sys

MARK = "// TMR: post-processed by tmr_regtop.py"


def main(path):
    with open(path) as f:
        src = f.read()
    if MARK in src:
        return

    # 1. Swap the cell and give each instance its fault bit, right after rst_ni.
    inst_re = re.compile(
        r"(^\s*)prim_subreg #\((.*?\)\s*u_\w+\s*\(\s*\n"
        r"\s*\.clk_i\s*\(clk_i\s*\),\s*\n"
        r"(\s*)\.rst_ni\s*\(rst_ni\s*\),\n)", re.S | re.M)
    count = 0

    def repl(m):
        nonlocal count
        out = (f"{m.group(1)}spatz_prim_subreg_tmr #({m.group(2)}"
               f"{m.group(3)}.tmr_fault_o (subreg_tmr_fault[{count}]),\n")
        count += 1
        return out

    src = inst_re.sub(repl, src)
    left = len(re.findall(r"^\s*prim_subreg #\(", src, re.M))
    if count == 0 or left:
        sys.exit(f"tmr_regtop.py: matched {count} prim_subreg, {left} left "
                 "unmatched (is every instance named?)")

    # 2. New output port, after devmode_i.
    src, n = re.subn(r"(\n\s*input devmode_i[^\n]*)",
                     r"\n  // Any TMR replica mismatch in the register storage"
                     r"\n  output logic tmr_fault_o,\1", src, count=1)
    if n != 1:
        sys.exit("tmr_regtop.py: devmode_i port not found")

    # 3. Fault vector and its OR, before the register instances.
    decl = (f"  {MARK}\n"
            f"  logic [{count - 1}:0] subreg_tmr_fault;\n"
            f"  assign tmr_fault_o = |subreg_tmr_fault;\n\n")
    anchor = "  // Register instances\n"
    if src.count(anchor) != 1:
        sys.exit("tmr_regtop.py: '// Register instances' not found")
    src = src.replace(anchor, decl + anchor)

    with open(path, "w") as f:
        f.write(src)
    print(f"tmr_regtop.py: {count} subregs triplicated in {path}")


if __name__ == "__main__":
    main(sys.argv[1])
