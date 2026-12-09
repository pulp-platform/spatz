# widening2x-hp-matmul: why the other 23 kernels are slower than 2x2-C__AtxB

Reference: `widening2x-hp-matmul-2x2-C__AtxB` (16727 cycles, CE00 `fpu_in_valid` window 16386 → **2 idle cycles**). M=N=64, K=128. All 24 kernels were re-simulated on the current RTL (read-only probing of existing signals; no RTL/SW change, nothing rebuilt, nothing to revert). Idle = (last − first + 1) − 16384. All numbers reproduce `working_dir/quadrilatero_results.tsv`.

Structure: Part A = final summary; Part B = 2x2 (reference + 7 kernels); Part C = 1x4 (8 kernels); Part D = 4x1 (8 kernels). Parts B–D are the per-kernel reports (each has its own "not proven" list). The three reports were produced by separate analyses with their own conventions (tile definitions differ: 2x2 and 4x1 use 16 mmacc/tile).

# Part A — Final summary

## Idle cycles per kernel
| kernel | 2x2 | 1x4 | 4x1 |
|---|---|---|---|
| C__AtxB | **2 (ref)** | 791 | 296 |
| C__AtxBt | 143 | 1108 | 339 |
| C__AxB | 53 | 785 | 566 |
| C__AxBt | 259 | 955 | 1125 |
| Ct__AtxB | 157 | 516 | 256 |
| Ct__AtxBt | 201 | 789 | 237 |
| Ct__AxB | 195 | 401 | 527 |
| Ct__AxBt | 243 | 799 | 1158 |

In every kernel the idle is concentrated in a few places (>68% at the output-tile switch); the K loop itself is essentially gap-free everywhere (except 4x1 C/Ct__AxBt). CE00 always gets exactly 16384 valid cycles.

## Root causes, ranked by cycles lost
1. **Tile switch is a zero-slack window in the reference, and any perturbation turns into CE00 idle 1:1** (all shapes). Around the output-tile boundary the controller issues `mst` (waiting on `mmov.am`) right before the k2 loads (asm: label `5:` / `8:` — ref lines 151–154 / 268–270; same place in all headers). The store holds an LSU port; the k2 loads then queue behind it or share the other port. In the reference the last k2 grant arrives at +31.5 and CE00 needs it at +31; rule `idle(k2) = last k2 grant + 1 − (CE start of k1 + 16)` predicts idle within ±1 at all 62 tile switches of all 2x2 kernels. **Class (a) asm placement + (b) LSU policy.**
2. **LSU policy (`lsu_policy_fsm`, quadrilatero_controller.sv) balances by register count, not occupancy** (b). It counts a store as 4 registers and does not know it is still waiting for `mmov`. Consequences per shape:
   - 2x2: both k2 loads go to P1 one after the other while P0 holds the store → zero slack.
   - 1x4 (store=4, rhs=4, lhs=1 regs): the 1-register lhs lands on the same port *behind the store*; pos2 mmacc waits for it. 63/63 tile switches; explains 76–99% of 1x4 idle (~6–14 cycles per tile) — for every 1x4 layout.
   - 4x1: B_k is always queued behind the 16-row A_k load on the same port; any A delay passes to B.
3. **4x1 shape: 4-register lhs = 16 rows on one port, written/read register-interleaved** (c/e). A-register cycle = 15+17 = 32 cycles with ~0 slack (ref: 9.5+22.5, ~6–7 slack). Costs ~295 cycles in all 4x1 kernels (floor). The 4x1 C__AtxB is the same asm as the reference with other registers/RMUL_4: 296 vs 2 idle.
4. **1x4 row-wise C store order (c/e):** `mst.rw` reads m12..m15 column-fast, while mmov writes them sequentially and the scoreboard releases a register only once fully written → store finishes ~6.5 cycles later than `mst.cw`/the 2x2 store. ~395 cycles per row-wise-C 1x4 kernel.
5. **Transposed LSU accesses → TCDM bank conflicts (d/e)** (`mld.rw.lhs`, `mld.cw.rhs`, `mst.cw`): the 4 lanes of a port share one 4-bank group (row-wise gives lane l banks {l, l+4}); conflict-free only while lanes stay exactly 1 cycle apart (`rot_k` in decoder). Once lanes drift they collide with each other, with the other port and with the store; A/B/C bases are 64-B aligned so two transposed streams hit the same group. Stall lane-cycles per load: ~0.3/0.6 (ref) → ~4 with one transposed operand → ~18–20 with two (A row-wise + B col-wise, i.e. `AxBt`), `mst.cw` 13 vs 0. All stalls are conflicts among quadrilatero's own 8 ports. Worst kernels: all `AxBt` (4x1: 1125/1158 idle, only layouts with steady-state idle; 2x2: 243/259). Even/odd N-tile differences come from C / row-wise-B addresses shifting 32 B per N-tile.
6. **One-off instruction-fetch stall at the first execution of label `5:`** (a): 19–20 cycles at PC 0x80002dc0 in most kernels (ref: 5–7 cycles, hidden by queue depth). Code moved by the extra stride/`mul` instructions. Costs 12–24 cycles once in 2x2 and 4x1 kernels (e.g. 2x2 C__AtxBt tile1 11, 4x1 C__AtxBt 24). PC-trace verified for 2x2 C__AtxBt and the 4x1 set; inferred for the rest of 2x2.
7. **1x4 `AxBt` kernels: three `mul`+dependent `add` pairs (5-cycle stalls each) in the row epilogue** (lines ~198–231) delay the first rhs load of each row: 60 / 48 cycles (C/Ct__AxBt) (a).
8. **Lane skew (e):** lane 3 runs ~3 cycles behind lane 0 (lanes are daisy-chained through spill registers); adds 2–3 one-cycle CE00 bubbles inside the exposed mmacc and ~3 cycles to every exposed dependency.

## Ruled out
- Matrix-register allocation (c) in 2x2: same register rotation and scoreboard waits as the reference (±1 cycle).
- Scalar `mul`/`mcfg` instructions: not on the critical path (except the 1x4 `AxBt` row epilogue above).
- Port imbalance inside the K loop: lhs always P0, rhs always P1 in 2x2.

## Where fixes would go (none simulated, per your instruction not to fix)
- **ASM:** (i) delay the `mcfgn s11 / mst / mcfgn t4` triple until after the first k2 load pair (peel one iteration of loop `6:` and `1:`) in all headers; (ii) 1x4 `AxBt`: hoist the loop-invariant `mul`s out of the row epilogue; (iii) 4x1: split each 4-register `mld.*.lhs` into two RMUL_2 loads (untested idea); (iv) align/warm the label-5 code.
- **RTL:** `lsu_policy_fsm`: dispatch by port occupancy; don't count a store still waiting on the scoreboard as balanced work; or let loads bypass a store stuck in STORE_RF (`quadrilatero_lsu_lane.sv`). Transposed pattern: give transposed accesses more than one 4-bank group / rotation following actual lane skew (lsu_lane `mem_signals`/`row_rotation`, decoder `rot_k`). 1x4 C: make mmov write m12..m15 row-interleaved for CMUL=4 or release the scoreboard per row. 4x1: register-major lhs write/read order or split the 16-row load over both ports.
- **Data placement:** pad A/B/C base addresses by 16–32 B so transposed streams use different bank groups (untested, bank mapping not verified).

## Not proven (all shapes)
Asm/RTL fixes are estimates from the measured schedules (a port model for 1x4, the zero-slack rule for 2x2), not simulated. TCDM bank mapping and the winning requester were inferred from address logs (2x2) or not logged (1x4, 4x1). Origin of lane skew inferred, not instrumented. A small number of 1-cycle bubbles per kernel (up to ~90 in 4x1 Ct__AxB) have no identified cause. Tile-0 startup gaps and the PC-trace of the fetch stall for several kernels are not individually verified.

---

# Part B — shape 2x2

Read-only analysis. Every kernel was re-simulated on the current work-vsim (same RTL); all 8 runs reproduce `quadrilatero_results.tsv`. Working files: `an/s2x2/` (`gaps_<test>.txt`, `summary_tables.md`, `bound_t11.txt`, `crit.txt`, `predk2.txt`, `tools/`).

## Conventions
- M=N=64, K=128, int16 in, int32 out, shape 2x2: 64 output tiles of 8x8 (8 M-rows × 8 N-tiles), 16 `mmacc` per tile, 1024 mmacc × 16 CE00 cycles = 16384 valid cycles.
- "tile t, mac k": k-th mmacc (k=0..15) of tile t. Register pairs m0/m4 feed even k, m2/m6 odd k. `mst` stores m8, written by `mmov.am m8`.
- Idle = (last − first + 1) − 16384. Each idle run is assigned to the mac that was running ("mid") or the mac starting right after ("start").
- Bank model: 16 banks, interleaved by 4-byte word. In all 8 runs every stalled lane-cycle (all but 1 of >140k) has another quadrilatero lane granted on the same bank in that cycle: all LSU stalls are conflicts among quadrilatero's own 8 memory ports; nothing else competes.
- Port use is identical in all 8 kernels (`lsu_policy_fsm`): lhs loads → P0, rhs loads → P1, all 64 stores → P0; after each store the next two loads (k2 m0 and k2 m4) both go to P1 one after the other (the store counts as 4 registers, a load as 2, so the policy rebalances onto P1).

## Reference: 2x2-C__AtxB (KxM_KxN_MxN) — the "perfect" schedule
Total 16727; first 3771, last 20156; idle 2 (window 16386; the two idle cycles are at 3794 and 3827 in tile 0).

