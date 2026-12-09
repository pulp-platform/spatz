// Defines all matmul kernels: 3 shapes x 8 layouts x 11 datatypes = 264 functions.
// For each datatype, kernels/matmul_layouts.inc includes the 24 (shape, layout) headers
// with FUNC_NAME built by MATMUL_NAME from MM_DTA/MM_DTB/MM_DTC (the name tokens, e.g. BF16)
// and DTA/DTB/DTC set to the hardware datatype codes (e.g. __FP16ALT__).
#include <quadrilatero.h>

// INT8 x INT8 -> INT32
#define MM_DTA INT8
#define MM_DTB INT8
#define MM_DTC INT32
#define DTA __INT8__
#define DTB __INT8__
#define DTC __INT32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// INT16 x INT16 -> INT32
#define MM_DTA INT16
#define MM_DTB INT16
#define MM_DTC INT32
#define DTA __INT16__
#define DTB __INT16__
#define DTC __INT32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// INT32 x INT32 -> INT32
#define MM_DTA INT32
#define MM_DTB INT32
#define MM_DTC INT32
#define DTA __INT32__
#define DTB __INT32__
#define DTC __INT32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// FP8 x FP8 -> FP32
#define MM_DTA FP8
#define MM_DTB FP8
#define MM_DTC FP32
#define DTA __FP8__
#define DTB __FP8__
#define DTC __FP32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// FP16 x FP16 -> FP32
#define MM_DTA FP16
#define MM_DTB FP16
#define MM_DTC FP32
#define DTA __FP16__
#define DTB __FP16__
#define DTC __FP32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// FP32 x FP32 -> FP32
#define MM_DTA FP32
#define MM_DTB FP32
#define MM_DTC FP32
#define DTA __FP32__
#define DTB __FP32__
#define DTC __FP32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// UINT8 x UINT8 -> UINT32
#define MM_DTA UINT8
#define MM_DTB UINT8
#define MM_DTC UINT32
#define DTA __UINT8__
#define DTB __UINT8__
#define DTC __UINT32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// UINT16 x UINT16 -> UINT32
#define MM_DTA UINT16
#define MM_DTB UINT16
#define MM_DTC UINT32
#define DTA __UINT16__
#define DTB __UINT16__
#define DTC __UINT32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// UINT32 x UINT32 -> UINT32
#define MM_DTA UINT32
#define MM_DTB UINT32
#define MM_DTC UINT32
#define DTA __UINT32__
#define DTB __UINT32__
#define DTC __UINT32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// FP8ALT x FP8ALT -> FP32
#define MM_DTA FP8ALT
#define MM_DTB FP8ALT
#define MM_DTC FP32
#define DTA __FP8ALT__
#define DTB __FP8ALT__
#define DTC __FP32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

// BF16 x BF16 -> FP32
#define MM_DTA BF16
#define MM_DTB BF16
#define MM_DTC FP32
#define DTA __FP16ALT__
#define DTB __FP16ALT__
#define DTC __FP32__
#include "matmul_layouts.inc"
#undef DTA
#undef DTB
#undef DTC
#undef MM_DTA
#undef MM_DTB
#undef MM_DTC

