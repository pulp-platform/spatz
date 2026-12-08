#!/usr/bin/env python3
# Copyright 2026 ETH Zurich and University of Bologna.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0

# Author: Ihor Sachok <ihor.sachok@unibo.it>

import numpy as np
import argparse
import pathlib
import hjson

np.random.seed(42)
global verbose

LLR_MAX = 120
RANGE_LIMIT = np.float32(20.0)
NEAR_ZERO = np.float32(1e-9)
M_SQRT1_42 = np.float32(1.0) / np.sqrt(np.float32(42.0))

_f = np.float32
INTERVAL_WIDTH_01 = _f(2.0) * M_SQRT1_42
SLOPE_01 = np.array([16, 12, 8, 4, 4, 8, 12, 16], _f) * M_SQRT1_42
INTERCEPT_01 = np.array([24, 12, 4, 0, 0, -4, -12, -24], _f) / _f(21)

INTERVAL_WIDTH_23 = _f(2.0) * M_SQRT1_42
SLOPE_23 = np.array([8, 4, 4, 8, -8, -4, -4, -8], _f) * M_SQRT1_42
INTERCEPT_23 = np.array([20, 8, 8, 12, 12, 8, 8, 20], _f) / _f(21)

INTERVAL_WIDTH_45 = _f(4.0) * M_SQRT1_42
SLOPE_45 = np.array([4, -4, 4, -4], _f) * M_SQRT1_42
INTERCEPT_45 = np.array([12, -4, -4, 12], _f) / _f(21)


def float_lit(x):
    """C float literal that is always valid (1 -> 1.0f, inf -> INFINITY, nan -> NAN)."""
    x = float(x)
    if np.isnan(x):
        return "NAN"
    if np.isinf(x):
        return "INFINITY" if x > 0 else "-INFINITY"
    s = "{:.9g}".format(x)
    if not any(c in s for c in ".en"):
        s += ".0"
    return s + "f"


def array_to_cstr_float(a):
    out = "{"
    for el in np.asarray(a, dtype=np.float32).flat:
        out += float_lit(el) + ", "
    return out[:-2] + "}"


def emit_header_file(**kwargs):
    file_path = pathlib.Path(__file__).parent.parent / "data"
    file_path.mkdir(parents=True, exist_ok=True)
    emit_str = (
        "// Copyright 2026 ETH Zurich and University of Bologna.\n"
        + "// Licensed under the Apache License, Version 2.0, see LICENSE for details.\n"
        + "// SPDX-License-Identifier: Apache-2.0\n\n"
        + "// This file was generated automatically.\n\n"
    )
    name = "data_" + str(kwargs["nof_symbols"])
    if kwargs.get("tag"):
        name += "_" + str(kwargs["tag"])
    file = file_path / (name + ".h")
    emit_str += emit_demodulate_soft_qam64_layer(**kwargs)
    with file.open("w") as f:
        f.write(emit_str)
    if verbose:
        print("Wrote", file)


def emit_demodulate_soft_qam64_layer(**kwargs):
    nof_symbols = kwargs["nof_symbols"]

    layer_str = ""
    layer_str += f"const uint32_t nof_symbols_dram = {nof_symbols};\n\n"
    layer_str += (
        f'float symbols_dram [{2 * nof_symbols}] __attribute__((section(".data"))) = '
        + array_to_cstr_float(kwargs["symbols"])
        + ";\n\n"
    )
    layer_str += (
        f'float noise_vars_dram [{nof_symbols}] __attribute__((section(".data"))) = '
        + array_to_cstr_float(kwargs["noise_vars"])
        + ";\n\n"
    )
    # QAM64: six LLRs per symbol: l01(Re), l01(Im), l23(Re), l23(Im), l45(Re), l45(Im).
    layer_str += (
        f'int8_t llrs_result_dram [{6 * nof_symbols}] __attribute__((section(".data"))) = '
        + "{" + ", ".join(str(int(v)) for v in kwargs["llrs_result"]) + "}"
        + ";\n\n\n"
    )
    return layer_str


