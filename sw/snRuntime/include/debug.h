// Copyright 2020 ETH Zurich and University of Bologna.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__SNRT_USE_TRACE)

#include "printf.h"

#define snrt_msg(fmt, x...)                                             \
    do {                                                                \
        printf("[\033[35mSNRT(%d,%d)\033[0m] " fmt, snrt_cluster_idx(), \
               snrt_cluster_core_idx(), ##x);                           \
    } while (0)

#define SNRT_TRACE_INIT 0
#define SNRT_TRACE_ALLOC 1

#define snrt_trace(trace, x...) \
    do {                        \
        snrt_msg(x);            \
    } while (0)

#else

#define snrt_trace(x...) \
    do {                 \
    } while (0)

#endif  // defined(__SNRT_USE_TRACE)

#if !defined(SNRT_PRINTF_NO_DOUBLE) && !defined(SNRT_PRINTF_HAS_DOUBLE) && \
    defined(QUADRILATERO)
#define SNRT_PRINTF_NO_DOUBLE
#endif

#if defined(__SNRT_USE_PRINT)

#include "printf.h"

#if defined(SNRT_PRINTF_NO_DOUBLE)

static inline unsigned int __snrt_f32_bits(float x) {
    union {
        float f;
        unsigned int u;
    } v;
    v.f = x;
    return v.u;
}

#define __SNRT_PF_ARG(x) \
    _Generic((x), float: __snrt_f32_bits(_Generic((x), float: (x), default: 0.0f)), default: (x))

#define __SNRT_PF_NARGS_(_1, _2, _3, _4, _5, _6, _7, _8, _9, _10, _11, _12, N, ...) N
#define __SNRT_PF_NARGS(...) \
    __SNRT_PF_NARGS_(__VA_ARGS__, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0)
#define __SNRT_PF_CAT_(a, b) a##b
#define __SNRT_PF_CAT(a, b) __SNRT_PF_CAT_(a, b)
#define __SNRT_PF_A1(a) __SNRT_PF_ARG(a)
#define __SNRT_PF_A2(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A1(__VA_ARGS__)
#define __SNRT_PF_A3(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A2(__VA_ARGS__)
#define __SNRT_PF_A4(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A3(__VA_ARGS__)
#define __SNRT_PF_A5(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A4(__VA_ARGS__)
#define __SNRT_PF_A6(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A5(__VA_ARGS__)
#define __SNRT_PF_A7(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A6(__VA_ARGS__)
#define __SNRT_PF_A8(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A7(__VA_ARGS__)
#define __SNRT_PF_A9(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A8(__VA_ARGS__)
#define __SNRT_PF_A10(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A9(__VA_ARGS__)
#define __SNRT_PF_A11(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A10(__VA_ARGS__)
#define __SNRT_PF_A12(a, ...) __SNRT_PF_ARG(a), __SNRT_PF_A11(__VA_ARGS__)

#define PRINTF(...) \
    printf(__SNRT_PF_CAT(__SNRT_PF_A, __SNRT_PF_NARGS(__VA_ARGS__))(__VA_ARGS__))

#else

#define PRINTF(...) printf(__VA_ARGS__)

#endif

#else

#define PRINTF(...) ((void)0)

#endif

#ifdef __cplusplus
}
#endif