**Steady K loop (k=4..15):** CE00 back to back, 16 cycles per mmacc. The instruction stream runs ~33 cycles ahead (SA accepts each mac ~33 cycles before CE00 starts it). Each `mld` waits 5–6 cycles in the scoreboard (WAR on the register pair read by mac k−2), each `mmacc` ~7. Both LSU ports busy all the time, one load per port per 16 cycles (lhs on P0, rhs on P1), each occupying its port ~16 cycles (3 grants, ~8 cycles waiting for the RF to release rows, 5 grants). Bank conflicts ≈ 0 (0.28/0.65 stall lane-cycles per lhs/rhs load): in a row-wise access lane l only touches banks {l, l+4}, so the 4 lanes of a port can never collide. Operand data ready ~9–10 cycles before CE00 needs it.

**Tile switch (k15 → next tile k0..k4), tile 11, all tiles within ±1 cycle:**
```
mmov m8 acc-54 commit+25 | mst iss-22 acc-10 mem[+8..+29] st0 commit+26   (P0, streams behind mmov)
k0  lhs P0 mem[-27..-11]      rhs P1 mem[-26..-9]                  mac ce+0
k1  lhs P0 mem[-10..+4]       rhs P1 mem[-11..+7]                  mac ce+16
k2  lhs m0 P1 mem[+6..+20]    rhs m4 P1 acc+6 mem[+21..+31] st0    mac ce+32   <- zero slack
k3  lhs m2 P0 mem[+28..+38] (behind mst)  rhs m6 P1 mem[+29..+39]  mac ce+48
```
- `mmov.am m8` empties the accumulator while k0/k1 of the next tile run; `mst.rw m8` streams right behind it on P0 (+8..+29, commit +26).
- P1 carries 3 loads back to back: k1 m6, k2 m0 (held back by mac k0 reading m0 until ~+16), k2 m4.
- **Critical property:** CE00 can start/continue mac k2 only after the last grant of the k2 loads. Rule: idle(k2) = max(0, last grant of k2 m0/m4 + 1 − (CE start of k1 + 16)); matches measured idle within ±1 at all 62 tile switches of all 8 kernels. In the reference this value is 0–1: **the tile switch has zero slack** — every extra cycle on the P1 chain (k1-m6 → k2-m0 → k2-m4) or on the store becomes CE00 idle one for one.
- The M-row switch (label 8 path, store issued after the first two load pairs of the next row) has the same structure and no idle.

## Classification across the 7 kernels
- 68–98% of idle (88–98% except C__AxB) is in k2 (k3 too in C__AxBt) right after a tile switch. The only K-loop idle (k4..k15) is 3 cycles in Ct__AxBt.
- (c) register allocation is **not** a cause: register use identical to reference, scoreboard waits equal within ±1.
- Every non-reference kernel has ≥1 transposed access (`is_trans` for `mld.rw.lhs`, `mld.cw.rhs`, `mst.cw`). In a transposed access all 4 lanes of the port cycle over the **same 4 banks** (one 16-byte group); row-wise gives lane l banks {l, l+4}. The transposed pattern is conflict-free only while lanes stay exactly 1 cycle apart (`rot_k`=2 for stride[3:2]=0). After a lane loses a grant, lanes of the same port collide; and A/B/C bases are 64-byte aligned (A=0x100000, B=0x104000, C=0x108000), so two transposed streams use the same 4-bank group and also collide across ports.

Mean stall lane-cycles per instruction (sum of 4 lanes):

| test | ld.lhs | ld.rhs | mst |
|---|---|---|---|
| C__AtxB (ref) | 0.28 | 0.65 | 0.00 |
| C__AxB | 4.19 | 4.77 | 5.39 |
| C__AtxBt | 3.67 | 4.94 | 4.17 |
| Ct__AtxB | 0.60 | 1.01 | **13.70** |
| Ct__AxB | 4.19 | 5.21 | 4.98 |
| Ct__AtxBt | 4.17 | 4.95 | **12.83** |
| Ct__AxBt | **17.80** | **20.35** | 10.66 |
| C__AxBt | **17.55** | **20.34** | 14.23 |

In the K loop the 9–10 cycles of slack absorb these stalls; at the zero-slack tile switch they become idle.

P1 chain at the tile switch (means over tiles 2..63, rel. to CE start of k0; reference k2 m4 ends +31.5, CE00 needs it by +31):

| test | k1 m6 end (st) | k2 m0 window (st) | k2 m4 window (st) |
|---|---|---|---|
| ref | +7.0 (1.0) | +5.5..+20.5 (1.0) | +21.5..+31.5 (0.0) |
| C__AxB | +7.5 (5.0) | +6.6..+20.6 (4.6) | +21.6..+32.1 (1.5) |
| C__AtxBt | +8.5 (4.7) | +5.6..+20.5 (1.0) | +21.7..+33.2 (6.0) |
| Ct__AtxB | +7.0 (1.0) | +5.7..+21.9 (5.3) | +22.8..+34.4 (4.5) |
| Ct__AxB | +7.5 (5.0) | +6.6..+20.8 (6.2) | +22.3..+34.0 (6.7) |
| Ct__AtxBt | +8.5 (4.7) | +5.6..+21.8 (6.6) | +22.8..+34.7 (3.5) |
| Ct__AxBt | +12.2 (22.2) | +10.8..+24.4 (7.2) | +21.3..+34.0 (4.5) |
| C__AxBt | +12.0 (21.6) | +10.8..+23.6 (6.1) | +21.1..+33.3 (5.7) |

Minor, not critical: the scalar part of the tile switch (label 7 → 3) is longer in every non-reference kernel (4–13 cycles vs 3: extra `mul t6,t4,t0|s0|s1`, label alignment), but the k2 loads are always accepted into P1's input register ≥5 cycles before P1 is free, and there is no idle at k0/k1 in tiles 2..63.

---

## C__AtxBt: A cw (KxM), B cw (NxK), C rw — matmul_2x2_KxM_NxK_MxN.h
Total 16881; first 3778, last 20304; idle **143**.

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady even tiles (t%8 in 2,4,6) | k2 mid | 96 | 48 | 4344-4346 |
| M-row start (t%8==0) | k2 mid | 26 | 14 | 5889 |
| tile1 | k2 start/mid, k3 mid | 11/3/1 | 3 | 4072-4082 |
| tile0 | k0 mid / k1 mid | 5/1 | 4 | 3781 |
| steady odd, M-row+1 | — | 0 | 0 | |

1. **(d)+(b): 122 cycles at k2 of even N-tiles (~4 / 3.7 per tile).** k2 `mld.cw.rhs m4` (transposed, P1) ends at +37 instead of +32: mem[+22..+37] with st13 (tile 12), vs [+22..+32] st0 in the reference; idle exactly 5. On even tiles this load loses 11.5 lane-cycles: 6.0 to its own lanes, 4.0 to the `mst.rw` on P0, 1.5 to P0 lhs. On odd tiles it loses 0.5 and idle is 0: the C tile address moves 32 B (8 banks) per N tile, so the store overlaps B^T's 4-bank group only on even tiles. The store stalls 8 lane-cycles per even tile, losing to the P1 B load.
2. **(a) code placement, tile1 k2 start: 11 cycles.** Snitch fetch stalls 19 cycles (`inst_valid_o`=1, `inst_ready_i`=0) at PC 0x80002dc0, first execution of label 5 (cache-line aligned in this binary because of the 7 extra stride instructions at the top); reference stalls 7 cycles at 0x80002da4. Gap before the first `mcfgn s11` is 21 cycles vs 9; `mst#0` and the k2 loads issue ~23 cycles later.
3. **(d) tile0, 6 cycles.** First two load pairs not throttled by the SA; transposed B on P1 conflicts with A on P0 (st 16/6, 15/11).

ASM diff (tile switch):
```
ref KxM_KxN_MxN.h  153 mst.rw m8,(s10),t0   158 mld.cw.lhs m0,(s4),s0   159 mld.rw.rhs m4,(s5),t0
this KxM_NxK_MxN.h 160 mst.rw m8,(s10),t0   165 mld.cw.lhs m0,(s4),s0   166 mld.cw.rhs m4,(s5),s1
                   (+ lines 12-17 compute stride s1; lines 89/202 add "mul t6,t4,s1")
```
Only functional change on the critical path: `mld.rw.rhs` → `mld.cw.rhs` (`is_trans`=1).
Fix: RTL transposed pattern (`quadrilatero_lsu_lane.sv` `mem_signals`/`row_rotation`, decoder `rot_k`; wider bank footprint or rotation following the lane skew); RTL policy/asm order (zero slack from `lsu_policy_fsm` putting both k2 loads on P1 and the store before them, lines 158–160); data placement (offset B by 16–32 B; untested); startup: align/prefetch label-5 code (~12 cycles once).

## C__AxB: A rw (MxK), B rw (KxN), C rw — MxK_KxN_MxN.h
Total 16777; first 3773, last 20209; idle **53**.

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady odd tiles | k2 mid | 24 | 24 | 4596 |
| M-row+1 | k2 mid | 7 | 7 | 6140 |
| M-row start | k2 start | 5 | 1 (tile 8) | 5873-5877 |
| tile1 | k2 start | 12 | 1 | 4066-4077 |
| tile0 | k0 mid / k1 start | 1/4 | 2 | 3778 |
| steady even | — | 0 | | |

