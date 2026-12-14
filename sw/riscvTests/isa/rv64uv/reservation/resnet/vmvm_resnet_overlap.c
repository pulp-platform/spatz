// SPDX-License-Identifier: SHL-0.51
// Single-position FinalFC on the separated Spatz DIMC.
#include <stdint.h>
#include <stdio.h>
#include <printf.h>
#include "snrt.h"
#include "team.h"
#include "dimc_insn.h"
#ifndef RESNET_OVERLAP_HEADER
#define RESNET_OVERLAP_HEADER "../../../../hw/system/spatz_cluster/generated_matrices.h"
#endif
#include RESNET_OVERLAP_HEADER
#ifndef RESNET_OVERLAP_CHECK
#define RESNET_OVERLAP_CHECK 0
#endif
_Static_assert(OUT_ROWS == 1 && FEAT_COLS % 128 == 0 && OUT_COLS % 8 == 0,
               "FinalFC requires one row, K128 chunks and N8 alignment");
#define INPUT_STRIDE FEAT_COLS
#define S_(x) #x
#define S(x) S_(x)
// With VLEN=1024, e32,mf2 holds 16 psums. A 64-bit load at the same
// VL has effective LMUL=1 and fills one register with 128 packed bytes.
#define LOAD_PACKED_ROW(v,p) asm volatile("vle64.v v" S(v) ", (%0)" :: "r"(p) : "memory")
#define INIT_VECTOR_MODE() asm volatile("vsetvli zero,%0,e32,mf2,ta,ma" :: "r"(16) : "memory")
#define ST32(v,p) asm volatile("vse32.v v" S(v) ", (%0)" :: "r"(p) : "memory")
#define SF(v,g,f,c) asm volatile(DIMC_ASM(v,g,f,c,0) ::: "memory")
#define CSR(a,v) asm volatile("csrw " S(a) ", %0" :: "r"((uint32_t)(v)) : "memory")
static inline uint32_t cycles(void) {
    uint32_t value;
    asm volatile("rdcycle %0" : "=r"(value));
    return value;
}

// FinalFC has one output position. Carry both 16-lane sums in v16/v17
// across K128 chunks. The upper-bank kernel load frees the lower bank for
// prefetch, except v0/v1 (current results) and v8/v9 (previous sums).
#define COPY(D,SRC) asm volatile("vmv.v.v v" S(D) ", v" S(SRC) ::: "memory")
#define SUM(D,A,B) asm volatile("vadd.vv v" S(D) ", v" S(A) ", v" S(B) ::: "memory")
#define KERNEL(V,BASE) LOAD_PACKED_ROW(V,(BASE)+(V)*INPUT_STRIDE)
static inline void compute_fc_chunk(const uint8_t *feature, const uint8_t *kernel,
                                    const uint8_t *next, uint32_t *out, int accumulate) {
    if (!accumulate) {
        KERNEL(0,kernel); KERNEL(1,kernel); KERNEL(2,kernel); KERNEL(3,kernel);
        KERNEL(4,kernel); KERNEL(5,kernel); KERNEL(6,kernel); KERNEL(7,kernel);
        KERNEL(8,kernel); KERNEL(9,kernel); KERNEL(10,kernel); KERNEL(11,kernel);
        KERNEL(12,kernel); KERNEL(13,kernel); KERNEL(14,kernel); KERNEL(15,kernel);
    }
    CSR(0x7d3,1); CSR(0x7d4,0);
    LOAD_PACKED_ROW(31,feature); SF(0,0,31,3);
    CSR(0x7d4,1); SF(0,1,31,7);
    if (accumulate) { COPY(8,16); COPY(9,17); }
    KERNEL(16,kernel); KERNEL(17,kernel); KERNEL(18,kernel); KERNEL(19,kernel);
    KERNEL(20,kernel); KERNEL(21,kernel); KERNEL(22,kernel); KERNEL(23,kernel);
    CSR(0x7d3,1);
    SF(1,2,2,3);
    KERNEL(24,kernel); KERNEL(25,kernel); KERNEL(26,kernel); KERNEL(27,kernel);
    KERNEL(28,kernel); KERNEL(29,kernel); KERNEL(30,kernel); KERNEL(31,kernel);
    SF(1,3,2,7);
    if (next) {
        KERNEL(2,next); KERNEL(3,next); KERNEL(4,next); KERNEL(5,next);
        KERNEL(6,next); KERNEL(7,next);
    }
    if (accumulate) { SUM(16,0,8); } else { COPY(16,0); }
    if (next) {
        KERNEL(10,next); KERNEL(11,next); KERNEL(12,next); KERNEL(13,next);
        KERNEL(14,next); KERNEL(15,next); KERNEL(0,next); KERNEL(8,next);
    }
    if (accumulate) { SUM(17,1,9); } else { COPY(17,1); }
    if (next) {
        KERNEL(1,next); KERNEL(9,next);
    } else {
        ST32(16,out); ST32(17,out+16);
        asm volatile("lw zero, 0(%0)" :: "r"(out) : "memory");
    }
}

