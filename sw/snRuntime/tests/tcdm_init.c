// Copyright 2026 ETH Zurich and University of Bologna.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

// Test of the TCDM_INIT and TCDM_SCRUB_INTERVAL cluster peripheral registers.
//
// The TCDM initialization zeroes the whole TCDM, including the runtime state
// that lives there (team structure, stacks and TLS, all at the top of the
// TCDM). Therefore:
// - all cores but core 0 park in a register-only loop on a DRAM flag;
// - core 0, in a single register-only asm block, saves the top SAVE_BYTES of
//   the TCDM to DRAM, triggers the initialization, polls the busy status,
//   checks that the TCDM reads zero, restores the saved state, and releases
//   the other cores.
// The zero check covers every word of the FILL_BYTES pattern region, plus one
// word every SAMPLE_STRIDE bytes over the whole TCDM. The stride is 33 words,
// coprime with the number of banks, so the samples hit every bank at many
// different rows. Kept short to run in reasonable time on Verilator.

#include <snrt.h>

#include "spatz_cluster_peripheral.h"

#define SAVE_BYTES (8 * 1024)
#define FILL_BYTES (8 * 1024)
#define SAMPLE_STRIDE (33 * 4)
#define SCRUB_RESVAL 0
#define MAX_CORES 16

// All in DRAM, untouched by the TCDM initialization.
static volatile uint32_t parked_sp[MAX_CORES];
static volatile uint32_t release_flag;
static uint32_t save_buf[SAVE_BYTES / 4];

static inline uint32_t pattern(uint32_t addr) { return 0xA5A5A5A5u ^ addr; }