1. **(d): 31 cycles, 1 per odd N-tile.** k2 `mld.rw.rhs m4` (P1) ends at +32 instead of +31 (tile 11 mem[+21..+32], st3). The 3 stall lane-cycles per odd tile are lost to the transposed A load `mld.rw.lhs m2` (k3), which starts on P0 at +27 while m4 is still loading; that A load itself stalls 11 lane-cycles per odd tile (6 own lanes, 5 vs P1 rhs). On even tiles the loads don't hit the same banks: idle 0.
2. **(a) tile1, 12 cycles.** Core sends nothing for 19 cycles before the first `mst` (4038..4056) vs ≤11 in the reference at first execution of label 5/6; not confirmed by PC trace for this binary, same signature as C__AtxBt.
3. **Tile 8, 5 cycles (k2 start):** coincides with a 24-cycle issue gap at the first M-row epilogue (vs 14 in ref; line 229 `mul t6,t3,s0` instead of `slli`); tiles 16..56 have none. Points to a cold instruction fetch, **not proven**.
4. **(d) tile0, 5 cycles:** transposed A conflicts during unthrottled first pairs (st 7/10).

ASM diff: ref line 158 `mld.cw.lhs m0` and 179 `mld.cw.lhs m2` → lines 163/184 `mld.rw.lhs` (`is_trans`=1), stride s0=K/2·4=256 B; otherwise scalar only (`slli s8,t5,2` instead of `mul`; line 229 `mul t6,t3,s0`).
Fix: as C__AtxBt (RTL transposed pattern or tile-switch slack). Smallest effect of the 7.

## Ct__AtxB: A cw, B rw, C cw (NxM) — KxM_KxN_NxM.h
Total 16873; first 3747, last 20287; idle **157**.

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady even tiles | k2 start/mid | 36/24 | 48 | 4296 |
| steady odd tiles | k2 start/mid | 36/24 | 48 | 4556 |
| M-row+1 | k2 start/mid | 11/8 | 15 | 6107 |
| M-row start | k2 start/mid | 6/7 | 8 | 5847 |
| tile0 | k0/k1 mid | 2/2 | 4 | 3752 |
| tile1 | k2 start | 1 | 1 | 4039 |

1. **(d): the transposed store `mst.cw` is slower and conflicts with the P1 loads: 152 cycles, ~2.5 per tile on every tile.** Tile 11: `mst.cw` mem[+9..+36], 20 stall lane-cycles, commit +30; reference `mst.rw` [+8..+29] no stalls, commit +26. Over the run 13.7 vs 0.0 stall lane-cycles per store. The cw store puts all 4 lanes on one 4-bank group: conflicts with itself (6.0/tile) and with P1 loads (8/tile); it beats k2 m0 (loses 6.0) and k2 m4 (loses 4.0) on P1. The k2 P1 chain ends at +34.4 instead of +31.5 (tile 11: GAP 2+2). No even/odd difference: the C^T tile moves 2 KiB per N tile, same bank pattern.
2. **Tile 1 only 1 idle cycle:** label 5 at 0x80002dac, issue gap 11 cycles like the reference (consistent with the code-placement explanation).

ASM diff: ref lines 153/270/297 `mst.rw m8,(s10),t0` (t0=N·4) → lines 155/273/300 `mst.cw m8,(s10),t0` (t0=M·4, `is_trans`=1). Lines 81/194 add `mul t6,t4,t0` (not critical). Loads unchanged.
Fix: RTL transposed store pattern in `quadrilatero_lsu_lane.sv` and the zero-slack tile switch. Asm (suggestion, not simulated): move the `mcfgn s11 / mst.cw / mcfgn t4` triple (lines 153–156) so the store doesn't overlap the k2 P1 loads, e.g. after the k3 pair (K loop has 9–10 cycles slack per mac).

## Ct__AxB: A rw, B rw, C cw — MxK_KxN_NxM.h
Total 16936; first 3779, last 20357; idle **195**.

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady odd tiles | k2 start/mid | 72/12 | 24 | 6667 |
| steady even tiles | k2 start/mid | 24/24 | 36 | 4345 |
| M-row+1 | k2 start/mid | 24/4 | 8 | 6147 |
| M-row start | k2 start/mid | 6/7 | 10 | 5891 |
| tile1 | k2 start / k3 start | 13/4 | 2 | 4072 |
| tile0 | k0 mid / k1 start | 1/4 | 2 | 3784 |

Combines the C__AxB effect (transposed A) and the Ct__AtxB effect (transposed store).
1. **(d): 173 cycles in tiles 2..63.** k2 P1 chain: m0 6.2 stalls, m4 6.7, ending +34.0 vs +31.5. Odd tiles worse than even (3.5 vs 2.0 idle/tile): on odd tiles k2 m4 loses 6.0 lane-cycles to the transposed P0 A load and 3.0 to the store; on even tiles 4.0, all to the store. Tile 11: k2 m4 mem[+24..+37] st18 vs [+21..+31]: GAP 6 at k2, 1 at k3. `mst.cw` stalls 6.5/3.5 lane-cycles per tile (even/odd), 1.5–2 against its own lanes.
2. **(a) tile1, 17 cycles:** 20-cycle issue gap before `mst#0` (4042..4061); label 5 at 0x80002dc0, same address where the fetch stall was verified in C__AtxBt.

ASM diff: loads lines 163/184 `mld.rw.lhs` (ref 158/179 `mld.cw.lhs`); stores 160/278/305 `mst.cw` (ref 153/270/297 `mst.rw`); scalar: 86/199 `mul t6,t4,t0`, 232 `mul t6,t3,s0`.
Fix: RTL transposed LSU pattern, plus tile-switch schedule (LSU policy or store placement).

## Ct__AtxBt: A cw, B cw (NxK), C cw — KxM_NxK_NxM.h
Total 16937; first 3778, last 20362; idle **201**.

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady even tiles | k2 mid | 72 | 36 | 4348 |
| steady odd tiles | k2 mid | 72 | 36 | 4605 |
| M-row+1 | k2 mid | 23 | 11 | 6146 |
| M-row start | k2 mid | 9 | 6 | 7973 |
| tile1 | k2 start/mid | 16/3 | 2 | 4072-4087 |
| tile0 | k0/k1 mid | 5/1 | 4 | 3781 |

1. **(d): 176 cycles, 3 per tile on every tile.** `mst.cw` runs mem[+8..+35] with 14 stall lane-cycles/tile (7 vs P1 lhs, 5.5 own lanes); it beats k2 m0 on P1 by 7.5 lane-cycles/tile; the transposed B load k2 m4 adds 3.5 more (2.0 own lanes). Tile 12: k2 m4 mem[+23..+37] vs [+22..+32] in ref, exactly 5 idle (mid-k2).
2. **(a) tile1, 19 cycles:** 20-cycle issue gap at label 5 = 0x80002dc0 (same as C__AtxBt).
3. **(d) tile0, 6 cycles:** as C__AtxBt.

ASM diff: `mld.cw.rhs m4/m6` at lines 166/187 (ref 159/180 `mld.rw.rhs`); `mst.cw` at 160/278/295/305; stride/scalar: lines 11–18, `mul` at 86/89/199/202.
Fix: as Ct__AtxB and C__AtxBt.

## Ct__AxBt: A rw, B cw, C cw — MxK_NxK_NxM.h
Total 16980; first 3767, last 20393; idle **243**.

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady odd tiles | k2 mid/start | 72/16 | 40 | 6669 |
| steady even tiles | k2 mid/start/k4 mid | 60/4/3 | 22 | 6406 |
| M-row+1 | k2 mid | 30 | 13 | 6144 |
| M-row start | k2 mid/start/k0 mid | 21/2/2 | 7 | 5849 |
| tile1 | k2 start/mid, k3 mid | 15/3/3 | 4 | 4067 |
| tile0 | k0/k1 mid | 8/4 | 4 | 3768 |

1. **(d): 210 cycles in tiles 2..63.** Both operands transposed: the lanes of both ports each use one 4-bank group and A and B blocks of the same k fall in the same group (bases 64-byte aligned, K-block step 16 B). Stall lane-cycles per load 17.8 (lhs) / 20.4 (rhs) vs 0.3/0.6. Over the run 10.5k stall lane-cycles are P1 lanes against each other, 10.3k P1 losing to P0, 9.6k P0 losing to P1. k1 m6 on P1 already ends at +12.2 (vs +7), k2 m0 starts +10.8 (vs +5.5). `mst.cw` adds 10–14 stall lane-cycles/tile. Tile 11: k2 m4 ends +39 vs +31: 2+6 = 8 idle.
2. The K loop still absorbs most conflicts; only K-loop idle of all kernels is here: 3 cycles at k4.
3. **(a) tile1, 21 cycles:** 19-cycle issue gap before `mst#0` (label 5 at 0x80002dbc).
4. **(d) tile0, 12 cycles:** first unthrottled load pairs, st 19/23.

ASM diff: loads lines 164/185 `mld.rw.lhs` and 165/186 `mld.cw.rhs` (ref 158/179 `mld.cw.lhs`, 159/180 `mld.rw.rhs`); `mst.cw` at 159/277/294/304; A and B now share stride register s0 (256 B).
Fix: data placement (pad A or B base by 32 B so transposed bank groups differ) or RTL transposed pattern; plus tile-switch schedule.

## C__AxBt: A rw, B cw, C rw — MxK_NxK_MxN.h
Total 16998; first 3767, last 20409; idle **259** (worst 2x2).