// The full RTL output is read by FESVR after the final output DMA.
uint32_t begin_signature[OUT_ROWS*OUT_COLS] __attribute__((section(".dram"),aligned(64)));
static volatile int failed;
int main(void) {
    snrt_cluster_hw_barrier();
    if (snrt_cluster_core_idx() == 0) {
        if (snrt_cluster_memory().start == 0) (void)snrt_l1alloc(8);
        uint32_t *result_l2=begin_signature;
        const int tile_rows = 1;
        uint8_t *a[2] = {snrt_l1alloc(FEAT_COLS), snrt_l1alloc(FEAT_COLS)};
        uint8_t *kernels=snrt_l1alloc(32*FEAT_COLS);
        uint32_t *out[2] = {snrt_l1alloc(tile_rows*32*4), snrt_l1alloc(tile_rows*32*4)};
        printf("RESNET_B8_OVERLAP M=%d logical_K=%d padded_K=%d N=%d tile_rows=%d batch_rows=8 numeric_check=%d\n",
               OUT_ROWS,VMVM_LOGICAL_K,FEAT_COLS,OUT_COLS,tile_rows,RESNET_OVERLAP_CHECK);
        if (!a[0] || !a[1] || !out[0] || !out[1]
            || !kernels) {
            printf("FAIL allocation\n"); failed=1;
        } else {
            CSR(0x7d5,1);
            uint64_t compute_cycles=0;
            uint32_t start=cycles();
            INIT_VECTOR_MODE();
            CSR(0x7d7,128);
            int ob=0, ab=0;
            snrt_dma_start_1d(a[0],data_A,tile_rows*FEAT_COLS);
            if (OUT_ROWS != 1) snrt_dma_start_1d(kernels,data_B,OUT_COLS*FEAT_COLS);
            snrt_dma_wait_all();
            for(int rb=0;rb<OUT_ROWS;rb+=tile_rows) {
                int rows=OUT_ROWS-rb;if(rows>tile_rows)rows=tile_rows;
                if(rb+rows<OUT_ROWS) {
                    int nr=OUT_ROWS-rb-rows;if(nr>tile_rows)nr=tile_rows;
                    snrt_dma_start_1d(a[ab^1],&data_A[rb+rows][0],nr*FEAT_COLS);
                }
                for(int cb=0;cb<OUT_COLS;cb+=32) {
                    uint8_t *kernel=kernels+(OUT_ROWS==1 ? 0 : cb*FEAT_COLS);
                    if (OUT_ROWS==1) {
                        int cols=KERN_ROWS-cb;if(cols>32)cols=32;
                        if(cols<32)for(int i=cols*FEAT_COLS;i<32*FEAT_COLS;++i)kernels[i]=0;
                        snrt_dma_start_1d(kernels,&data_B[cb][0],cols*FEAT_COLS);
                        snrt_dma_wait_all();
                    }
                    for(int k=0;k<FEAT_COLS;k+=128) {
                        const uint8_t *next_kernel=k+128<FEAT_COLS ? kernel+k+128 : 0;
                        uint32_t cs=cycles();
                        compute_fc_chunk(a[ab]+k,kernel+k,next_kernel,out[ob],k!=0);
                        compute_cycles+=(uint32_t)(cycles()-cs);
                    }
                    for(int half=0;half<2 && cb+half*16<OUT_COLS;++half) {
                        int col=cb+half*16;
                        int cols=OUT_COLS-col;if(cols>16)cols=16;
                        snrt_dma_start_2d(result_l2+col*OUT_ROWS+rb*cols,
                            out[ob]+half*rows*16,cols*4,cols*4,16*4,rows);
                    }
                    ob^=1;
                }
                snrt_dma_wait_all();
                ab^=1;
            }
            snrt_dma_wait_all();
            uint32_t elapsed=cycles()-start;
            printf("VMVM_BENCH resnet_b8_overlap total_cycles=%u compute_cycles=%llu\n",
                   elapsed,(unsigned long long)compute_cycles);
#if RESNET_OVERLAP_CHECK
            int checked=0;
            for(int base=0;base<OUT_ROWS*OUT_COLS;base+=tile_rows*32) {
                int words=OUT_ROWS*OUT_COLS-base;
                if(words>tile_rows*32)words=tile_rows*32;
                snrt_dma_start_1d(out[0],result_l2+base,words*4);
                snrt_dma_start_1d(out[1],serialized_C+base,words*4);
                snrt_dma_wait_all();
                for(int i=0;i<words;++i) {
                    if(out[0][i]!=out[1][i]) {
                        if(failed<8)printf("Mismatch idx=%d got=%u expected=%u\n",base+i,out[0][i],out[1][i]);
                        ++failed;
                    }
                    ++checked;
                }
            }
            printf("SOFTWARE_CHECK checked=%d mismatches=%d\n",checked,failed);
            printf(failed ? "FAIL\n" : "PASS\n");
#else
            printf("RTL output verification via FESVR signature\n");
#endif
            CSR(0x7d3,0);CSR(0x7d4,0);CSR(0x7d5,0);
        }
    }
    snrt_cluster_hw_barrier();
    return failed ? 1 : 0;
}
