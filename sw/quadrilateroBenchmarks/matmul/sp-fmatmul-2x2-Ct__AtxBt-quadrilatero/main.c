// Copyright 2023 ETH Zurich and University of Bologna.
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

// Author: Matheus Cavalcante, ETH Zurich
// Author: Danilo Cammarata, ETH Zurich

#include <benchmark.h>
#include <quadrilatero.h>
#include <snrt.h>
#include <stdio.h>

#include DATAHEADER

float *a;
float *b;
float *c;

// Verify the matrices
int verify_matrix(float *matrix, const float *checksum,
                  const unsigned int num_rows, const unsigned int num_columns) {
  for (unsigned int i = 0; i < num_rows; ++i) {
    float sum = 0;
    for (unsigned int j = 0; j < num_columns; ++j) {
      sum += (float)matrix[i * num_columns + j];
    }

    float diff = sum - (float)checksum[i];
    if (diff < 0)
      diff = -diff;
    if (diff > 0.001f) {
      return i == 0 ? -1 : (int)i;
    }
  }
  return 0;
}

// Compares c linearly with the expected C: N is the number of columns and M the number of rows
// of the stored C (MxN row-wise, NxM for the column-wise "Ct" layouts).
int check_results(float *matrix, const float *expected, int N, int M)
{
  // check
  int i, j;
  int err = 0;

  // Check errors
  for(i = 0; i < M; i++) {
      for(j = 0; j < N; j++) {
         float diff;
         diff = matrix[i*N+j] - expected[i*N+j];
         diff = (diff >= 0.0f) ? diff : -diff;
         if(diff > 0.001f) {
           if(i==0 && j==0) return -1;
           else return i*N+j;
          }
      }
  }

  return err;
}

int main() {
  const unsigned int num_cores = snrt_cluster_core_num();
  const unsigned int cid = snrt_cluster_core_idx();

  const unsigned int measure_iterations = 1;

  unsigned int timer_start, timer_end, timer;

  unsigned int m_start, m_end;
  unsigned int p_start, p_end;

  // Allocate the matrices in the local tile
  if (cid == 0) {
    a = (float *)snrt_l1alloc(gemm_l.M * gemm_l.K * sizeof(float));
    b = (float *)snrt_l1alloc(gemm_l.K * gemm_l.N * sizeof(float));
    c = (float *)snrt_l1alloc(gemm_l.M * gemm_l.N * sizeof(float));
  }

  // Reset timer
  timer = (unsigned int)-1;

  // Work over complete P dimension
  p_start = 0;
  p_end = gemm_l.N;
  m_start = (gemm_l.M / num_cores) * cid;
  m_end = (gemm_l.M / num_cores) * (cid + 1);

  // Wait for all cores to finish
  snrt_cluster_hw_barrier();

  // Initialize matrices
  if (cid == 0) {
    snrt_dma_start_1d(a, gemm_A_dram, gemm_l.M * gemm_l.K * sizeof(float));
    snrt_dma_start_1d(b, gemm_B_dram, gemm_l.K * gemm_l.N * sizeof(float));
    snrt_dma_wait_all();
  }

  // Wait for all cores to finish
  snrt_cluster_hw_barrier();

  // Calculate matmul
  for (unsigned int i = 0; i < measure_iterations; ++i) {
    // Start timer
    timer_start = benchmark_get_cycle();

    // Start dump
    if (cid == 1){
      start_kernel();
      int unsigned widening = 0;
      matmul(2x2, A_COLUMN_MAJOR, B_COLUMN_MAJOR, C_COLUMN_MAJOR, FP32, FP32, FP32, a,b,c,gemm_l.K,gemm_l.N,gemm_l.M, widening);
    }

    // Wait for all cores to finish
    snrt_cluster_hw_barrier();
    if (cid == 1) stop_kernel();

    // Wait for all cores to finish
    snrt_cluster_hw_barrier();

    // End timer and check if new best runtime
    timer_end = benchmark_get_cycle();
    unsigned int timer_temp = timer_end - timer_start;
    if (cid == 0) {
      if (timer_temp < timer) {
        timer = timer_temp;
      }
    }
  }

  // Check and display results
  if (cid == 0) {
    long unsigned int performance =
        1000 * 2 * gemm_l.M * gemm_l.N * gemm_l.K / timer;
    long unsigned int utilization =
        performance / (2 * QUAD_RLEN/32 * QUAD_RLEN/32);

    printf("\n----- (%dx%dx%d) FP32 -> FP32 matmul 2x2 Acw_Bcw_Ccw -----\n", gemm_l.M, gemm_l.K,gemm_l.N);
    printf("The execution took %u cycles.\n", timer);
    printf("The performance is %ld OP/1000cycle (%ld%%o utilization).\n",
           performance, utilization);
  }

  if (cid == 0) {
    int error =
      check_results(c, (const float *)gemm_C_dram, gemm_l.M, gemm_l.N);

    if (error != 0) {
      printf("Error core %d: c[%d]=%u\n", cid, error, (uint32_t)c[error]);
      return error;
    }
  }

  // Wait for all cores to finish
  snrt_cluster_hw_barrier();

  return 0;
}