| class | mac | idle | #gaps | first |
|---|---|---|---|---|
| steady even tiles | k2 mid/start | 104/7 | 55 | 4341 |
| steady even tiles | k3 mid | 71 | 46 | 4881 |
| M-row start | k2 mid/start, k3 mid | 37/5/5 | 17 | 5899 |
| tile1 | k2 start/mid, k3 mid | 12/3/3 | 4 | 4067 |
| tile0 | k0/k1 mid | 8/4 | 4 | 3768 |
| steady odd, M-row+1 | — | 0 | | |

1. **(d): 229 cycles, ~7.6 per even tile, 0 on odd tiles.** Same double-transposed conflicts as Ct__AxBt (17.6/20.3 stall lane-cycles per lhs/rhs load). In addition the **row-wise C store** of an even N-tile lands in the same banks as the transposed loads: `mst.rw` stalls 30 lane-cycles per even tile (16 vs P1 rhs, 12.6 vs P1 lhs), vs 0 on odd tiles; the k2 loads lose 4.7+6.2 lane-cycles per even tile to the store. Tile 12: k2 m4 ends +36 (GAP 4). The late store also pushes k3 m2 on P0 to mem[+36..+55] (ref +27..+37) → second gap inside k3 (GAP 5): the only kernel with large **k3** idle (71+5).
2. **(a) tile1, 18 cycles:** issue gap before `mst#0`, label 5 at 0x80002dbc.
3. **(d) tile0, 12 cycles.**

ASM diff: loads as Ct__AxBt (164/165, 185/186); `mst.rw` unchanged (159/277/294/304) but conflicts with the transposed loads; scalar: 88/201 `mul t6,t4,s0`, 231 `mul t6,t3,s0`.
Fix: data placement (separate bank groups of C and B^T, and A and B); RTL transposed LSU pattern; tile-switch schedule.

---

## Cross-kernel summary (2x2)
| test | idle at tile switches (tiles 2..63) | total idle |
|---|---|---|
| C__AxB | 36 | 53 |
| C__AtxBt | 122 | 143 |
| Ct__AtxB | 152 | 157 |
| Ct__AxB | 173 | 195 |
| Ct__AtxBt | 176 | 201 |
| Ct__AxBt | 210 | 243 |
| C__AxBt | 229 | 259 |

1. All 7 lose cycles at the same place: k2 (C__AxBt also k3) right after each tile switch. Remainder is startup: tile 0 (4–12) and tile 1 (1–21). The reference has the same instruction structure and port mapping; it works only because it has zero slack (P1 chain ends +31.5, CE00 needs +31).
2. Root cause of the extra cycles: transposed LSU accesses (d), RTL limitation (e): the 4 lanes of a port share one 4-bank group; lanes collide as soon as they drift; ports collide when the other port's stream or the store maps to the same group. Stalls land exactly on the zero-slack loads. Even/odd N-tile differences (C__AxB, C__AtxBt, C__AxBt) come from C and row-wise B tile addresses moving 32 B per N tile; transposed-C kernels (2 KiB/N-tile) lose the same on every tile.
3. LSU policy and asm order make the tile switch fragile (b, a): `lsu_policy_fsm` counts the store as 4 registers so both k2 loads go to P1 in series while P0 holds the store; the store is issued at label 5 before the k2 loads (ref lines 151–154) and at label 8 (ref 268–270). Giving the k2 pair slack removes most of the 36–229 cycles and makes all layouts tolerant of conflicts. Options: RTL dispatch by port occupancy or count a store like a load; asm: issue the store later (K loop has 9–10 cycles slack/mac).
4. Code placement at startup (a): 12–21 cycles in 6 kernels, 1 in Ct__AtxB. First execution of label 5 costs a 19–20 cycle fetch stall (PC-trace verified for C__AtxBt: 0x80002dc0, 19 cycles vs 7 in ref at 0x80002da4); the extra stride/`mul` instructions moved the code. One-time.
5. Ruled out: (c) register allocation; scalar `mul`/`mcfg` (lengthen the scalar part by 1–10 cycles but loads are always queued before the port frees); port imbalance in the K loop.

## Not proven (2x2)
- Fixes not simulated (later store, policy change, base padding, RTL bank pattern); benefit inferred from the zero-slack rule and measured stalls.
- Tile-1 fetch stall PC-confirmed only for C__AtxBt and the reference; others inferred from the same 19–20-cycle issue gap at the same code point (label 5 at 0x80002db8–dc0). L1 vs L2 I-cache miss not checked.
- C__AxB tile-8 idle (5 cycles): likely cold fetch, not traced.
- How a transposed lane loses its 1-cycle stagger: only statistical.
- Reference's two tile-0 idle cycles (3794, 3827): not analysed.
- Why CE00 can sometimes start k2 before the last k2 grant on some lanes: only the empirical ±1 rule.

---

# Part C — shape 1x4


All runs use the current work-vsim RTL, read-only, no rebuild. Cycles and CE00 first/last/valid match `quadrilatero_results.tsv` for all 9 runs. Supporting data: `an/s1x4/out/`.

**Conventions**
- cycle = (t_ps − 100000)/1000
- j = mmacc index. CE00 window of mmacc j = valid cycles [16j, 16j+15]; every mmacc gives exactly 16 CE00 valid cycles.
- tile = 16 mmacc. 1x4 has 64 tiles of 4x16 (16 M-rows × 4 N-tiles). The 2x2 reference has 64 tiles of 8x8 (8 M-rows × 8 N-tiles).
- pos = position of the mmacc inside its tile.
- L0/L3 = lane 0/3; p0/p1 = LSU port.
- act-stall = `act_rready_o & !act_rvalid_i` (lhs operand not readable yet). wgt-stall is the same for rhs.

Idle cycles: C__AtxB 791, C__AtxBt 1108, C__AxB 785, C__AxBt 955, Ct__AtxB 516, Ct__AtxBt 789, Ct__AxB 401, Ct__AxBt 799. Reference: 2.

## 0. What the reference does in the same phase (2x2-C__AtxB, idle 2)
- `mst.rw m8` (line 153) is issued after the first 2 mmacc of the tile.
- mmov writes m8..m11 from −28 to −13 cycles (L0), relative to the end of the pos1 mmacc.
- The 2x2 store reads m8/m9 first, then m10/m11, so it overlaps the mmov. Its register-file read is done at −6 (L0) / −3 (L3).
- The port model puts lhs(2) and rhs(2) after the store both on the other port. The first load behind the store is `mld.cw.lhs m2`, used by pos3. Same in 63/63 transitions.
- Example, tile 5: store on p0 accepted at 5032; mmov 5056–5071; store read-last pulses (`rlast`) 5069, 5070, 5077, 5078; lhs m2 last register write (`wlast`) 5090 (L0) / 5091 (L3); pos3 starts at 5101. That is 11 cycles of slack, no stall.
- TCDM conflict stalls in the reference are 0.

## 1. Common root cause for all 8 kernels: the store→lhs hazard at pos2
All 8 headers have the same structure. Registers are m4/m8 for rhs and m0/m1 for lhs; the store is `m12` in every header; rhs is loaded before lhs. Only `.rw/.cw` and the stride code differ, so the port assignment is identical in all 8.

1. **(b) LSU policy, caused by the shape.** Store=4, rhs=4, lhs=1 registers. Store goes to port X, rhs to port Y, then the balancing FSM ties and sends the lhs **back to X, behind the store**. That lhs feeds the pos2 mmacc, the first one after the store. True for 63/63 stores (`whatif_1x4`); in 2x2 it is the 2nd mmacc after the store.
2. **(a) Placement.** The `mst` waits for `mmov.am m12`, and the LSU lane processes in order (STORE_RF → STORE_MEM → LOAD_MEM). In C__AtxB tile 5 the store is accepted at 5094 and finishes its register read at 5140, holding the port meanwhile. The `mst` is issued ~45 cycles before its data exists.
3. **(c/e) Row-wise C only.** The 1x4 `mst.rw` reads m12..m15 with columns fastest (`rf_addr[1:0]=col_cnt` for {rmul,cmul}=0011). mmov writes m12→m15 one after another, and the scoreboard only releases a register once fully written. So the store cannot finish before m15 is written.
   - Store read done (L0), relative to end of pos1 mmacc: C__AtxB 0.0, C__AxB 0.0, C__AxBt +0.4, C__AtxBt +1.3.
   - `mst.cw` pipelines with the mmov: Ct__AtxB −6.5, Ct__AxB −6.5, Ct__AtxBt −6.0, Ct__AxBt −2.9. Reference: −6.
4. **(e) Lane skew.** Lane 3 is consistently 3 cycles behind lane 0 (store `rlast`, lhs `wlast`; lanes daisy-chained through spill registers). Causes 2–3 one-cycle CE00 bubbles inside pos2.

N-loop averages per transition:

| kernel | store done L0 | pos2 start gap | mid bubbles | act-stall L0/L3 | pos2 total (63 transitions) |
|---|---|---|---|---|---|
| ref 2x2 | −6.0 | 0 | 0 | 0/0 | 0 |
| C__AtxB | 0.0 | 9.7 | 2.8 | 9.7/12.5 | 786 |
| C__AxB | 0.0 | 9.2 | 2.9 | 8.8/11.8 | 773 |
| C__AtxBt | +1.3 | 12.1 | 2.5 | 11.8/14.0 | 912 |
| C__AxBt | +0.4 | 11.4 | 3.0 | 11.2/14.1 | 871 |
| Ct__AtxB | −6.5 | 5.8 | 2.9 | 5.8/8.6 | 512 |
| Ct__AxB | −6.5 | 3.0 | 3.3 | 2.8/5.9 | 393 |
| Ct__AtxBt | −6.0 | 6.0 | 3.2 | 5.8/9.2 | 548 |
| Ct__AxBt | −2.9 | 9.7 | 2.1 | 9.5/11.5 | 706 |

