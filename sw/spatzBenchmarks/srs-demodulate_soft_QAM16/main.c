// Copyright 2022 ETH Zurich and University of Bologna.
//
// SPDX-License-Identifier: Apache-2.0
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Author: Ihor Sachok <ihor.sachok@unibo.it>

#include <benchmark.h>
#include <debug.h>
#include <snrt.h>
#include <stdio.h>
#include <math.h>
#include <float.h>
#include <stdint.h>
#include <string.h>
#include <stdbool.h>

#include DATAHEADER
#include "kernel/demodulate_soft_QAM16.c"
#define M_SQRT2f32 1.41421356237309504880f
#define LLR_MAX 120
//There is no Div in snitch
/*
static int8_t quantize_qam16(float value, float range_limit)
{
  float clipped = value;
  if (fabsf(value) > range_limit)
    clipped = copysignf(range_limit, value);
  return (int8_t)roundf(clipped * (LLR_MAX / range_limit));
}

static uint32_t demodulate_soft_QAM16_check(int8_t *llrs, const float *symbols,
    const float *noise_vars, uint32_t nof_symbols) {
  uint32_t errors = 0;
  const float gain = 4.0f * M_SQRT1_10;
  const float thr = 2.0f * M_SQRT1_10;
  for (uint32_t k = 0; k < nof_symbols; k++) {
    float rcp = (noise_vars[k] > 0) ? 1.0f / noise_vars[k] : 0.0f;
    for (uint32_t j = 0; j < 2; j++) {
      float x = symbols[2 * k + j];
      float c = gain * x;
      float l01 = c;
      if (fabsf(x) > thr)
        l01 = 2.0f * c - copysignf(0.8f, x);
      float l23 = 0.8f - fabsf(c);
      l01 = l01 * rcp;
      l23 = l23 * rcp;
      if (fabsf(x) <= near_zero) {
        l01 = 0.0f;
        l23 = 0.0f;
      }
      if (quantize_qam16(l01, 20.0f) != llrs[4 * k + j])
        errors++;
      if (quantize_qam16(l23, 20.0f) != llrs[4 * k + 2 + j])
        errors++;
    }
  }
  return errors;
}
*/
static uint32_t demodulate_soft_QAM16_check(int8_t *llrs, uint32_t nof_symbols) {
  uint32_t errors = 0;
  for (uint32_t i = 0; i < 4 * nof_symbols; i++) {
    if (llrs_result_dram[i] != llrs[i]){
      errors++;
      printf("[%u] re, llrs_golden = %d, llrs = %d \n", i, llrs_result_dram[i], llrs[i]);
    }
  }
  return errors;
}

int main() {
  const unsigned int num_cores = snrt_cluster_core_num();
  const unsigned int cid = snrt_cluster_core_idx();
  float *symbols;
  float *noise_vars;
  int8_t *llrs;
  
  uint32_t nof_symbols = nof_symbols_dram;

  // Reset timer
  unsigned int timer = (unsigned int)-1;

  //Allocate arrays
  if (cid == 0) {
    llrs = (int8_t *)snrt_l1alloc(4 * nof_symbols * sizeof(int8_t));
    symbols = (float *)snrt_l1alloc(2 * nof_symbols * sizeof(float)); 
    noise_vars = (float *)snrt_l1alloc(nof_symbols * sizeof(float));
  }

  // Initialize the matrices
  if (cid == 0) {
    snrt_dma_start_1d(symbols, symbols_dram, 2 * nof_symbols * sizeof(float));
    snrt_dma_start_1d(noise_vars, noise_vars_dram, nof_symbols * sizeof(float));
    snrt_dma_wait_all();
  }

  // Wait for all cores to finish
  snrt_cluster_hw_barrier();

  // Start dump
  if (cid == 0)
    start_kernel();

  // Start timer
  if (cid == 0)
    timer = benchmark_get_cycle();
  //snrt_cluster_hw_barrier();
  if (cid == 0)
    demodulate_soft_QAM16(llrs, symbols, noise_vars, nof_symbols);
  // Wait for all cores to finish
  //snrt_cluster_hw_barrier();
  // End timer and check if new best runtime
  if (cid == 0)
    timer = benchmark_get_cycle() - timer;
  // Wait for all cores to finish
    // End dump
  if (cid == 0)
    stop_kernel();
  snrt_cluster_hw_barrier();
  // Check and display results
  if (cid == 0) {
    long unsigned int performance = 1000 * 59 * nof_symbols / timer;
    long unsigned int utilization =
        performance / (8 * 2 * 1);
        // data 32 bit -> each ipu computes 2 32bit elements
        // There are 8 fpu and 8ipu

    printf("\n----- demodulate soft QAM16 (Number of symbols: %u) -----\n", nof_symbols);
    printf("The execution took %u cycles.\n", timer);
    printf("The performance is %ld OP/1000cycle (%ld%%o utilization).\n",
           performance, utilization);
  }
  snrt_cluster_hw_barrier();
  if (cid == 0) {
    unsigned errs = demodulate_soft_QAM16_check(llrs, nof_symbols);
    printf("mismatches: %u\n", errs);
  }
  snrt_cluster_hw_barrier();

  return 0;
}