int main() {
    uint32_t core_idx = snrt_cluster_core_idx();
    uint32_t core_num = snrt_cluster_core_num();
    uint32_t tcdm_start = (uint32_t)snrt_cluster_memory().start;
    uint32_t tcdm_end = (uint32_t)snrt_cluster_memory().end;
    uint32_t save_start = tcdm_end - SAVE_BYTES;
    // The cluster peripherals start right after the TCDM.
    volatile uint32_t *init_reg =
        (volatile uint32_t *)(tcdm_end +
                              SPATZ_CLUSTER_PERIPHERAL_TCDM_INIT_REG_OFFSET);
    volatile uint32_t *scrub_reg =
        (volatile uint32_t *)(tcdm_end +
                              SPATZ_CLUSTER_PERIPHERAL_TCDM_SCRUB_INTERVAL_REG_OFFSET);

    if (core_num > MAX_CORES) return 1;

    // Other cores: publish the stack pointer and park without touching the
    // TCDM until core 0 releases them.
    if (core_idx != 0) {
        uint32_t tmp;
        asm volatile(
            "fence                \n"
            "sw   sp, 0(%[park])  \n"
            "1:                   \n"
            "lw   %[tmp], 0(%[rel])\n"
            "beqz %[tmp], 1b      \n"
            "fence                \n"
            : [ tmp ] "=&r"(tmp)
            : [ park ] "r"(&parked_sp[core_idx]), [ rel ] "r"(&release_flag)
            : "memory");
        return 0;
    }

    int errors = 0;

    // Scrub interval register: reset value, read back, aggressive scrubbing.
    if (*scrub_reg != SCRUB_RESVAL) errors |= 1 << 0;
    *scrub_reg = 0;
    if (*scrub_reg != 0) errors |= 1 << 1;
    *scrub_reg = 1;  // trigger every cycle
    if (*scrub_reg != 1) errors |= 1 << 2;

    // Fill the bottom of the TCDM (unused by the runtime) with a pattern,
    // with the scrubber running, and check it.
    for (uint32_t a = tcdm_start; a < tcdm_start + FILL_BYTES; a += 4)
        *(volatile uint32_t *)a = pattern(a);
    for (uint32_t a = tcdm_start; a < tcdm_start + FILL_BYTES; a += 4)
        if (*(volatile uint32_t *)a != pattern(a)) errors |= 1 << 3;
    *scrub_reg = SCRUB_RESVAL;

    // Not busy before the initialization.
    if (*init_reg != 0) errors |= 1 << 4;

    // Wait for the other cores to park, and check their stack is saved.
    for (uint32_t c = 1; c < core_num; c++) {
        while (parked_sp[c] == 0)
            ;
        if (parked_sp[c] < save_start) errors |= 1 << 5;
    }
    uint32_t my_sp;
    asm volatile("mv %0, sp" : "=r"(my_sp));
    if (my_sp < save_start) errors |= 1 << 5;

    uint32_t first_busy = 0, polls = 0, nonzero = 0;
    if (!(errors & (1 << 5))) {
        uint32_t src, dst, tmp, one = 1;
        asm volatile(
            // Save the top of the TCDM to DRAM.
            "mv   %[src], %[save_start]   \n"
            "mv   %[dst], %[buf]          \n"
            "1:                           \n"
            "lw   %[tmp], 0(%[src])       \n"
            "sw   %[tmp], 0(%[dst])       \n"
            "addi %[src], %[src], 4       \n"
            "addi %[dst], %[dst], 4       \n"
            "bltu %[src], %[end], 1b      \n"
            "fence                        \n"
            // Trigger the initialization, the first read must be busy.
            "sw   %[one], 0(%[init])      \n"
            "lw   %[fb], 0(%[init])       \n"
            // Poll until done.
            "2:                           \n"
            "addi %[polls], %[polls], 1   \n"
            "lw   %[tmp], 0(%[init])      \n"
            "bnez %[tmp], 2b              \n"
            // Every word of the pattern region must read zero.
            "mv   %[src], %[start]        \n"
            "3:                           \n"
            "lw   %[tmp], 0(%[src])       \n"
            "snez %[tmp], %[tmp]          \n"
            "add  %[nz], %[nz], %[tmp]    \n"
            "addi %[src], %[src], 4       \n"
            "bltu %[src], %[fill_end], 3b \n"
            // Sampled words over the whole TCDM must read zero.
            "mv   %[src], %[start]        \n"
            "5:                           \n"
            "lw   %[tmp], 0(%[src])       \n"
            "snez %[tmp], %[tmp]          \n"
            "add  %[nz], %[nz], %[tmp]    \n"
            "addi %[src], %[src], %[stride]\n"
            "bltu %[src], %[end], 5b      \n"
            // Restore the top of the TCDM.
            "mv   %[src], %[buf]          \n"
            "mv   %[dst], %[save_start]   \n"
            "4:                           \n"
            "lw   %[tmp], 0(%[src])       \n"
            "sw   %[tmp], 0(%[dst])       \n"
            "addi %[src], %[src], 4       \n"
            "addi %[dst], %[dst], 4       \n"
            "bltu %[dst], %[end], 4b      \n"
            "fence                        \n"
            // Release the other cores.
            "sw   %[one], 0(%[rel])       \n"
            : [ src ] "=&r"(src), [ dst ] "=&r"(dst), [ tmp ] "=&r"(tmp),
              [ fb ] "=&r"(first_busy), [ polls ] "+&r"(polls),
              [ nz ] "+&r"(nonzero)
            : [ save_start ] "r"(save_start), [ start ] "r"(tcdm_start),
              [ end ] "r"(tcdm_end), [ buf ] "r"(save_buf),
              [ init ] "r"(init_reg), [ one ] "r"(one),
              [ rel ] "r"(&release_flag),
              [ fill_end ] "r"(tcdm_start + FILL_BYTES),
              [ stride ] "i"(SAMPLE_STRIDE)
            : "memory");
    } else {
        release_flag = 1;
    }

    if ((first_busy & 1) != 1) errors |= 1 << 6;
    // Zeroing one bank takes TCDMDepth cycles, so several polls are needed.
    if (polls < 2) errors |= 1 << 7;
    if (nonzero != 0) errors |= 1 << 8;
    if (*init_reg != 0) errors |= 1 << 9;

    // The TCDM is usable again after the initialization.
    for (uint32_t a = tcdm_start; a < tcdm_start + 1024; a += 4)
        *(volatile uint32_t *)a = pattern(a);
    for (uint32_t a = tcdm_start; a < tcdm_start + 1024; a += 4)
        if (*(volatile uint32_t *)a != pattern(a)) errors |= 1 << 10;

    return errors;
}