The row-epilogue transitions (label 8 → loop `1:`) behave the same.

Extra store time from TCDM conflicts (d), conflict cycles per store: `mst.rw` 4.4–6.9 in `Bt` kernels vs 1.2 in C__AtxB/C__AxB; `mst.cw` 3.2–5.0. Address-dependent: pos2 idle varies with M-row mod 4.

**Where the fix goes**
- **Asm option 1 (recommended).** Move the `mcfgn s11 / mst / mcfgn t4` triple after the first rhs/lhs load pair of loop `6:` (and of loop `1:` for the row epilogue); needs one peeled iteration. Port model then gives what the reference has: first load behind the store is a 1-register lhs used by pos3, 63/63. Estimated ready at ~+12 vs needed at +16, so ~0 idle. Not simulated.
- **Asm option 2.** Only swap to lhs-first after the store. The 4-register rhs of pos3 then lands behind the store. Estimate: ~4–5 cycles per transition left for C kernels, ~0 for Ct.
- **RTL.**
  - `quadrilatero_controller.sv` `lsu_policy_fsm`: don't count a store still waiting on the scoreboard as balanced work, or keep loads off a port whose head is such a store.
  - Or `quadrilatero_lsu_lane.sv`: let loads bypass a store stuck in STORE_RF.
  - For C kernels: make mmov write m12..m15 row-interleaved when CMUL=4 (lane-controller move counters), or release the scoreboard per row. Worth ~6.3 cycles per transition, ~395 cycles per C kernel.

**Header lines**

| kernel (header) | N-loop `mst` | loads after it (rhs, lhs) | row-epilogue `mst` | loop `1:` loads |
|---|---|---|---|---|
| C__AtxB (KxM_KxN_MxN) | 152 | 157, 158 | 269 | 43, 44 |
| C__AtxBt (KxM_NxK_MxN) | 159 | 164, 165 | 277 | 49, 50 |
| C__AxB (MxK_KxN_MxN) | 157 | 162, 163 | 274 | 48, 49 |
| C__AxBt (MxK_NxK_MxN) | 158 | 163, 164 | 276 | 48, 49 |
| Ct__AtxB (KxM_KxN_NxM) | 154 | 159, 160 | 272 | 44, 45 |
| Ct__AtxBt (KxM_NxK_NxM) | 159 | 164, 165 | 277 | 49, 50 |
| Ct__AxB (MxK_KxN_NxM) | 159 | 164, 165 | 277 | 49, 50 |
| Ct__AxBt (MxK_NxK_NxM) | 159 | 164, 165 | 277 | 49, 50 |

Asm diff for this phase:
```
2x2 KxM_KxN_MxN (reference)                1x4 KxM_KxN_MxN
151 "5:"                                   150 "5:"
153 mst.rw m8,(s10),t0      -> p0          152 mst.rw m12,(s10),t0      -> pX
156 "6:"                                   155 "6:"
158 mld.cw.lhs m0,(s4),s0   -> p1          157 mld.rw.rhs m4,(s5),t0    -> pY
159 mld.rw.rhs m4,(s5),t0   -> p1          158 mld.cw.lhs m0,(s4),s0    -> pX  BEHIND STORE
166 mmacc acc0,m4,m0  (pos2, no wait)      165 mmacc acc0,m4,m0  (pos2, waits for m0)
```

## 2. Shape cost vs layout cost (1x4 C__AtxB vs reference)
C__AtxB has 791 idle cycles: 786 at pos2 (63 × 12.5) and 5 at tile-0 startup (reference 2).
- **Steady state costs nothing.** No idle at pos ≥ 3, even though 1x4 loads 5 registers per mmacc and the single-port rhs load takes exactly 16 cycles, the length of one mmacc.
- **~6.2 cycles per transition (~390 total) come from the shape's port placement plus lane skew.** Ct__AxB, which has no store-order penalty, measures exactly this: 393/63.
- **~6.3 cycles per transition (~395) come from row-wise store order vs mmov order** (shape plus C layout).
- Other shape effects not showing as idle in C__AtxB: every 1x4 layout has non-zero TCDM conflicts (reference 0), and 1x4 runs 15 row epilogues instead of 7.

## 3. Per kernel
Classes: **A** = pos2 store/lhs hazard; **B** = first mmacc of a new M-row; **C** = steady state, pos ≥ 3; **D** = N-tile pos0/1; **E** = tile-0 startup. During every A gap the controller is stalled by the scoreboard on the following mmacc (WAR on m0) — a consequence; the cause is the CE waiting for lhs data.

**C__AtxB** (total 17524, first 3773, last 20947, idle 791)
- A 786 (N-loop 599, row epilogue 187), E 5.
- Tile 5: gap 5141–5150 (10 cycles). Store on p0, register read ends 5137–5140; lhs m0 behind it, `wlast` L0 5149 / L3 5152; act-stall L0 5140–5149, L3 5140–5152. Skew bubbles 5156–5157, 5160.
- Classification: (b)+(a)+(c/e)+(e). Fix: §1, lines 152/157–158 and 269/43–44, plus the RTL changes.

**C__AtxBt** (total 17851, first 3777, last 21268, idle 1108)
- A 912, C 170, D 15, E 11.
- Tile 5: 5184–5196 (13 cycles); store read 5180–5183; lhs `wlast` L0 5195 / L3 5198. Skew bubbles 5200, 5203, 5206. Steady-state bubbles 5258, 5323, 5388 (pos 5, 9, 13).
- A: store has 4.4–5.9 conflict cycles (d).
- C (d): once every 4 mmacc, one `mld.cw.rhs` takes 6.0 TCDM conflict cycles (vs 0.19 for the other 592 loads), giving exactly one L3 wgt-stall cycle (170 cases). In 72% of those stall cycles the same lane on the other port was granted.
- Fix: A via §1 (lines 159/164–165, 277/49–50). C needs RTL or data layout: TCDM interleaving, padding of B's column-wise stride, decoder `rot_k`, or a rhs load that is not single-port critical.

**C__AxB** (total 17516, first 3775, last 20943, idle 785)
- A 773, C 4, E 8.
- Tile 5: 5150–5158 (9 cycles); store read 5146–5149; `mld.rw.lhs` `wlast` 5157 / 5160. Skew bubbles 5162, 5165, 5168.
- Same diagnosis as C__AtxB; row-wise vs column-wise lhs makes no difference (−0.5 cycle).
- Fix: §1, lines 157/162–163, 274/48–49.

**C__AxBt** (total 17695, first 3767, last 21105, idle 955)
- A 871, B 60, D 1, E 23.
- A: tile 5, 5180–5190 (11 cycles); store has 6.9 conflict cycles.
- B (a): row 1, 4879–4881 and 4887; wgt-stall L0 4878–4880, L3 4881–4883. The row-start `mld.cw.rhs m4` (line 252) is accepted only 18 cycles before the previous CE end; other kernels have 25–30. Cause: the row epilogue has `mul t6,t4,s0` (line 200), `mul t6,t3,t0` (228), `mul t6,t3,s0` (230), each followed by a dependent `add` that stalls 5 cycles in the pc trace. Last mmacc issue → `mcfgm` takes 34 cycles vs 23 in C__AtxB. Cost: 4 cycles × 15 rows.
- Fix: A via §1 (lines 158/163–164, 276/48–49). B: hoist the loop-invariant products out of the loop, or issue lines 252–253 before the pointer arithmetic.

**Ct__AtxB** (total 17243, first 3753, last 20652, idle 516)
- A 512, D 1, E 3.
- Tile 5: 6 cycles (5110–5115). `mst.cw` reads at 5088, 5093, 5098, 5103, pipelined with mmov (5081–5096). `mld.cw.lhs` `wlast` L0 5114 / L3 5115. Skew bubble 5119.
- (b)+(a)+(e). Column-wise lhs behind a column-wise store costs ~2 cycles more than in Ct__AxB (store conflicts 4.3 vs 3.2).
- Fix: §1, lines 154/159–160, 272/44–45.

**Ct__AtxBt** (total 17533, first 3777, last 20949, idle 789)
- A 548, C 175, D 55, E 11.
- Tile 5: pos1 5146–5147 and 5155: wgt-stall because the column-wise rhs load into m8 competes with `mst.cw`. pos2 5162–5164: store read 5138–5155; lhs `wlast` 5163 / 5165. Skew bubbles 5168, 5173. Steady-state bubbles 5225, 5290, 5355.
- C/D are (d), same as C__AtxBt. Pos2 idle varies by row (5/18/7).
- Fix: A via §1 (lines 159/164–165, 277/49–50); C/D need RTL/layout.

**Ct__AxB** (total 17148, first 3781, last 20565, idle 401; best 1x4)
- A 393, E 8.
- Tile 5: 5148–5149; store read 5126–5139; `mld.rw.lhs` `wlast` L0 5148 / L3 5152; then 5153 and 5156–5158.
- The clean measurement of (b)+(a)+(e): 6.2 cycles per transition.
- Fix: §1, lines 159/164–165, 277/49–50.

