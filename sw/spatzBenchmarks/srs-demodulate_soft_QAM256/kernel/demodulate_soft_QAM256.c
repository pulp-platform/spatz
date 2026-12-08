#include "demodulate_soft_QAM256.h"
#include <stddef.h>
#include <snrt.h>
#include <float.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <math.h> 
#define M_SQRT1_170 0.07669650018215179443359375f
#define near_zero 1e-9f

void demodulate_soft_QAM256(int8_t *llrs, const float *symbols, const float *noise_vars, const float *tables, uint32_t nof_symbols) {
  uint32_t remaining = 2 * nof_symbols;
  uint32_t vl;
  uint32_t stride8 = 8;
  uint32_t widen_const = 32;
  uint32_t nof_intervals_m_1 = 15;
  uint32_t zero = 0;
  const float RANGE_LIMIT_FLOAT = 20.0f;
  const float RANGE_LIMIT_FLOAT_NEG = -20.0f;
  const float quant_const = 120.0f / RANGE_LIMIT_FLOAT;
  const float interval_width_reversed_01 = 1.0f / (2.0f *  M_SQRT1_170);
  //LLR_MAX = 120
  do {
    asm volatile("vsetvli %0, %1, e32, m2, ta, mu" : "=r"(vl) : "r"(remaining/2));
    asm volatile("vle32.v  v24, (%0)" :: "r"(noise_vars) : "memory");
    // reciprocal noise variance, zero for noise_var <= 0 or NaN
    asm volatile("vmfgt.vf v0, v24, %0" :: "f"(0.0f));
    asm volatile("vmnot.m v0, v0");
    asm volatile("vfmv.v.f v28, %0" :: "f"(1.0f));
    asm volatile("vfdiv.vv v24, v28, v24");
    asm volatile("vfmerge.vfm v24, v24, %0, v0" :: "f"(0.0f));
    // Widen noise variance to Re|Im - both parts 
    asm volatile("vwaddu.vx v16, v24, zero");
    asm volatile("vsetvli %0, %1, e64, m4, ta, mu" : "=r"(vl) : "r"(remaining/2));
    asm volatile("vsll.vx v8, v16, %0" :: "r"(widen_const));
    asm volatile("vor.vv v24, v8, v16");
    asm volatile("vsetvli %0, %1, e32, m4, ta, mu" : "=r"(vl) : "r"(remaining));
    asm volatile("vle32.v v8, (%0)" :: "r"(symbols) : "memory"); // symbols
    // Compute interval idx
    asm volatile("vfmul.vf v16, v8, %0" :: "f"(interval_width_reversed_01));
    asm volatile("vsetvli zero, zero, e16, m2, ta, mu");
    asm volatile("fsrmi 2");
    asm volatile("vfncvt.f.f.w v12, v16");
    asm volatile("vsetvli zero, zero, e8, m1, ta, mu");
    asm volatile("vfncvt.x.f.w v14, v12");
    asm volatile("fsrmi 0");
    asm volatile("vadd.vi v13, v14, 8");

    asm volatile("vmin.vx v12, v13, %0" :: "r"(nof_intervals_m_1));
    asm volatile("vmax.vx v15, v12, %0" :: "r"(zero));

    asm volatile("vsll.vi v13, v15, 2");   // off01/23/45 = idx * 4
    asm volatile("vsra.vi v14, v15, 1");   // idx67 = idx / 2   (0…7)
    asm volatile("vsll.vi v12, v14, 2");   // off67 = idx67 * 4

    asm volatile("vsetvli zero, zero, e32, m4, ta, mu");
    // Read the SLOPE_01 and INTERCEPT_01
    asm volatile("vluxei8.v v20, (%0), v13" :: "r"(tables) : "memory");
    asm volatile("vluxei8.v v28, (%0), v13" :: "r"(tables + 16) : "memory");
        // Compute near zero
    asm volatile("vmfle.vf v1, v8, %0" :: "f"(near_zero));
    asm volatile("vfmul.vv v4, v20, v8");
    asm volatile("vmfge.vf v2, v8, %0" :: "f"(-near_zero));
    asm volatile("vfadd.vv v4, v4, v28");
    asm volatile("vfmul.vv v4, v4, v24");
    asm volatile("vluxei8.v v16, (%0), v13" :: "r"(tables + 32) : "memory");
    asm volatile("vmand.mm v0, v1, v2");
    asm volatile("vfmin.vf v4, v4, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmul.vv v16, v16, v8");
    asm volatile("vluxei8.v v20, (%0), v13" :: "r"(tables + 48) : "memory");
    asm volatile("vfmax.vf v4, v4, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v4, v4, %0" :: "f"(quant_const));
    asm volatile("vfmerge.vfm v4, v4, %0, v0" :: "f"(0.0f));
    asm volatile("vfadd.vv v16, v16, v20");
    asm volatile("vfmul.vv v16, v16, v24");
    asm volatile("vfmin.vf v16, v16, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v16, v16, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v16, v16, %0" :: "f"(quant_const));
    asm volatile("vfmerge.vfm v16, v16, %0, v0" :: "f"(0.0f));

    // store the result
    asm volatile("vsetvli zero, zero, e16, m2, ta, mu");
    asm volatile("fsrmi 1");
    asm volatile("vfncvt.f.f.w v20, v4");
    asm volatile("vfncvt.f.f.w v22, v16");
    asm volatile("vsetvli zero, zero, e8, m1, ta, mu");
    asm volatile("fsrmi 4");
    asm volatile("vfncvt.x.f.w v4,  v20");
    asm volatile("vfncvt.x.f.w v16, v22");
    asm volatile("fsrmi 0");
    asm volatile("vsetvli zero, %0, e16, m1, ta, ma" :: "r"(vl / 2));
    asm volatile("vsse16.v v4,  (%0), %1" :: "r"(llrs),     "r"(stride8) : "memory"); // b0 b1
    asm volatile("vsse16.v v16, (%0), %1" :: "r"(llrs + 2), "r"(stride8) : "memory"); // b2 b3
    asm volatile("vsetvli zero, %0, e32, m4, ta, mu" :: "r"(vl));
    // Read the SLOPE_45 and INTERCEPT_45
    asm volatile("vluxei8.v v20, (%0), v13" :: "r"(tables + 64) : "memory");
    asm volatile("vluxei8.v v28, (%0), v13" :: "r"(tables + 80) : "memory");
        // Compute near zero
    asm volatile("vfmul.vv v4, v20, v8");
    asm volatile("vfadd.vv v4, v4, v28");
    asm volatile("vfmul.vv v4, v4, v24");
    asm volatile("vluxei8.v v16, (%0), v12" :: "r"(tables + 96) : "memory");
    asm volatile("vfmin.vf v4, v4, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmul.vv v16, v16, v8");
    asm volatile("vluxei8.v v20, (%0), v12" :: "r"(tables + 112) : "memory");
    asm volatile("vfmax.vf v4, v4, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v4, v4, %0" :: "f"(quant_const));
    asm volatile("vfmerge.vfm v4, v4, %0, v0" :: "f"(0.0f));
    asm volatile("vfadd.vv v16, v16, v20");
    asm volatile("vfmul.vv v16, v16, v24");
    asm volatile("vfmin.vf v16, v16, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v16, v16, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v16, v16, %0" :: "f"(quant_const));
    asm volatile("vfmerge.vfm v16, v16, %0, v0" :: "f"(0.0f));

        // store the result
    asm volatile("vsetvli zero, zero, e16, m2, ta, mu");
    asm volatile("fsrmi 1");
    asm volatile("vfncvt.f.f.w v20, v4");
    asm volatile("vfncvt.f.f.w v22, v16");
    asm volatile("vsetvli zero, zero, e8, m1, ta, mu");
    asm volatile("fsrmi 4");
    asm volatile("vfncvt.x.f.w v4,  v20");
    asm volatile("vfncvt.x.f.w v16, v22");
    asm volatile("fsrmi 0");
    asm volatile("vsetvli zero, %0, e16, m1, ta, ma" :: "r"(vl / 2));
    asm volatile("vsse16.v v4,  (%0), %1" :: "r"(llrs + 4),     "r"(stride8) : "memory"); // b0 b1
    asm volatile("vsse16.v v16, (%0), %1" :: "r"(llrs + 6), "r"(stride8) : "memory"); // b2 b3
    remaining  -= vl;
    symbols    += vl;
    llrs       += 4 * vl;
    noise_vars += vl/2;
} while (remaining > 0);
}