#include "demodulate_soft_QAM64.h"
#include <stddef.h>
#include <snrt.h>
#include <float.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <math.h> 
#define M_SQRT1_42 0.15430335700511932373046875f
#define near_zero 1e-9f

void demodulate_soft_QAM64(int8_t *llrs, const float *symbols, const float *noise_vars, const float *tables, uint32_t nof_symbols) {
  uint32_t remaining = 2 * nof_symbols;
  uint32_t vl;
  uint32_t stride = 4;
  uint32_t stride2 = 8;
  uint32_t stride6 = 6;
  uint32_t widen_const = 32;
  uint32_t nof_intervals_m_1 = 7;
  uint32_t zero = 0;
  const float RANGE_LIMIT_FLOAT = 20.0f;
  const float RANGE_LIMIT_FLOAT_NEG = -20.0f;
  const float quant_const = 120.0f / RANGE_LIMIT_FLOAT;
  const float interval_width_reversed_01 = 1.0f / (2.0f * M_SQRT1_42);
  const float c4  = 0.617213428f;   // 4·M_SQRT1_42   0x3F1E01B3
  const float c12 = 1.85164022f;    // 12·M_SQRT1_42  0x3FED028C
  const float k4  = 0.190476194f;   // 4/21           0x3E430C31
  const float k8  = 0.380952388f;   // 8/21           0x3EC30C31
  const float k12 = 0.571428597f;   // 12/21          0x3F124925
  const float k20 = 0.952380955f;   // 20/21          0x3F73CF3D
  const float k24 = 1.14285719f;    // 24/21          0x3F924925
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
    asm volatile("vmfle.vf v1, v8, %0" :: "f"(near_zero));
    asm volatile("vmfge.vf v2, v8, %0" :: "f"(-near_zero));
    asm volatile("vmand.mm v0, v1, v2");

    // a = |x|
    asm volatile("vfsgnjx.vv v12, v8, v8");           // a
    asm volatile("vfmul.vf v16, v12, %0" :: "f"(c4));  // p4  = 4m·a
    asm volatile("vfmul.vf v28, v12, %0" :: "f"(c12)); // p12 = 12m·a
    asm volatile("vfadd.vv v20, v16, v16");            // p8  = 8m·a
    asm volatile("vfadd.vv v12, v20, v20");            // p16 = 16m·a

    // l01 → v4
    asm volatile("vfsub.vf v4, v20, %0" :: "f"(k4));   // p8 − 4/21
    asm volatile("vfmax.vv v4, v4, v16");              //    max p4
    asm volatile("vfsub.vf v28, v28, %0" :: "f"(k12)); // p12 − 12/21
    asm volatile("vfmax.vv v4, v4, v28");
    asm volatile("vfsub.vf v12, v12, %0" :: "f"(k24)); // p16 − 24/21
    asm volatile("vfmax.vv v4, v4, v12");
    asm volatile("vfsgnj.vv v4, v4, v8");              // x sign

    // l23 → v12
    asm volatile("vfrsub.vf v12, v20, %0" :: "f"(k12)); // 12/21 − p8
    asm volatile("vfrsub.vf v28, v16, %0" :: "f"(k8));  // 8/21 − p4
    asm volatile("vfmax.vv v12, v12, v28");
    asm volatile("vfrsub.vf v28, v20, %0" :: "f"(k20)); // 20/21 − p8
    asm volatile("vfmin.vv v12, v12, v28");

    // l45 → v20
    asm volatile("vfsub.vf v20, v16, %0" :: "f"(k4));   // p4 − 4/21
    asm volatile("vfrsub.vf v28, v16, %0" :: "f"(k12)); // 12/21 − p4
    asm volatile("vfmin.vv v20, v20, v28");

    // · rcp
    asm volatile("vfmul.vv v4,  v4,  v24");
    asm volatile("vfmul.vv v12, v12, v24");
    asm volatile("vfmul.vv v20, v20, v24");

    asm volatile("vfmin.vf v4, v4, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v4, v4, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v4, v4, %0" :: "f"(quant_const));

    asm volatile("vfmin.vf v12, v12, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v12, v12, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v12, v12, %0" :: "f"(quant_const));

    asm volatile("vfmin.vf v20, v20, %0" :: "f"(RANGE_LIMIT_FLOAT));
    asm volatile("vfmax.vf v20, v20, %0" :: "f"(RANGE_LIMIT_FLOAT_NEG));
    asm volatile("vfmul.vf v20, v20, %0" :: "f"(quant_const));
    asm volatile("vfmerge.vfm v4,  v4,  %0, v0" :: "f"(0.0f));
    asm volatile("vfmerge.vfm v12, v12, %0, v0" :: "f"(0.0f));
    asm volatile("vfmerge.vfm v20, v20, %0, v0" :: "f"(0.0f));

    asm volatile("vsetvli zero, zero, e16, m2, ta, mu");
    asm volatile("fsrmi 1");
    asm volatile("vfncvt.f.f.w v0,  v4");
    asm volatile("vfncvt.f.f.w v24, v12");
    asm volatile("vfncvt.f.f.w v28, v20");
    asm volatile("vsetvli zero, zero, e8, m1, ta, mu");
    asm volatile("fsrmi 4");
    asm volatile("vfncvt.x.f.w v4,  v0");
    asm volatile("vfncvt.x.f.w v12, v24");
    asm volatile("vfncvt.x.f.w v20, v28");
    asm volatile("vsetvli zero, %0, e16, m1, ta, ma" :: "r"(vl / 2));
    asm volatile("vsse16.v v4,  (%0), %1" :: "r"(llrs),     "r"(stride6) : "memory");
    asm volatile("vsse16.v v12, (%0), %1" :: "r"(llrs + 2), "r"(stride6) : "memory");
    asm volatile("vsse16.v v20, (%0), %1" :: "r"(llrs + 4), "r"(stride6) : "memory");
    asm volatile("fsrmi 0");
    remaining  -= vl;
    symbols    += vl;
    llrs       += 3 * vl;
    noise_vars += vl/2;
} while (remaining > 0);
}