**Ct__AxBt** (total 17540, first 3767, last 20949, idle 799)
- A 706, B 48, C 1, D 21, E 23.
- Tile 5: pos1 5152 (wgt-stall); pos2 5163–5170 (store read 5145–5159, at −2.9 due to 3.6 conflict cycles; lhs `wlast` 5169 / 5170); skew bubble 5176.
- B (a): row-epilogue `mul` at lines 198, 201, 231. Row-start rhs load at −18.8 vs −25..−30 elsewhere; 3.2 cycles × 15 rows.
- Fix: A via §1 (lines 159/164–165, 277/49–50); B by hoisting those muls or issuing lines 253–254 earlier.

## 4. Cross-kernel patterns (1x4)
1. ~99% of the shape-specific loss is the store blocking the port that the balancing FSM then gives to the 1-register lhs of pos2: 63/63 transitions, 6.2–14.5 cycles each.
2. Row-wise C kernels pay ~6 cycles more per transition than column-wise C, because the interleaved `mst.rw` cannot overlap the sequential mmov.
3. Column-wise B causes TCDM conflicts: periodic 1-cycle wgt bubbles in AtxBt (170/175 cycles) and slower stores.
4. AxBt kernels have three 5-cycle `mul` stalls in the row epilogue.
5. The 3-cycle lane skew adds ~3 cycles to every exposed dependency chain.

## 5. Not proven (1x4)
- Asm fixes evaluated only with the port model (100% match on observed ports) plus measured latencies; not simulated.
- TCDM bank index and winning requester not logged, so the bank mapping behind the period-4 column-wise-rhs conflicts and the M-row mod 4 dependence is unproven.
- Not established why AxBt's column-wise rhs (~4 conflict cycles on every load) causes no steady-state bubbles while AtxBt's (6 on one load in four) does.
- Mid-pos2 bubbles attributed to lane skew; propagation through the systolic array to CE00 not traced.
- Origin of the lane skew inferred from RTL plus the constant +3 cycles, not instrumented on lanes 1 and 2.
- Tile-0 startup gaps (3–23 cycles) not analysed in detail.

---

# Part D — shape 4x1


Scope: the 8 kernels `widening2x-hp-matmul-4x1-{C,Ct}__{AtxB,AtxBt,AxB,AxBt}` (M=N=64, K=128), on the RTL currently in `work-vsim`. Reference: `widening2x-hp-matmul-2x2-C__AtxB`. All 9 re-simulated; totals, first/last CE00 valid and idle match `quadrilatero_results.tsv`. Per-gap data: `an/s4x1/gaps_<kernel>.tsv`, `an/s4x1/tables.txt`.

## 0. Method
- Probes: controller handshake, `ctrl_ready`/`sb_ctrl_ready`, `eu_valid/ready`, `lsu_valid_o/ready_i`, LSU commits, `sa_mac/move valid/ready`, CE00 `fpu_in_valid`. Per lane and LSU port: `data_req_o/data_gnt_i/data_we_o`, `we_o`, `rf_done`, `commit_valid_o`. For lane 0, the per-register scoreboard of all 16 banks (who owns each m-register every cycle: SAw = SA weight port, SAd = SA data port, SAacc = mmov, LR0/LW0 = LSU port 0 read/write, LR1/LW1 = port 1). A second probe recorded Snitch core1 instruction fetch.
- Gap attribution, per CE00 idle gap: find the load whose last register-file write lands within gap_end-2..gap_end+1; map it to an instruction (per lane a port's commits come in instruction order); measure on lane 0 the **port-wait** (previous instruction's commit on the same port minus the time this load got its registers), **dur** (commit minus max(register ownership, port free)) and **denied** (sum over the 4 lanes of the port of `req & !gnt` cycles = TCDM conflicts).
- Phases: each N-tile has 16 mmaccs k0..k15. P2 = start of k2 (first mmacc after the `mst` of the previous tile, issued between k1 and k2, label `5:`/`8:`). P3 = inside k2/k3. P4 = k0/k1. P5 = k4..k15. P1 = one-off at row0/n1.

## 1. What "perfect" looks like (reference 2x2-C__AtxB)
- Registers: A=m0-1/m2-3 (2 regs each), B=m4-5/m6-7, C=m8-11. Every mld loads 2 regs = 8 rows. A and B of one mmacc go to different ports in parallel. Example lane 0: `Am2@P0[4250->4259] Bm6@P1[4251->4259] ... Am0@P1[4298->4307] ST m8@P0[->4311] Bm4@P1[4299->4315] Am2@P0[4314->4322] Bm6@P1[4315->4323]`.
- Per-load (lane 0): A 9.2 cycles / 0.3 denied; B 8.2 / 0.7; B queued behind the store on the same port: 14.
- Register occupancy for m0 in steady state: LSU write 9.5 + SA hold 22.5 = 32 cycles = 2 mmaccs. The SA holds the register ~6 cycles longer than the 16 it needs, so a load can be ~6-7 cycles late without stalling the CE. This slack absorbs the tile-boundary store and TCDM conflicts.
- Result: idle 2 (two one-cycle bubbles with no load commit nearby). The label-5 I$ miss also happens (5-cycle fetch stall at 0x80002dc0, cycle 4034) but the mmacc queue hides it. mmacc issue leads CE start by a median of 40 cycles.

## 2. What the 4x1 shape costs (4x1-C__AtxB vs reference)
`matmul_4x1_KxM_KxN_MxN.h` is the reference code line for line; only register numbers (A m0-3/m4-7, B m8/m9, C m12-15) and `RMUL_4, CMUL_1` change. So 4x1-C__AtxB minus reference (idle 296 vs 1) is the pure shape cost.

Mechanism (proven from the lane-0 scoreboard and LSU counters):
1. **One A load = 4 registers = 16 rows on ONE LSU port.** `mld.cw.lhs` with RMUL_4 has `lsu_instr.cmul = mcfg.rmul = 3`, so 4 column-chunks x 4 rows. B is 1 register = 4 rows. Per 16-cycle mmacc one port must deliver 16 rows; the reference needs 8 rows on each of two ports.
2. **Non-transposed lhs loads write the 4 registers interleaved** (`quadrilatero_lsu_lane.sv rf_signals`: `rf_addr[1:0] = rf_col_cnt_q` for {rmul,cmul}=0011: m0r0,m1r0,m2r0,m3r0,m0r1,...). The SA also reads them interleaved (lane 0 releases SAd m0..m3 one cycle apart at the end of the mmacc). No per-register chaining, so the load for mmacc k+2 can only start when mmacc k has finished with all 4 registers. Measured m0 cycle: LSU write 15.1 + SA hold 17.5 = 32, **slack 0-1 cycle vs ~6-7 in the reference**. Average A-load duration 17.0 cycles vs a 16-cycle consumer.
3. **The LSU demux puts A_k and B_k on the same port** (popcounts 4 and 1). Steady: `Am4@P0[4234->4250] Bm8@P0[4253->4257] Am0@P1[4250->4266] Bm9@P1[4269->4273]`. B_k only starts after A_k, so any A delay is passed to B.

Consequence: steady state (k4..k15) just keeps up (1 idle cycle in 4x1-C__AtxB); every perturbation shows as CE idle.
- **Tile-boundary store** (P2). `mst m12-15` = 16 RF reads + 16 memory writes; port occupancy 24 cycles vs 20.5 in the reference; issued right before the k2 loads. Two outcomes alternating per tile with the demux state: (i) B_k2 queued behind the store on the same port (port-wait 11.5, ~3 idle cycles); (ii) A_k2 on the other port runs while the store's memory writes happen and gets 18 denied grants: 19.5 instead of 16-17 cycles, ~3.5 idle cycles.
- Over the run, A loads overlapping a store on the other port take 19.2 vs 17.0 cycles (denied 10.4 vs 3.0).

Example gap 4334-4337 (row0 n2 k2), lane 0: SAd releases m0-3 at 4314-4317; A m0-3 load on P0 LW0 4314->4336 with P0 granted 3 of 4 lanes most cycles; in parallel `mst m12` on P1 (LR1 m12 4309-4312, m13 4313-4316, memory writes until ~4329); B m8 on P1 owned from 4317, waits for the store, commits 4336; SA takes m0..m3 at 4333-4337 and m8 at 4337; CE resumes 4338. Reference same phase: `ST m8@P0[->4311]`, `Bm4@P1[4299->4315]` is 16 cycles but needed only at 4317: no gap.

Shape cost total = 295 cycles; floor for every 4x1 layout.

**Where the fix goes (shape).**
- RTL, any of: (a) `quadrilatero_controller` `lsu_policy_fsm` balances by popcount of registers, not by occupancy; split a 4-register lhs load into two 2-register sub-loads on both ports (decoder/controller) to restore the 2x2 per-port load (8 rows). (b) Make non-trans lhs LSU write order and SA read order register-major (`quadrilatero_lsu_lane` rf_addr mapping + `quadrilatero_lane_controller` act counter) so m0 can be handed over after 4 rows instead of 16. (c) Put B and A of the same mmacc on different ports.
- Assembly (untested idea): split every `mld.*.lhs` (4x1 header lines 12, 25, 43, 59, 99, 118, 157, 178, 245, 262) into two RMUL_2 loads (m0-1 and m2-3, second base +8 elements along M) wrapped in `mcfgm ...,RMUL_2` / `mcfgm ...,RMUL_4`. mmacc captures mcfg at decode so it should be unaffected. Not verified: register mapping and extra issue cost.

