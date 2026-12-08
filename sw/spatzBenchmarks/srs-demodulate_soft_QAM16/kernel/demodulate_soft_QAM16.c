#include "demodulate_soft_QAM16.h"
#include <stddef.h>
#include <snrt.h>
#include <float.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <math.h> 
#define M_SQRT1_10  0.3162277638912200927734375f
#define near_zero 1e-9f

void demodulate_soft_QAM16(int8_t *llrs, const float *symbols, const float *noise_vars, uint32_t nof_symbols) {
  uint32_t remaining = 2 * nof_symbols;
  uint32_t vl;
  uint32_t stride = 4;
  uint32_t stride2 = 8;
  uint32_t widen_const = 32;
  float m2_sqrt = 2.0f * M_SQRT1_10;
  float m4_sqrt = 4.0f * M_SQRT1_10;
  float m8_sqrt = 8.0f * M_SQRT1_10;
  const float RANGE_LIMIT_FLOAT = 20.0f;
  const float RANGE_LIMIT_FLOAT_NEG = -20.0f;
  const float quant_const = 120.0f / RANGE_LIMIT_FLOAT;
  //LLR_MAX = 120
  do {
    asm volatile("vsetvli %0, %1, e32, m4, ta, mu" : "=r"(vl) : "r"(remaining/2));
    asm volatile("vle32.v  v24, (%0)" :: "r"(noise_vars) : "memory");
    // reciprocal noise variance, zero for noise_var <= 0 or NaN
    asm volatile("vmfgt.vf v0, v24, %0" :: "f"(0.0f));
    asm volatile("vmnot.m v0, v0");
    asm volatile("vfmv.v.f v28, %0" :: "f"(1.0f));
    asm volatile("vfdiv.vv v24, v28, v24");
    asm volatile("vfmerge.vfm v24, v24, %0, v0" :: "f"(0.0f));
    //widen noise variance to Re|Im - both parts 
    asm volatile("vwaddu.vx v16, v24, zero");
    asm volatile("vsetvli %0, %1, e64, m8, ta, mu" : "=r"(vl) : "r"(remaining/2));
    asm volatile("vsll.vx v8, v16, %0" :: "r"(widen_const));
    asm volatile("vor.vv v24, v8, v16");
    asm volatile("vsetvli %0, %1, e32, m8, ta, mu" : "=r"(vl) : "r"(remaining));
    asm volatile("vle32.v v8, (%0)" :: "r"(symbols) : "memory"); // symbols
    // demod_16QAM_symbol_01
    asm volatile("vmfle.vf v1, v8, %0" :: "f"(near_zero));
    asm volatile("vmfge.vf v2, v8, %0" :: "f"(-near_zero));
    asm volatile("vmfgt.vf v0, v8, %0" :: "f"(m2_sqrt));
    asm volatile("vfmul.vf v16, v8, %0" :: "f"(m4_sqrt));
    asm volatile("vfmul.vf v16, v16, %0, v0.t" :: "f"(2.0f));
    asm volatile("vfsub.vf v16, v16, %0, v0.t" :: "f"(0.8f));
    asm volatile("vmflt.vf v0, v8, %0" :: "f"(-m2_sqrt));
    asm volatile("vfmul.vf v16, v16, %0, v0.t" :: "f"(2.0f));
    asm volatile("vfadd.vf v16, v16, %0, v0.t" :: "f"(0.8f));
    asm volatile("vfmul.vv v16, v16, v24");
    //demod_16QAM_symbol_23
    asm volatile("vfsgnjx.vv v8, v8, v8");
    asm volatile("vfmul.vf v8, v8, %0" :: "f"(m4_sqrt));
    asm volatile("vfrsub.vf v8, v8, %0" :: "f"(0.8f));
    asm volatile("vfmul.vv v8, v8, v24");
    asm volatile("vmand.mm v0, v1, v2");
    asm volatile("vfmerge.vfm v16, v16, %0, v0" :: "f"(0.0f));
    asm volatile("vfmerge.vfm v8, v8, %0, v0" :: "f"(0.0f));

    asm volatile("vfmin.vf v8, v8, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v8, v8, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v8, v8, %0" :: "f"(quant_const));

    asm volatile("vfmin.vf v16, v16, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v16, v16, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v16, v16, %0" :: "f"(quant_const));

    asm volatile("vsetvli zero, zero, e16, m4, ta, mu");
    asm volatile("fsrmi 1");
    asm volatile("vfncvt.f.f.w v0, v16");
    asm volatile("vfncvt.f.f.w v24, v8");
    asm volatile("vsetvli zero, zero, e8, m2, ta, mu");
    asm volatile("fsrmi 4");
    asm volatile("vfncvt.x.f.w v16, v0");
    asm volatile("vfncvt.x.f.w v8, v24");
    asm volatile("fsrmi 0");
    asm volatile("vsetvli zero, %0, e16, m2, ta, ma" :: "r"(vl / 2));
    asm volatile("vsse16.v v16, (%0), %1" :: "r"(llrs),     "r"(stride) : "memory");
    asm volatile("vsse16.v v8,  (%0), %1" :: "r"(llrs + 2), "r"(stride) : "memory");

    remaining  -= vl;
    symbols    += vl;
    llrs       += 2 * vl;
    noise_vars += vl/2;
} while (remaining > 0);
}