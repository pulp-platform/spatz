# Copyright 2020 ETH Zurich and University of Bologna.
# Licensed under the Apache License, Version 2.0, see LICENSE for details.
# SPDX-License-Identifier: Apache-2.0

cmake_minimum_required(VERSION 3.13)

# Allow spatzBenchmarks to be built as a standalone library.
if (CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    list(APPEND CMAKE_MODULE_PATH ${CMAKE_CURRENT_SOURCE_DIR}/../cmake)
    set(CMAKE_TOOLCHAIN_FILE toolchain-gcc CACHE STRING "Toolchain to use")

    project(Benchmarks LANGUAGES C ASM)
    include(SnitchUtilities)

    # Build the runtime.
    add_subdirectory(../snRuntime snRuntime)
endif()

add_compile_options(-O3 -g -ffunction-sections)

# These sources contain hand-written RVV inline assembly: opt into the
# encode-everything march (the toolchain default deliberately omits 'v';
# the last -march on the command line wins). The rv64uv sources include
# EEW=64 asm that isn't all `#if ELEN==64`-guarded, so unlike the benchmark
# kernels they need the full-encoding march even on ELEN=32 builds -- which
# DO run in CI. This matches the pre-bump toolchain, where riscvTests
# inherited the full default march on every config; the tests' own
# `#if ELEN==64` guards handle per-config behavior. Compiler-side
# vectorization stays disabled through the toolchain-wide kill switches.
if(DEFINED SPATZ_MARCH_ENCODE_ALL)
    add_compile_options("$<$<COMPILE_LANGUAGE:C,CXX,ASM>:-march=${SPATZ_MARCH_ENCODE_ALL}>")
elseif(DEFINED SPATZ_MARCH_VECTOR)
    add_compile_options("$<$<COMPILE_LANGUAGE:C,CXX>:-march=${SPATZ_MARCH_VECTOR}>")
endif()
add_compile_options(-DELEN=${ELEN})

include_directories(include)
include_directories(${SNRUNTIME_INCLUDE_DIRS})
include_directories(isa/macros/vector)

# Tests
enable_testing()
set(SNITCH_TEST_PREFIX riscvTests-)

add_snitch_test(vsetvli isa/rv64uv/vsetvli.c)

add_snitch_test(vadd  isa/rv64uv/vadd.c)
add_snitch_test(vsub  isa/rv64uv/vsub.c)
add_snitch_test(vrsub isa/rv64uv/vrsub.c)

add_snitch_test(vls       isa/rv64uv/vls.c)
add_snitch_test(vloxei    isa/rv64uv/vloxei.c)
add_snitch_test(vls_chain isa/rv64uv/vls_chain.c)
add_snitch_test(vsuxei isa/rv64uv/vsuxei.c)

add_snitch_test(vlseg    isa/rv64uv/vlseg.c)
add_snitch_test(vsseg    isa/rv64uv/vsseg.c)

add_snitch_test(vwadd  isa/rv64uv/vwadd.c)
add_snitch_test(vwaddu isa/rv64uv/vwaddu.c)
add_snitch_test(vwsub  isa/rv64uv/vwsub.c)
add_snitch_test(vwsubu isa/rv64uv/vwsubu.c)

add_snitch_test(vand isa/rv64uv/vand.c)
add_snitch_test(vor  isa/rv64uv/vor.c)
add_snitch_test(vxor isa/rv64uv/vxor.c)

add_snitch_test(vsll isa/rv64uv/vsll.c)
add_snitch_test(vsrl isa/rv64uv/vsrl.c)
add_snitch_test(vsra isa/rv64uv/vsra.c)

add_snitch_test(vmin  isa/rv64uv/vmin.c)
add_snitch_test(vminu isa/rv64uv/vminu.c)
add_snitch_test(vmax  isa/rv64uv/vmax.c)
add_snitch_test(vmaxu isa/rv64uv/vmaxu.c)

add_snitch_test(vmul    isa/rv64uv/vmul.c)
add_snitch_test(vmulh   isa/rv64uv/vmulh.c)
add_snitch_test(vmulhu  isa/rv64uv/vmulhu.c)
add_snitch_test(vmulhsu isa/rv64uv/vmulhsu.c)

add_snitch_test(vwmul   isa/rv64uv/vwmul.c)
add_snitch_test(vwmulu  isa/rv64uv/vwmulu.c)
add_snitch_test(vwmulsu isa/rv64uv/vwmulsu.c)

add_snitch_test(vmacc  isa/rv64uv/vmacc.c)
add_snitch_test(vmadd  isa/rv64uv/vmadd.c)
add_snitch_test(vnmsac isa/rv64uv/vnmsac.c)
add_snitch_test(vnmsub isa/rv64uv/vnmsub.c)

add_snitch_test(vwmacc   isa/rv64uv/vwmacc.c)
add_snitch_test(vwmaccu  isa/rv64uv/vwmaccu.c)
add_snitch_test(vwmaccus isa/rv64uv/vwmaccus.c)
add_snitch_test(vwmaccsu isa/rv64uv/vwmaccsu.c)

add_snitch_test(vredsum  isa/rv64uv/vredsum.c)
add_snitch_test(vredand  isa/rv64uv/vredand.c)
add_snitch_test(vredor   isa/rv64uv/vredor.c)
add_snitch_test(vredxor  isa/rv64uv/vredxor.c)
add_snitch_test(vredmin  isa/rv64uv/vredmin.c)
add_snitch_test(vredminu isa/rv64uv/vredminu.c)
add_snitch_test(vredmax  isa/rv64uv/vredmax.c)
add_snitch_test(vredmaxu isa/rv64uv/vredmaxu.c)

add_snitch_test(vmv isa/rv64uv/vmv.c)

add_snitch_test(vslide1up   isa/rv64uv/vslide1up.c)
add_snitch_test(vslideup    isa/rv64uv/vslideup.c)
add_snitch_test(vslide1down isa/rv64uv/vslide1down.c)
add_snitch_test(vslidedown  isa/rv64uv/vslidedown.c)
add_snitch_test(vfslide1down  isa/rv64uv/vfslide1down.c)
add_snitch_test(vfslide1up  isa/rv64uv/vfslide1up.c)

add_snitch_test(vdiv  isa/rv64uv/vdiv.c)
add_snitch_test(vdivu isa/rv64uv/vdivu.c)
add_snitch_test(vrem  isa/rv64uv/vrem.c)
add_snitch_test(vremu isa/rv64uv/vremu.c)

add_snitch_test(vfadd  isa/rv64uv/vfadd.c)
add_snitch_test(vfsub  isa/rv64uv/vfsub.c)
add_snitch_test(vfrsub isa/rv64uv/vfrsub.c)
add_snitch_test(vfdiv  isa/rv64uv/vfdiv.c)
add_snitch_test(vfsqrt isa/rv64uv/vfsqrt.c)

add_snitch_test(vfmin isa/rv64uv/vfmin.c)
add_snitch_test(vfmax isa/rv64uv/vfmax.c)

add_snitch_test(vmfeq isa/rv64uv/vmfeq.c)
add_snitch_test(vmfne isa/rv64uv/vmfne.c)
add_snitch_test(vmflt isa/rv64uv/vmflt.c)
add_snitch_test(vmfle isa/rv64uv/vmfle.c)
add_snitch_test(vmfgt isa/rv64uv/vmfgt.c)
add_snitch_test(vmfge isa/rv64uv/vmfge.c)

add_snitch_test(vfmul   isa/rv64uv/vfmul.c)
add_snitch_test(vfmacc  isa/rv64uv/vfmacc.c)
add_snitch_test(vfnmacc isa/rv64uv/vfnmacc.c)
add_snitch_test(vfmsac  isa/rv64uv/vfmsac.c)
add_snitch_test(vfnmsac isa/rv64uv/vfnmsac.c)
add_snitch_test(vfmadd  isa/rv64uv/vfmadd.c)
add_snitch_test(vfnmadd isa/rv64uv/vfnmadd.c)
add_snitch_test(vfmsub  isa/rv64uv/vfmsub.c)
add_snitch_test(vfnmsub isa/rv64uv/vfnmsub.c)

add_snitch_test(vfredmin  isa/rv64uv/vfredmin.c)
add_snitch_test(vfredmax  isa/rv64uv/vfredmax.c)
add_snitch_test(vfredosum isa/rv64uv/vfredosum.c)
add_snitch_test(vfredusum isa/rv64uv/vfredusum.c)

add_snitch_test(vfwadd   isa/rv64uv/vfwadd.c)
add_snitch_test(vfwsub   isa/rv64uv/vfwsub.c)
add_snitch_test(vfwmul   isa/rv64uv/vfwmul.c)
add_snitch_test(vfwmacc  isa/rv64uv/vfwmacc.c)
add_snitch_test(vfwmsac  isa/rv64uv/vfwmsac.c)
add_snitch_test(vfwnmsac isa/rv64uv/vfwnmsac.c)

add_snitch_test(vfsgnj  isa/rv64uv/vfsgnj.c)
add_snitch_test(vfsgnjn isa/rv64uv/vfsgnjn.c)
add_snitch_test(vfsgnjx isa/rv64uv/vfsgnjx.c)

add_snitch_test(vfcvt  isa/rv64uv/vfcvt.c)
add_snitch_test(vfncvt isa/rv64uv/vfncvt.c)

add_snitch_test(vfmv isa/rv64uv/vfmv.c)
add_snitch_test(fl_narrow isa/rv64uv/fl_narrow.c)

add_snitch_test(invalid isa/rv64uv/invalid.c)
set_property(TEST ${SNITCH_TEST_PREFIX}rtl-invalid PROPERTY WILL_FAIL TRUE)

add_snitch_test(vmand isa/rv64uv/vmand.c)
add_snitch_test(vmor isa/rv64uv/vmor.c)
add_snitch_test(vmandnot isa/rv64uv/vmandnot.c)
add_snitch_test(vmnand isa/rv64uv/vmnand.c)
add_snitch_test(vmnor isa/rv64uv/vmnor.c)
add_snitch_test(vmornot isa/rv64uv/vmornot.c)
add_snitch_test(vmxnor isa/rv64uv/vmxnor.c)
add_snitch_test(vmxor isa/rv64uv/vmxor.c)

add_snitch_test(vmseq isa/rv64uv/vmseq.c)
add_snitch_test(vmsgt isa/rv64uv/vmsgt.c)
add_snitch_test(vmsgtu isa/rv64uv/vmsgtu.c)
add_snitch_test(vmsle isa/rv64uv/vmsle.c)
add_snitch_test(vmsleu isa/rv64uv/vmsleu.c)
add_snitch_test(vmslt isa/rv64uv/vmslt.c)
add_snitch_test(vmsltu isa/rv64uv/vmsltu.c)
add_snitch_test(vmsne isa/rv64uv/vmsne.c)

add_snitch_test(vle8 isa/rv64uv/vle8.c)
add_snitch_test(vle16 isa/rv64uv/vle16.c)
add_snitch_test(vle32 isa/rv64uv/vle32.c)
add_snitch_test(vle64 isa/rv64uv/vle64.c)
add_snitch_test(vse8 isa/rv64uv/vse8.c)
add_snitch_test(vse16 isa/rv64uv/vse16.c)
add_snitch_test(vse32 isa/rv64uv/vse32.c)
add_snitch_test(vse64 isa/rv64uv/vse64.c)
add_snitch_test(vss isa/rv64uv/vss.c)

add_snitch_test(vill isa/rv64uv/vill.c)
set_property(TEST ${SNITCH_TEST_PREFIX}rtl-vill PROPERTY WILL_FAIL TRUE)

add_snitch_test(scalar isa/rv64uv/scalar.c)

# DIMC tests require the DIMC cluster configuration (VLEN=1024).
option(SPATZ_DIMC_TESTS "Build DIMC instruction regressions" OFF)
if(BUILD_TESTS AND SPATZ_DIMC_TESTS)
    add_snitch_test(sfvqmmacc isa/rv64uv/sfvqmmacc.c)
endif()

option(SPATZ_DIMC_VMVM_TESTS "Build DIMC matrix scheduling regressions" OFF)
if(BUILD_TESTS AND SPATZ_DIMC_VMVM_TESTS)
    find_package(Python3 COMPONENTS Interpreter REQUIRED)
    set(DIMC_MATRIX_HEADER "${CMAKE_CURRENT_BINARY_DIR}/dimc_test_matrices.h")
    execute_process(COMMAND ${Python3_EXECUTABLE}
        ${CMAKE_CURRENT_SOURCE_DIR}/gen_dimc_test_matrices.py ${DIMC_MATRIX_HEADER}
        RESULT_VARIABLE DIMC_GENERATOR_STATUS)
    if(NOT DIMC_GENERATOR_STATUS EQUAL 0)
        message(FATAL_ERROR "DIMC test matrix generation failed")
    endif()
    foreach(dimc_matrix_target vmvm_resnet_overlap vmvm_resnet_transition vmvm_resnet_b8)
        if(dimc_matrix_target STREQUAL "vmvm_resnet_overlap")
            set(dimc_matrix_source vmvm_resnet_overlap)
        else()
            set(dimc_matrix_source vmvm_resnet_transition)
        endif()
        add_snitch_test(${dimc_matrix_target}_check isa/rv64uv/${dimc_matrix_source}.c)
        target_compile_definitions(test-riscvTests-${dimc_matrix_target}_check PRIVATE
            RESNET_OVERLAP_HEADER="${DIMC_MATRIX_HEADER}" RESNET_OVERLAP_CHECK=1)
    endforeach()
    target_compile_definitions(test-riscvTests-vmvm_resnet_b8_check PRIVATE RESNET_PSUM_B8_GENERAL=1)

endif()

# The existing ResNet workload suite consists of five convolution shapes and
# the final fully connected layer. These are GEMM tests, not full inference.
option(SPATZ_DIMC_RESNET_TESTS "Build all six existing ResNet DIMC workloads" OFF)
set(DIMC_RESNET_RUN_ROWS "0" CACHE STRING "Rows to check per convolution (0 means all)")
option(SPATZ_DIMC_FEATURE_RESERVATION "Use the standalone DIMC fixed-width ResNet schedules" OFF)
if(BUILD_TESTS AND SPATZ_DIMC_RESNET_TESTS)
    find_package(Python3 COMPONENTS Interpreter REQUIRED)
    if(NOT DIMC_RESNET_RUN_ROWS MATCHES "^[0-9]+$")
        message(FATAL_ERROR "DIMC_RESNET_RUN_ROWS must be a non-negative integer")
    endif()
    math(EXPR dimc_resnet_tail "${DIMC_RESNET_RUN_ROWS} % 8")
    if(NOT dimc_resnet_tail EQUAL 0)
        message(FATAL_ERROR "DIMC_RESNET_RUN_ROWS must be 0 or a multiple of 8 for the B8 register schedule")
    endif()
    set(dimc_resnet_layers Conv1 Conv2 Conv3 Conv4 Conv5 FinalFC)
    set(dimc_resnet_rows 12544 3136 784 196 49 1)
    set(dimc_resnet_logical_k 147 576 1152 2304 4608 2048)
    set(dimc_resnet_padded_k 256 640 1152 2304 4608 2048)
    set(dimc_resnet_cols 64 64 128 256 512 1000)
    foreach(index RANGE 0 5)
        list(GET dimc_resnet_layers ${index} layer)
        list(GET dimc_resnet_rows ${index} rows)
        list(GET dimc_resnet_logical_k ${index} logical_k)
        list(GET dimc_resnet_padded_k ${index} padded_k)
        list(GET dimc_resnet_cols ${index} cols)
        set(header "${CMAKE_CURRENT_BINARY_DIR}/dimc_resnet_${layer}.h")
        execute_process(COMMAND ${Python3_EXECUTABLE}
            ${CMAKE_CURRENT_SOURCE_DIR}/gen_dimc_test_matrices.py ${header}
            --rows ${rows} --k ${padded_k} --logical-k ${logical_k} --cols ${cols}
            RESULT_VARIABLE generator_status)
        if(NOT generator_status EQUAL 0)
            message(FATAL_ERROR "DIMC ${layer} matrix generation failed")
        endif()
        set(target vmvm_resnet_${layer}_check)
        set(schedule_dir isa/rv64uv)
        if(SPATZ_DIMC_FEATURE_RESERVATION)
            if(layer STREQUAL "Conv3")
                set(schedule_dir isa/rv64uv/reservation/conv3)
            else()
                set(schedule_dir isa/rv64uv/reservation/resnet)
            endif()
        endif()
        add_snitch_test(${target} ${schedule_dir}/vmvm_resnet_transition.c)
        if(SPATZ_DIMC_FEATURE_RESERVATION)
            target_include_directories(test-riscvTests-${target} PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/isa/rv64uv)
            target_compile_definitions(test-riscvTests-${target} PRIVATE RESNET_FIXED_VTYPE=1)
        endif()
        target_compile_definitions(test-riscvTests-${target} PRIVATE
            RESNET_OVERLAP_HEADER="${header}" RESNET_OVERLAP_CHECK=1
            RESNET_PSUM_B8_GENERAL=1)
        if(DIMC_RESNET_RUN_ROWS GREATER 0 AND NOT layer STREQUAL "FinalFC")
            if(DIMC_RESNET_RUN_ROWS LESS rows)
                set(run_rows ${DIMC_RESNET_RUN_ROWS})
            else()
                set(run_rows ${rows})
            endif()
            target_compile_definitions(test-riscvTests-${target} PRIVATE
                RESNET_RUN_ROWS=${run_rows})
        endif()
    endforeach()
endif()