def golden(symbols, noise_vars):
    """float32 reference, same operation order as the RVV kernel and the
    srsRAN AVX2/NEON path (mm256::interval_function):
         rcp  = 1 / noise_var                       (0 if !(noise_var > 0))
         idx  = clamp(floor(x * (1/w)) + n/2, 0, n-1)
         l    = (SLOPE[idx] * x + INTERCEPT[idx]) * rcp
         l    = 0 if |x| <= near_zero               (per component)
         llr  = round(clip(l, +-20) * 6)            (half away from zero)
       Bits 01 and 23: w = 2*M_SQRT1_42, n = 8. Bits 45: w = 4*M_SQRT1_42, n = 4.
       Output per symbol k: l01(Re_k), l01(Im_k), l23(Re_k), l23(Im_k),
                            l45(Re_k), l45(Im_k)."""
    f32 = np.float32
    with np.errstate(all="ignore"):
        rcp = np.where(noise_vars > 0, f32(1.0) / noise_vars, f32(0.0)).astype(f32)
    rcp = np.repeat(rcp, 2)  # one rcp per Re and per Im

    x = symbols.astype(f32)

    def interval_function(width, nof_intervals, slopes, intercepts):
        rcp_width = (f32(1.0) / width).astype(f32)
        t = (x * rcp_width).astype(f32)
        idx = np.floor(t).astype(np.int64) + nof_intervals // 2
        idx = np.clip(idx, 0, nof_intervals - 1)
        l = (slopes[idx] * x).astype(f32)
        l = (l + intercepts[idx]).astype(f32)
        l = (l * rcp).astype(f32)
        l[np.abs(x) <= NEAR_ZERO] = 0
        return l

    l01 = interval_function(INTERVAL_WIDTH_01, 8, SLOPE_01, INTERCEPT_01)
    l23 = interval_function(INTERVAL_WIDTH_23, 8, SLOPE_23, INTERCEPT_23)
    l45 = interval_function(INTERVAL_WIDTH_45, 4, SLOPE_45, INTERCEPT_45)

    def quantize(v):
        v = np.clip(v, -RANGE_LIMIT, RANGE_LIMIT).astype(f32)
        v = (v * f32(LLR_MAX / RANGE_LIMIT)).astype(f32)
        # std::round: half away from zero (f32 -> f64 is exact, so +0.5 is exact)
        v = v.astype(np.float64)
        return np.sign(v) * np.floor(np.abs(v) + 0.5)

    q01 = quantize(l01).reshape(-1, 2)  # [b0, b1] per symbol
    q23 = quantize(l23).reshape(-1, 2)  # [b2, b3] per symbol
    q45 = quantize(l45).reshape(-1, 2)  # [b4, b5] per symbol
    return np.concatenate([q01, q23, q45], axis=1).reshape(-1).astype(np.int8)


def gen_symbols(n):
    """Complex symbols, re/im interleaved, uniform in [-1.2, 1.2].
    The outer 64QAM level is 7*M_SQRT1_42 ~ 1.08 and the outer interval
    starts at 6*M_SQRT1_42 ~ 0.93, so all intervals are covered."""
    out = np.empty(2 * n, dtype=np.float32)
    out[0::2] = np.random.uniform(-1.2, 1.2, n)
    out[1::2] = np.random.uniform(-1.2, 1.2, n)
    return out


def build_noise(param, nof_symbols):
    """Own noise_var for every symbol, uniform in [0.05, 1.0].
    |l01| <= 16*M_SQRT1_42*1.2 - 24/21 ~ 1.82, so it reaches the clip limit 20
    only for nv < ~0.09: the range gives both clipped and unclipped LLRs.
    With probability zero_prob noise_var is 0."""
    nv = np.random.uniform(0.05, 1.0, nof_symbols).astype(np.float32)
    nv[np.random.rand(nof_symbols) < param.get("zero_prob", 0.0)] = 0.0
    return nv


def main():
    parser = argparse.ArgumentParser(description="Generate data for kernels")
    parser.add_argument(
        "-c",
        "--cfg",
        type=pathlib.Path,
        required=True,
        help="Select param config file kernel",
    )
    parser.add_argument("-v", "--verbose", action="store_true", help="Set verbose")
    args = parser.parse_args()

    global verbose
    verbose = args.verbose

    with args.cfg.open() as f:
        param = hjson.loads(f.read())

    nof_symbols = param["nof_symbols"]
    tag = param.get("tag", "")

    symbols = gen_symbols(nof_symbols)
    noise_vars = build_noise(param, nof_symbols)

    kwargs = {
        "nof_symbols": nof_symbols,
        "tag": tag,
        "symbols": symbols,
        "noise_vars": noise_vars,
        "llrs_result": golden(symbols, noise_vars),
    }
    emit_header_file(**kwargs)


if __name__ == "__main__":
    main()