## 3. Per-kernel analysis
Idle = (last-first+1) - 16384. Δ is against 4x1-C__AtxB (shape floor). All 8 kernels share the asm skeleton; layouts differ only in mld/mst flavour (rw/cw) and some scalar `mul/slli` stride computations. Scalar changes never put the core on the critical path: apart from P1, 0 slot-start gaps had the mmacc not yet issued; mmacc issue leads CE start by a median 31-35 cycles.

**P1 one-off, common: proven fetch stall.** The first execution of label `5:` stalls Snitch fetch at PC 0x80002dc0 (`inst_ready_i=0`, controller `instr_valid_i=0`): 19 cycles in C__AtxBt, C__AxB, C__AxBt, Ct__AtxBt, Ct__AxB, Ct__AxBt (e.g. C__AtxBt cycles 4056-4074; CE then runs dry 4084-4107, 24 cycles). In C__AtxB / Ct__AtxB the stall is only 5/7 cycles (same as the reference's 5); their 9-cycle one-off is the first `mst` blocking B m8 on the same port (port-wait 17-18). Fix: warm the I$ or align/compact the label-5 code. Not a quadrilatero issue; the reference hides it with its deeper queue.

### 3.1 4x1-C__AtxB (KxM_KxN_MxN) — total 17031, first 3773, last 20452, idle 296 (Δ 0, shape floor)
| phase | cycles | #gaps | cause | avg port-wait / dur / denied |
|---|---|---|---|---|
| P1 row0/n1 k2 | 9 | 1 | B m8 queued behind first mst on P1 | 17 / 7 / 1 |
| P2 k2 start | 202 | 62 | A m0-3 slow while mst writes on other port: 109 (31 gaps); B m8 behind mst same port: 93 (31 gaps) | 1.5/19.5/18 ; 11.5/6.5/5.5 |
| P3 inside k2/k3 | 78 | 78 | B waited for A same port (46), B nominal zero slack (32); all 1-cycle | 1.7/5/3.3 ; 0/4.5/2.4 |
| P4 k0/k1 | 6 | 6 | nominal, zero slack (row 0 start) | |
| P5 k4..k15 | 1 | 1 | B zero slack | |
- Examples: 4334-4337 (§2). 4595-4597 (n3 k2): B m8 on P0 owns from 4578, waits for `mst` on P0 until 4590, commits 4596.
- P3 1-cycle bubbles (e.g. 4361 = k3 offset 7): all registers of the running mmacc are SA-owned in lane 0; the bubble coincides with the last commit (lane 3, port 1, B m8) of the next B load, ~2-3 cycles after handover (systolic skew).
- Diagnosis: (c)+(b) structural zero slack from the 4-register A load on one port; (a)/(b) the tile-boundary `mst` (line 152, and lines 269/286 at the M-row change) shares/contends with the k2 loads.
- vs reference, label 5: 4x1 lines 150-158 `5: mcfgn s11..; mst.rw m12,(s10),t0; mcfgn t4..; 6: mld.cw.lhs m0,(s4),s0; mld.rw.rhs m8,(s5),t0` vs ref lines 151-159 identical with `mst.rw m8` / `mld.rw.rhs m4`. Same order; only the load size differs (A 16 rows vs 8), which removes the slack.
- Fix: §2. For the boundary: let a short B load bypass a pending store on the port, or account for store length in `lsu_policy_fsm`. Asm alternative (untested): move the `mst` after the k2 `mld.rw.rhs m8` by peeling the first iteration of loop `6:`.

### 3.2 4x1-C__AtxBt (KxM_NxK_MxN) — total 17087, first 3781, last 20503, idle 339 (Δ +43)
Layout change: B column-wise → `mld.cw.rhs m8/m9,(..),s1`, s1 = ceil(K/2)*4 = 256 B (lines 19, 32, 50, 66, 107, 126, 165, 186, 254, 271): transposed LSU access (`is_trans=1`, one memory row per lane, rot_k from stride bits).
| phase | cycles | #gaps | cause | avg |
|---|---|---|---|---|
| P1 | 24 | 1 | fetch stall 19 cyc at label 5 (I$) | |
| P2 | 185 | 61 | B behind mst same port 140 (46); A slow during mst 45 (15) | 11.7/6.3/4.2 ; 1/20/18 |
| P3 | 110 | 94 | B waited for A 46; A slow (TCDM) 33; B zero slack 31 | 3/4.3/3.4 ; 1.9/19.9/19.6 |
| P4 | 14 | 13 | mixed, 5 cycles without nearby load commit | |
| P5 | 6 | 4 | B (cw) slow (denied 10.5) | |
- Load stats vs 4x1-C__AtxB: A dur 17.5 vs 16.6, denied 4.9 vs 3.0; A during store 19.0 vs 18.6, denied 12.7 vs 10.4; B 4.15 vs 4.26, denied 2.8 vs 1.8. The cw B load itself is not slower; it adds TCDM conflicts to concurrent A loads.
- Example 4364-4366 (n2 k2): B m8 on P1 owned 4347, behind `mst`, port-wait 12, commit 4365.
- Diagnosis: shape floor + (d) more bank conflicts from transposed B (+1.9 denied per A load) + P1 I$ (+15). Of +43: ~+15 P1; rest P2/P3 variation (P2 −17, P3 +32, P4 +8, P5 +5). Fix: as 3.1; P1: I$ warm-up.

### 3.3 4x1-C__AxB (MxK_KxN_MxN) — total 17299, first 3771, last 20720, idle 566 (Δ +270)
Layout change: A row-wise → `mld.rw.lhs m0/m4,(..),s0`, s0 = 256 B (lines 17, 30, 48, 64, 104, 123, 162, 183, 250, 267): transposed LSU path (each lane reads one M-row, 4 rows of stride 256 B per beat). Writes register-major (m0 complete after ~6 cycles: lane-0 LW m0 6.2 vs 15.1 in 3.1). The whole 16-row load still occupies one port.
| phase | cycles | #gaps | cause | avg |
|---|---|---|---|---|
| P1 | 7 | 1 | fetch stall 19 (partly hidden) / B behind first mst | |
| P2 | 304 | 32 | **every 2nd tile ~10 cycles**: B m9 slow (dur 8, denied 15) 160 (16 gaps); B m8 behind mst (port-wait 18) 144 (16) | 0/8/15 ; 18/6/10 |
| P3 | 218 | 102 | A zero slack 85; B waited for A 81; A slow 16 (dur 28, **denied 51**); A waited for B 16 (dur 23, denied 32); no-commit 18 | |
| P4 | 32 | 14 | mixed | |
| P5 | 5 | 3 | A zero slack | |
- Load stats: A dur 15.9, denied **6.0** (vs 3.0); A during store 17.2, denied **11.0**, single loads up to 51; B denied 2.7.
- Examples: 4353-4362 (n2 k2): B m9 on P0 takes 8 cycles with 15 denied. 4619-4627 (n3 k2): B m8 on P0 waits 18 behind `mst`. 4631: A m3 on P1, dur 28, 51 denied.
- Diagnosis: shape floor + (d) the rw (transposed) A load collides in the TCDM with the concurrent store and B loads: twice the denied grants in steady state, 4-5x in the boundary window. k2-start gap grows ~3 → 9-10 cycles per tile (+102 P2, +140 P3). Port-wait behind `mst` longer: 18 vs 11.5.
- vs 4x1-C__AtxB (lines 17-23 vs 10-12): `addi/sll/addi/add/srl/slli s0` stride, `mld.rw.lhs` instead of `mld.cw.lhs`, `slli s8,t5,2` instead of `mul s8,t5,s0`, `mul t6,t3,s0` at line 228. Scalar changes not critical.
- Fix: data layout: store A as KxM (At), a 270-cycle win measured. Otherwise RTL: transposed-access bank de-conflicting. `quadrilatero_decoder` picks `rot_k` only from `rs[1][3:2]` (stride 256 → rot_k=2); the rotation only acts within one port's 4 lanes and ignores the other port and the store. Or pad the A row stride (e.g. 256+16 B) so rows map to different banks (untested; bank mapping not verified).

### 3.4 4x1-C__AxBt (MxK_NxK_MxN) — total 17866, first 3767, last 21275, idle 1125 (Δ +829; slowest C kernel)
Both operands transposed: `mld.rw.lhs` A and `mld.cw.rhs` B, both with stride s0 = 256 B (lines 17-18, 30-31, 48-49, 64-65, 105-106, 124-125, 163-164, 184-185, 252-253, 269-270).
| phase | cycles | #gaps | cause |
|---|---|---|---|
| P1 | 19 | 1 | fetch stall 19 at label 5 |
| P2 | 406 | 59 | **every 4th tile (n3, n7, n11, n15): 14 cycles**, A slow (dur 29, **denied 55**) 224 (16); B behind mst 182 (43; port-wait 11, dur 10, denied 16) |
| P3 | 362 | 176 | B waited for A 194; B zero slack but slow (dur 6, denied 10.7) 144; A 23 |
| P4 | 137 | 49 | A slow (dur 22.6, denied 32) 90; no-commit 24; B 20 |
| P5 | 201 | 201 | **steady state**, 1-cycle at k7/k11/k15 offset 6 (62 each) + others: B waited for A (dur 6.1, denied 11) |
- Load stats: A dur **19.0**, denied **20.0** per 64 requests (vs 16.6/3.0); A during store 20.9/25.1; B dur **6.9**, denied **11.4** per 16 requests (vs 4.3/1.8).
- Examples: 4645-4658 (14 cycles, n3 k2): A m3 on P1, own 4628, commit 4659, 55 denied. 4472 (k7 offset 6): B m8 on P1 behind A, dur 6, 11 denied.
- Diagnosis: shape floor + (d) both operands use the transposed path with the same 256 B stride, so the two ports' 8 lanes hit the same TCDM banks every cycle. Even in steady state A (19 cycles) no longer fits its 16-cycle window, and B (6-7 cycles behind A on the same port) adds to it. Only layout with sizeable P5 idle (201). The every-4th-tile 14-cycle P2 gap repeats with the period of the demux state; exact reason not derived.
- Fix: data layout (At and/or B row-wise) or RTL bank-aware rotation/skew across the two LSU ports. Shape fixes (§2) would also restore slack (2 ports x 8 rows).

### 3.5 4x1-Ct__AtxB (KxM_KxN_NxM) — total 16984, first 3753, last 20392, idle 256 (Δ −40)
C column-wise: `mst.cw m12,(s10),t0`, t0 = M*4 (lines 141, 154, 272, 289, 299), plus `mul t6,t4,t0` C-pointer arithmetic.
| phase | cycles | #gaps | cause |
|---|---|---|---|
| P1 | 9 | 1 | B behind first mst (fetch stall only 7) |
| P2 | 84 | 33 | A slow during mst (dur 21, denied 17) 80 (32 gaps, every 2nd tile, 2-3 cyc); 4 no-commit |
| P3 | 152 | 107 | B waited for A 106 (61); B zero slack 45 |
| P4 | 11 | 9 | zero slack / no-commit |
- Store occupancy per port: 22.0 vs 24.1 for `mst.rw`. Example 4311-4312 (n2 k2): A m0-3 on P0, dur 21, 17 denied.
- Diagnosis: same shape mechanism; transposed C store has slightly shorter port occupancy and the B-behind-store case vanishes in P2 (0 vs 93 cycles); part moves to P3 (+74). Net −40 vs C__AtxB. Fix: as 3.1.

### 3.6 4x1-Ct__AtxBt (KxM_NxK_NxM) — total 16987, first 3781, last 20401, idle 237 (Δ −59; best 4x1)
| phase | cycles | #gaps | cause |
|---|---|---|---|
| P1 | 23 | 1 | fetch stall 19 at label 5 |
| P2 | 0 | 0 | |
| P3 | 190 | 128 | B waited for A same port, 1-2 cycles each (port-wait 2, dur 5, denied 5) |
| P4 | 18 | 16 | zero slack (row starts) |
| P5 | 6 | 4 | B slow |
- Loads: A 17.4/5.1, during store 18.5/12.0; B 4.3/2.6. Example 4372-4373 (n2 k2 offset 5): B m9 on P0 behind A, port-wait 2.
- Diagnosis: shape floor only; no k2-start gaps with this store/load mix. Remaining: B_k behind A_k on the same port (b/c) and P1 I$ (+14 vs 3.1). Without P1 ~214. Fix: I$ warm-up; LSU policy (B on the other port from A).

### 3.7 4x1-Ct__AxB (MxK_KxN_NxM) — total 17273, first 3777, last 20687, idle 527 (Δ +231)
| phase | cycles | #gaps | cause |
|---|---|---|---|
| P1 | 22 | 1 | fetch stall 19 at label 5 |
| P2 | 201 | 59 | B behind mst 144 (32; port-wait 10, dur 9.5, denied 10.5); A slow 57 (27; dur 19, denied 16) |
| P3 | 240 | 130 | B waited for A 108; **48 cycles without load commit nearby**; B/A zero slack 66; A slow 18 (denied 35) |
| P4 | 59 | 45 | **42 cycles without load commit nearby** (1-cycle bubbles at k0/k1) |
| P5 | 5 | 3 | A zero slack |
- Loads: A 15.9/5.9, during store 17.8/13.9; B 4.4/2.5. Example 4365-4370 (n2 k2): B m8 on P1 behind `mst.cw`, port-wait 10, dur 11.
- Diagnosis: as 3.3 (transposed A + TCDM conflicts with store/B, Δ +231). Plus 90 one-cycle bubbles with no load commit within ±2 cycles; cause not proven. Fix: as 3.3.

### 3.8 4x1-Ct__AxBt (MxK_NxK_NxM) — total 17897, first 3767, last 21308, idle 1158 (Δ +862; slowest of all)
| phase | cycles | #gaps | cause |
|---|---|---|---|
| P1 | 24 | 1 | fetch stall 19 at label 5 |
| P2 | 340 | 62 | **every tile ~5.5 cycles**: B behind mst same port (port-wait 11.4, dur 9, denied 11.5) |
| P3 | 547 | 276 | B zero slack but slow (dur 6, denied 10.7) 239; B waited for A 183; B behind store 60; A slow (dur 24, denied 34) 58 |
| P4 | 78 | 51 | B waited for A 35; A/B slow 23 |
| P5 | 169 | 169 | steady 1-cycle bubbles, B waited for A (dur 6.1, denied 11.1) |
- Loads identical to 3.4: A 19.0/20.0, B 6.75/10.6. Example 4385-4390 (n2 k2): B m8 on P1 owned 4368, behind `mst.cw` (port-wait 12), dur 9, 12 denied.
- Diagnosis: as 3.4 (both operands transposed, same 256 B stride, heavy TCDM conflicts) plus the store. Versus 3.4 the distribution moves: every tile has a 5-6 cycle P2 gap instead of a 14-cycle one every 4th tile; P3 +185. Net +33 vs C__AxBt. Fix: as 3.4.

## 4. Cross-kernel summary (4x1)
| kernel | idle | P1 | P2 | P3 | P4 | P5 | Δ vs 4x1-C__AtxB |
|---|---|---|---|---|---|---|---|
| C__AtxB | 296 | 9 | 202 | 78 | 6 | 1 | 0 |
| C__AtxBt | 339 | 24 | 185 | 110 | 14 | 6 | +43 |
| C__AxB | 566 | 7 | 304 | 218 | 32 | 5 | +270 |
| C__AxBt | 1125 | 19 | 406 | 362 | 137 | 201 | +829 |
| Ct__AtxB | 256 | 9 | 84 | 152 | 11 | 0 | −40 |
| Ct__AtxBt | 237 | 23 | 0 | 190 | 18 | 6 | −59 |
| Ct__AxB | 527 | 22 | 201 | 240 | 59 | 5 | +231 |
| Ct__AxBt | 1158 | 24 | 340 | 547 | 78 | 169 | +862 |

1. **Shape (all 8, ~240-300 cycles):** (c)+(b)+(e). A 4-register lhs load is 16 rows on one LSU port with register-interleaved write/read order: no chaining, A-register cycle 15+17=32 with ~0 slack (reference 9.5+22.5 with ~6-7 slack). The demux puts B_k behind A_k on the same port. Every tile-boundary `mst` (16 rows, 21-25 cycle port occupancy) costs 3-6 idle cycles per tile (64 tiles), either by delaying B behind it on the same port or by TCDM conflicts slowing A on the other port. Fix in RTL (LSU policy/splitting, register-major lhs order) or asm (split A loads with RMUL_2; untested).
2. **A row-wise (AxB, AxBt: +230..+860):** (d). `mld.rw.lhs` takes the transposed LSU path (lane = memory row, stride 256 B). Denied grants per A load 3 → 6 (AxB) / 20 (AxBt), up to 51-55 during the boundary store. k2-start gap grows to 9-14 cycles.
3. **B column-wise:** alone (AtxBt) +43, ~15 from P1. Combined with A row-wise (AxBt), B loads take 6.9 instead of 4.3 cycles (11 of 16 denied); only case with steady-state (P5) idle (169-201).
4. **C column-wise:** ±(33..102) cycles, mostly redistribution between P2 and P3. `mst.cw` occupies the port ~2 cycles less (22 vs 24); with AtxB/AtxBt it removes the B-behind-store P2 case.
5. **P1** one-off 19-cycle instruction-fetch stall at label `5:` 0x80002dc0 costs 19-24 cycles in 6 of 8 kernels. The reference has the same miss (5 cycles) but hides it.
6. **Not a cause (checked):** scalar instructions (`mul`/`slli`/`mcfg*`) and controller scoreboard stalls. Outside P1, 0 CE gaps had the next mmacc not yet issued; mmacc issue leads CE start by median 31-35 cycles.

## 5. Not proven (4x1)
- TCDM bank mapping: denied grants measured (`req & !gnt` per lane/port) but the interconnect was not probed, so which master/bank each conflict is with, and whether padding or another `rot_k` removes them, is unproven.
- One-cycle bubbles with no load commit within ±2 cycles (1-48 per kernel; 90 in Ct__AxB): believed to come from lanes 1-3 or SA-internal handshakes, not probed.
- P3 one-cycle bubbles attributed to a B load rely on that load's last-lane commit coinciding; the back-pressure path from lane 3 to CE00 not traced.
- Why worst P2 tiles repeat every 2nd/4th tile (AxB, AxBt): consistent with the `lsu_policy_fsm` state period, exact port sequence not derived.
- All proposed fixes untested (asm A-load split with RMUL_2, moving `mst` after the k2 B load, stride padding, RTL changes).
- Fetch stall length: proven fetch stall at 0x80002dc0; cold I$ miss vs refill contention, and why 19 vs 5-7 cycles across binaries, not investigated.
