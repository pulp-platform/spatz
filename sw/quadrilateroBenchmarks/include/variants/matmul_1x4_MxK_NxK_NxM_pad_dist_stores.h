#ifndef CT_PAD_B
#define CT_PAD_B 0
#endif

#ifndef AB_PAD_B
#define AB_PAD_B 0
#endif

void __attribute__ ((noinline)) FUNC_NAME(void* addrA,void* addrB, void* addrC, int K, int N, int M, int widening)
{
    asm volatile(  

        // 1. Data Types Configuration
        "mmac.dt %[dt_typeC], %[dt_typeA], %[dt_typeB] \n\t"
        "add  s1, x0, x0               \n\t"   // C store queue empty
        "mcfgm t3, %[M], %[rmul]    \n\t"
        "mcfgn t4, %[N], %[cmul]    \n\t"
        "mcfgk t5, %[K]             \n\t"   // t5 = first block depth
        "addi   t6, x0, 1           \n\t"   // Compute strideA = strideBt = ceil(K / 2^widening) * 4
        "sll    t6, t6, %[widening] \n\t"
        "addi   t6, t6, -1          \n\t"
        "add    s0, %[K], t6        \n\t"
        "srl    s0, s0, %[widening] \n\t"
        "slli   s0, s0, 2           \n\t"
        "addi   s0, s0, %[abpad]    \n\t"   // pad A / Bt rows: stride not a multiple of the bank count
        "slli   t0, %[M], 2         \n\t"   // Compute strideCt = M * 4
        "addi   t0, t0, %[cpad]     \n\t"   // pad Ct rows: stride not a multiple of the bank count
        "mld.cw.rhs m4, (%[addrB]), s0 \n\t"
        "mld.rw.lhs m0, (%[addrA]), s0 \n\t"
        "mzero.a acc0               \n\t"
        "mmacc   acc0, m4, m0       \n\t"
        "sub  t2, %[K], t5          \n\t"
        "srl  t5, t5, %[widening]   \n\t"
        "blez t2, 2f                \n\t"

        "slli s8, t5, 2             \n\t"
        "slli s9, t5, 2             \n\t"
        "mcfgk t5, t2               \n\t"
        "add  s6, %[addrA], s8      \n\t"
        "add  s7, %[addrB], s9      \n\t"
        "mld.cw.rhs m8, (s7), s0       \n\t"
        "mld.rw.lhs m1, (s6), s0       \n\t"
        "mmacc   acc0, m8, m1       \n\t"
        "sub  t2, t2, t5            \n\t"
        "add  t6, s8, s8            \n\t"
        "add  s4, %[addrA], t6      \n\t"
        "add  t6, s9, s9            \n\t"
        "add  s5, %[addrB], t6      \n\t"
        "blez t2, 2f                \n\t"
        "mcfgk t5, t2               \n\t"

        // =====================================================================
        // K-loop for FIRST tile of this M-row
        // Invariant at top: t5=cfgK for current block, t2=remaining K BEFORE
        //                   this block, m0/m4 not yet loaded.
        // =====================================================================
        "1: \n\t"
        // Load block A (first of pair)
        "mld.cw.rhs m4, (s5), s0 \n\t"
        "mld.rw.lhs m0, (s4), s0 \n\t"
        "jal  ra, 90f                  \n\t"   // C store queue: one register per k block
        "mmacc   acc0, m4, m0         \n\t"
        // Compute stride for block A (using current t5, BEFORE updating t5)
        "sub  t2, t2, t5              \n\t"
        "srl  t5, t5, %[widening] \n\t" 
        "slli s8, t5, 2       \n\t"
        "slli s9, t5, 2       \n\t"
        // If no more blocks, done
        "blez t2, 2f                  \n\t"
        // Block B pointers (offset from s4/s5 by exactly one block = s8/s9)
        "add  s6, s4, s8              \n\t"
        "add  s7, s5, s9              \n\t"
        // Update cfgK for block B (t2 already has remaining after block A)
        "mcfgk t5, t2                 \n\t"
        // Load block B
        "mld.cw.rhs m8, (s7), s0 \n\t"
        "mld.rw.lhs m1, (s6), s0 \n\t"
        "jal  ra, 90f                  \n\t"   // C store queue: one register per k block
        "mmacc   acc0, m8, m1         \n\t"
        // Advance A/B ptrs by TWO blocks
        // FIX: advance BEFORE mcfgk so s8/s9 still hold blockA size * stride
        "add  t6, s8, s8              \n\t"
        "add  s4, s4, t6              \n\t"
        "add  t6, s9, s9              \n\t"
        "add  s5, s5, t6              \n\t"
        // Consume block B from remaining K
        "sub  t2, t2, t5              \n\t"
        // Update cfgK for next iteration's block A
        "mcfgk t5, t2                 \n\t"
        "bgtz t2, 1b         \n\t"

        "2: \n\t"
        "andi s1, s1, -57              \n\t"   // flush the C store queue (no skip)
        "95:                           \n\t"
        "andi t6, s1, 7                \n\t"
        "beqz t6, 96f                  \n\t"
        "jal  ra, 90f                  \n\t"
        "j    95b                      \n\t"
        "96:                           \n\t"
        "mmov.am m12, acc0             \n\t"
        "mzero.a acc0                 \n\t"

        "sub  t1, %[N], t4              \n\t"
        "mul  t6, t4, t0              \n\t"
        "add  s10, x0, %[addrC]       \n\t"
        "add  s2, %[addrC], t6        \n\t"
        "mul  t6, t4, s0              \n\t"
        "add  s3, %[addrB], t6        \n\t" //addrB
        "add  s11, x0, t4             \n\t"

        "blez t1, 8f      \n\t"

        // =====================================================================
        // PIPELINED N LOOP
        // =====================================================================
        "3: \n\t"

        "add  t2, x0, %[K]            \n\t"
        "mcfgk t5, t2                 \n\t"   // t5 = first block depth
        "mcfgn t4, t1, %[cmul]        \n\t"
        "add   s4, x0, %[addrA]       \n\t"
        "add   s5, x0, s3             \n\t"

        // Load first block (block A of first pair)
        "mld.cw.rhs m4, (s5), s0 \n\t"
        "mld.rw.lhs m0, (s4), s0 \n\t"
        // Stride for block A (using current t5, BEFORE consuming it)
        "sub  t2, t2, t5              \n\t"
        "srl  t5, t5, %[widening] \n\t" 
        "slli s8, t5, 2       \n\t"
        "slli s9, t5, 2       \n\t"
        "mmacc   acc0, m4, m0         \n\t"
        // Consume block A
        // Block B pointers
        "add  s6, s4, s8              \n\t"
        "add  s7, s5, s9              \n\t"

        // If only one block total: mmacc it, issue store, skip to done
        "blez t2, 4f  \n\t"

        // Update cfgK for block B before loading it (t2 = remaining K after block A)
        "mcfgk t5, t2                 \n\t"
        // Load block B
        "mld.cw.rhs m8, (s7), s0 \n\t"
        "mld.rw.lhs m1, (s6), s0 \n\t"
        // Second mmacc
        "mmacc   acc0, m8, m1         \n\t"

        // Advance A/B ptrs by TWO blocks
        "add  t6, s8, s8              \n\t"
        "add  s4, s4, t6              \n\t"
        "add  t6, s9, s9              \n\t"
        "add  s5, s5, t6              \n\t"

        // Consume block B (cfgK already set before its loads)
        "sub  t2, t2, t5              \n\t"

        // Update cfgK for next block A
        "mcfgk t5, t2                 \n\t"
        "bgtz t2, 5f     \n\t"

        // --- Single-block K path (K fits in one mcfgk tile) ---
        "4: \n\t"
        "mcfgn s11, s11, %[cmul]      \n\t"
        "mst.cw  m12, (s10), t0    \n\t"
        "mcfgn t4, t4, %[cmul]        \n\t"
        "j    7f         \n\t"

        // =====================================================================
        // K continuation loop
        // Invariant at top: t5=cfgK for current block A, t2=remaining K BEFORE
        //                   this block A, s4/s5 point to current block A.
        // =====================================================================

        // Issue store of PREVIOUS tile (scoreboard stalls until mmov done)
        "5: \n\t"
        "mcfgn s11, s11, %[cmul]      \n\t"
        "slli t6, t3, 6                \n\t"   // C store queued: one register per following k block
        "addi s1, t6, 4                \n\t"
        "add  t6, t5, t5               \n\t"
        "add  t6, t6, t5               \n\t"
        "blt  t6, t2, 67f              \n\t"
        "mst.cw  m12, (s10), t0    \n\t"
        "add  s1, x0, x0               \n\t"
        "67:                           \n\t"
        "mcfgn t4, t4, %[cmul]        \n\t"
        
        "6: \n\t"
        // Load block A
        "mld.cw.rhs m4, (s5), s0 \n\t"
        "mld.rw.lhs m0, (s4), s0 \n\t"
        "jal  ra, 90f                  \n\t"   // C store queue: one register per k block
        // Stride for block A (using current t5, BEFORE consuming)
        "sub  t2, t2, t5         \n\t"
        "srl  t5, t5, %[widening] \n\t" 
        "slli s8, t5, 2       \n\t"
        "slli s9, t5, 2       \n\t"
        // Consume block A
        "mmacc   acc0, m4, m0         \n\t"
        // If no block B remains, exit
        "blez t2, 7f     \n\t"  // Bug 2 fixed: was branching to self
        // Block B pointers
        "add  s6, s4, s8              \n\t"
        "add  s7, s5, s9              \n\t"
        // Advance A/B ptrs by TWO blocks
        "add  t6, s8, s8              \n\t"
        "add  s4, s4, t6              \n\t"
        "add  t6, s9, s9              \n\t"
        "add  s5, s5, t6              \n\t"
        // Update cfgK for block B, consume it
        "mcfgk t5, t2                 \n\t"
        "mld.cw.rhs m8, (s7), s0 \n\t"
        "mld.rw.lhs m1, (s6), s0 \n\t"
        "jal  ra, 90f                  \n\t"   // C store queue: one register per k block
        "sub  t2, t2, t5              \n\t"
        "mmacc   acc0, m8, m1         \n\t"
        // Update cfgK for next block A
        "mcfgk t5, t2                 \n\t"
        "bgtz t2, 6b     \n\t"

        "7: \n\t"
        "andi s1, s1, -57              \n\t"   // flush the C store queue (no skip)
        "95:                           \n\t"
        "andi t6, s1, 7                \n\t"
        "beqz t6, 96f                  \n\t"
        "jal  ra, 90f                  \n\t"
        "j    95b                      \n\t"
        "96:                           \n\t"
        "mmov.am m12, acc0             \n\t"
        "mzero.a acc0                 \n\t"

        "sub  t1, t1, t4              \n\t"
        "mul  t6, t4, t0              \n\t"
        "add  s10, x0, s2             \n\t"
        "add  s2, s2, t6              \n\t"
        "mul  t6, t4, s0              \n\t"
        "add  s3, s3, t6              \n\t"
        "add  s11, x0, t4             \n\t"

        "bgtz t1, 3b          \n\t"

        // =====================================================================
        // EPILOGUE: end of N-loop for one M-row.
        // mmov.am m12 is in-flight (issued at 7f or 2).
        // t3  = processed M of this row (old mcfgm value)
        // s11 = processed N of last tile (old n for mst.rw)
        // s10 = C ptr of last tile
        //
        // Strategy:
        //   If NOT last M-row:
        //     1. mst.rw with OLD mcfgm(t3)/mcfgn(s11) — scoreboard stalls ~20c
        //     2. Advance M pointers
        //     3. NEW mcfgm/mcfgn/mcfgk + mzero.a
        //     4. Load first block-pair of next M-row + mmacc
        //        → buried in the mst.rw stall window
        //     5. Re-enter 1b (if more K blocks remain)
        //        or 2 (if K exhausted)
        //   If last M-row:
        //     plain mst.rw + exit
        // =====================================================================
        "8: \n\t"

        // Advance M row pointers (scalar, free while mmov burns its 20c)
        "slli t6, t3, 2               \n\t"
        "add  %[addrC], %[addrC], t6  \n\t"
        "mul  t6, t3, s0              \n\t"
        "add  %[addrA], %[addrA], t6  \n\t"
        "add  t6, x0, %[M]            \n\t" // -- My addition --
        "sub  %[M], %[M], t3          \n\t"

        // Last M-row? → plain store and exit
        "blez %[M], 10f       \n\t"

        // -----------------------------------------------------------------
        // NOT last M-row: issue mst.rw with OLD config, then prefetch next row
        // -----------------------------------------------------------------

        // New mcfgm/mcfgn/mcfgk — mst.rw is queued but not executed yet,
        // mcfg decodes immediately so new config is live for loads/mmacc
        "mcfgm t3, %[M], %[rmul]      \n\t"
        "mcfgn t4, %[N], %[cmul]      \n\t"
        "mcfgk t5, %[K]               \n\t"   // t5 = first block depth of new row

        // Load first block A of next M-row's first N-tile
        // Both LSUs active; mst.rw has one locked but loads use the other,
        // and mst.rw won't execute for ~20c (waiting for mmov)
        // Load block A (first of pair)
        "mld.cw.rhs m4, (%[addrB]), s0 \n\t"
        "mld.rw.lhs m0, (%[addrA]), s0 \n\t"
        // Compute stride for block A (using current t5, BEFORE updating t5)
        "sub  t2, %[K], t5        \n\t"
        "srl  t5, t5, %[widening] \n\t" 
        "slli s8, t5, 2       \n\t"
        "slli s9, t5, 2       \n\t"
        "mzero.a acc0         \n\t"
        "mmacc   acc0, m4, m0         \n\t"
        // If no more blocks, done
        "blez t2, 9f   \n\t"
        // Block B pointers (offset from s4/s5 by exactly one block = s8/s9)
        "add  s6, %[addrA], s8              \n\t"
        "add  s7, %[addrB], s9              \n\t"
        // Update cfgK for block B (t2 already has remaining after block A)
        "mcfgk t5, t2                 \n\t"
        // Load block B
        "mld.cw.rhs m8, (s7), s0 \n\t"
        "mld.rw.lhs m1, (s6), s0 \n\t"
        "mmacc   acc0, m8, m1         \n\t"
        // Consume block B from remaining K
        "sub  t2, t2, t5              \n\t"
        "mcfgn s11, s11, %[cmul]      \n\t"   // restore old n for store
        "mcfgm t6 , t6 , %[rmul]      \n\t"   // restore old n for store
        "slli t6, t6, 6                \n\t"   // C store queued: one register per following k block
        "addi s1, t6, 4                \n\t"
        "add  t6, t5, t5               \n\t"
        "add  t6, t6, t5               \n\t"
        "blt  t6, t2, 67f              \n\t"
        "mst.cw  m12, (s10), t0  \n\t"   // issued now, stalls on scoreboard
        "add  s1, x0, x0               \n\t"
        "67:                           \n\t"
        "mcfgm t3, t3, %[rmul]        \n\t"
        "mcfgn t4, t4, %[cmul]        \n\t"
        // Advance A/B ptrs by TWO blocks
        // FIX: advance BEFORE mcfgk so s8/s9 still hold blockA size * stride
        "add  t6, s8, s8              \n\t"
        "add  s4, %[addrA], t6              \n\t"
        "add  t6, s9, s9              \n\t"
        "add  s5, %[addrB], t6              \n\t"
        // Update cfgK for next iteration's block A
        "mcfgk t5, t2                 \n\t"
        "bgtz t2, 1b         \n\t"
        "j 2b                         \n\t"
        
        "9: \n\t"
        "mcfgn s11, s11, %[cmul]      \n\t"   // restore old n for store
        "mcfgm  t6,  t6, %[rmul]      \n\t"   // restore old n for store
        "mst.cw  m12, (s10), t0  \n\t"   // issued now, stalls on scoreboard
        "mcfgm t3, t3, %[rmul]        \n\t"
        "mcfgn t4, t4, %[cmul]        \n\t"
        "j    2b                      \n\t"

        // -----------------------------------------------------------------
        // Last M-row: plain store, no prefetch
        // -----------------------------------------------------------------
        "10: \n\t"
        "mcfgn s11, s11, %[cmul]      \n\t"   // restore old n for store
        "mst.cw  m12, (s10), t0  \n\t"

        "j    99f                      \n\t"   // C store queue subroutine (called with jal ra, 90f)
        "90:                           \n\t"
        "andi t6, s1, 7                \n\t"
        "beqz t6, 98f                  \n\t"
        "andi t6, s1, 56               \n\t"
        "beqz t6, 91f                  \n\t"
        "addi s1, s1, -8               \n\t"
        "ret                           \n\t"
        "91:                           \n\t"
        "addi s1, s1, -1               \n\t"
        "andi t6, s1, 7                \n\t"
        "beqz t6, 83f                  \n\t"
        "addi t6, t6, -1               \n\t"
        "beqz t6, 82f                  \n\t"
        "addi t6, t6, -1               \n\t"
        "beqz t6, 81f                  \n\t"
        "srli t6, s1, 6                \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgm x0, t6, %[rmul1]        \n\t"
        "add  t6, x0, s11              \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgn x0, t6, %[cmul1]        \n\t"
        "mst.cw m12, (s10), t0         \n\t"
        "j    97f                      \n\t"
        "81:                           \n\t"
        "srli t6, s1, 6                \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgm x0, t6, %[rmul1]        \n\t"
        "addi t6, s11, -%[tw]          \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgn x0, t6, %[cmul1]        \n\t"
        "slli t6, t0, %[lognr]         \n\t"
        "add  s10, s10, t6             \n\t"
        "mst.cw m13, (s10), t0         \n\t"
        "sub  s10, s10, t6             \n\t"
        "j    97f                      \n\t"
        "82:                           \n\t"
        "srli t6, s1, 6                \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgm x0, t6, %[rmul1]        \n\t"
        "addi t6, s11, -%[tw2]         \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgn x0, t6, %[cmul1]        \n\t"
        "slli t6, t0, %[lognr]         \n\t"
        "add  s10, s10, t6             \n\t"
        "add  s10, s10, t6             \n\t"
        "mst.cw m14, (s10), t0         \n\t"
        "sub  s10, s10, t6             \n\t"
        "sub  s10, s10, t6             \n\t"
        "j    97f                      \n\t"
        "83:                           \n\t"
        "srli t6, s1, 6                \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgm x0, t6, %[rmul1]        \n\t"
        "addi t6, s11, -%[tw3]         \n\t"
        "blez t6, 97f                  \n\t"
        "mcfgn x0, t6, %[cmul1]        \n\t"
        "slli t6, t0, %[lognr]         \n\t"
        "add  s10, s10, t6             \n\t"
        "add  s10, s10, t6             \n\t"
        "add  s10, s10, t6             \n\t"
        "mst.cw m15, (s10), t0         \n\t"
        "sub  s10, s10, t6             \n\t"
        "sub  s10, s10, t6             \n\t"
        "sub  s10, s10, t6             \n\t"
        "97:                           \n\t"
        "mcfgn x0, t4, %[cmul]         \n\t"
        "mcfgm x0, t3, %[rmul]         \n\t"
        "98:                           \n\t"
        "ret                           \n\t"
        "99:                           \n\t"
        : [addrA] "+r" (addrA), [addrB] "+r" (addrB), [addrC] "+r" (addrC),
          [M] "+r" (M), [N] "+r" (N), [K] "+r" (K)
        : [dt_typeC] "i" (DTC), [dt_typeA] "i" (DTA), [dt_typeB] "i" (DTB),
          [rmul] "i" (RMUL_1), [cmul] "i" (CMUL_4), [widening] "r" (widening), [cmul1] "i" (CMUL_1), [rmul1] "i" (RMUL_1), [nr] "i" (QUAD_RLEN / 32), [nr2] "i" (QUAD_RLEN / 16), [nr3] "i" (3 * QUAD_RLEN / 32), [tw] "i" (QUAD_RLEN / 32), [tw2] "i" (QUAD_RLEN / 16), [tw3] "i" (3 * QUAD_RLEN / 32), [twb] "i" (QUAD_RLEN / 8), [twb2] "i" (QUAD_RLEN / 4), [twb3] "i" (3 * QUAD_RLEN / 8), [lognr] "i" (((QUAD_RLEN) == 128 ? 2 : (QUAD_RLEN) == 256 ? 3 : (QUAD_RLEN) == 512 ? 4 : 5)), [cpad] "i" (CT_PAD_B), [abpad] "i" (AB_PAD_B)
        : "t0", "t1", "t2", "t3", "t4", "t5", "t6", "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11", "ra", "memory"
    );
}