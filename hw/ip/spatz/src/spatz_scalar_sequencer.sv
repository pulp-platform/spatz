// Copyright 2023 ETH Zurich and University of Bologna.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Author: Matheus Cavalcante, ETH Zurich
//
// The FPU sequencer gives basic FPU capabilities to Spatz. It manages the
// floating-point scalar register file, and floating point memory requests.

module spatz_scalar_sequencer
  import spatz_pkg::*;
  import rvv_pkg::*;
  import fpnew_pkg::*;
  import reqrsp_pkg::*;
  import cf_math_pkg::idx_width; #(
    // Memory request
    parameter type dreq_t            = logic,
    parameter type drsp_t            = logic,
    // Snitch interface
    parameter type spatz_issue_req_t = logic,
    parameter type spatz_issue_rsp_t = logic,
    parameter type spatz_rsp_t       = logic,

    parameter int unsigned AddrWidth           = 32,
    parameter int unsigned DataWidth           = FLEN,
    parameter int unsigned NumOutstandingLoads = 1,
    localparam int unsigned IdWidth = cf_math_pkg::idx_width(NumOutstandingLoads)
  ) (
    input  logic             clk_i,
    input  logic             rst_ni,
    // Snitch interface
    input  spatz_issue_req_t [2:0] issue_req_i,
    input  logic             [2:0] issue_valid_i,
    output logic             [2:0] issue_ready_o,
    output spatz_issue_rsp_t [2:0] issue_rsp_o,
    output spatz_rsp_t       [2:0] resp_o,
    output logic             [2:0] resp_valid_o,
    input  logic             [2:0] resp_ready_i,
    // Spatz interface
    output spatz_issue_req_t [2:0] issue_req_o,
    output logic             [2:0] issue_valid_o,
    input  logic             [2:0] issue_ready_i,
    input  spatz_issue_rsp_t [2:0] issue_rsp_i,
    input  spatz_rsp_t       [2:0] resp_i,
    input  logic             [2:0] resp_valid_i,
    output logic             [2:0] resp_ready_o,
    // Memory interface
`ifdef MEMPOOL_SPATZ
    output logic             fp_lsu_mem_req_valid_o,
    input  logic             fp_lsu_mem_req_ready_i,
    input  logic             fp_lsu_mem_rsp_valid_i,
    output logic             fp_lsu_mem_rsp_ready_o,
`endif
    output dreq_t            [2:0] fp_lsu_mem_req_o,
    input  drsp_t            [2:0] fp_lsu_mem_rsp_i,
    output logic             [2:0] fp_lsu_mem_finished_o,
    output logic             [2:0] fp_lsu_mem_str_finished_o,
    // Spatz VLSU side channel
    input  logic             [2:0] spatz_mem_finished_i,
    input  logic             [2:0] spatz_mem_str_finished_i,
    output logic                   sequencer_correctable_fault_o
  );

`include "common_cells/registers.svh"
`include "common_cells/assertions.svh"
`include "reqrsp_interface/typedef.svh"

  // Capture requests that read and write to the scalar floating-point register file

  /////////////////
  //  Addresses  //
  /////////////////

  localparam int unsigned NrFPReg     = 32;
  localparam int unsigned FPRRegWidth = cf_math_pkg::idx_width(NrFPReg);
  localparam int unsigned NrReadPorts  = 3;
  localparam int unsigned NrWritePorts = 2;
  localparam int unsigned DataAlign    = $clog2(FLEN/8);
  localparam int unsigned LaqAddrWidth = (NumOutstandingLoads > 1) ? $clog2(NumOutstandingLoads) : 1;
  localparam bit          NaNBox       = 1'b1;

  typedef struct packed {
    logic [4:0]           tag;
    logic                 sign_ext;
    logic [DataAlign-1:0] offset;
    logic [1:0]           size;
  } laq_t;

  typedef struct packed {
    logic [NrFPReg-1:0]             sb;
    logic [2:0]                     acc_mem_cnt;
    logic [2:0]                     acc_mem_str_cnt;
    logic                           outstanding_store;
    logic                           fp_move_a_full;
    logic                           fp_move_b_full;
    logic [$bits(spatz_rsp_t)-1:0]  fp_move_a_data;
    logic [$bits(spatz_rsp_t)-1:0]  fp_move_b_data;
    laq_t [NumOutstandingLoads-1:0] laq_mem;
    logic [LaqAddrWidth-1:0]        laq_rptr;
    logic [LaqAddrWidth-1:0]        laq_wptr;
    logic [LaqAddrWidth:0]          laq_cnt;
    logic [NumOutstandingLoads-1:0] mem_mem;
    logic [LaqAddrWidth-1:0]        mem_rptr;
    logic [LaqAddrWidth-1:0]        mem_wptr;
    logic [LaqAddrWidth:0]          mem_cnt;
  } seq_t;

  seq_t       seq_d [3];
  seq_t       seq_q [3];
  seq_t       seq_v [3];
  logic [2:0] seq_err;

  logic [2:0][NrReadPorts-1:0][FPRRegWidth-1:0]  fpr_raddr_tmr;
  logic [2:0][NrReadPorts-1:0][FLEN-1:0]         fpr_rdata_tmr;
  logic [2:0][NrWritePorts-1:0][FPRRegWidth-1:0] fpr_waddr_tmr;
  logic [2:0][NrWritePorts-1:0][FLEN-1:0]        fpr_wdata_tmr;
  logic [2:0][NrWritePorts-1:0]                  fpr_we_tmr;
  logic                                          fpr_fault;

  for (genvar i = 0; i < 3; i++) begin : gen_tmr

  logic [FPRRegWidth-1:0] fd, fs1, fs2, fs3;
  assign fd  = issue_req_i[i].data_op[7 + FPRRegWidth - 1:7];
  assign fs1 = issue_req_i[i].data_op[15 + FPRRegWidth - 1:15];
  assign fs2 = issue_req_i[i].data_op[20 + FPRRegWidth - 1:20];
  assign fs3 = issue_req_i[i].data_op[27 + FPRRegWidth - 1:27];

  /////////////////////
  //  Register File  //
  /////////////////////

  logic [NrReadPorts-1:0][FPRRegWidth-1:0]  fpr_raddr;
  logic [NrReadPorts-1:0][FLEN-1:0]         fpr_rdata;
  logic [NrWritePorts-1:0][FPRRegWidth-1:0] fpr_waddr;
  logic [NrWritePorts-1:0][FLEN-1:0]        fpr_wdata;
  logic [NrWritePorts-1:0]                  fpr_we;

  assign fpr_raddr = {fs3, fs2, fs1};

  assign fpr_raddr_tmr[i] = fpr_raddr;
  assign fpr_rdata        = fpr_rdata_tmr[i];
  assign fpr_waddr_tmr[i] = fpr_waddr;
  assign fpr_wdata_tmr[i] = fpr_wdata;
  assign fpr_we_tmr[i]    = fpr_we;

  //////////////////
  //  Scoreboard  //
  //////////////////

  // Scoreboard
  logic [NrFPReg-1:0] sb_d, sb_q;
  assign sb_q        = seq_v[i].sb;
  assign seq_d[i].sb = sb_d;

  // Are we using the registers?
  logic use_fs1, use_fs2, use_fs3, use_fd;

  // Does this instruction write back to the scalar regfile?
  logic use_rd;

  // Are the operands available?
  logic operands_available;
  assign operands_available = !((use_fs1 && sb_q[fs1]) || (use_fs2 && sb_q[fs2]) || (use_fs3 && sb_q[fs3]) || (use_fd && sb_q[fd]));

  // Is this a move instruction between GPR and FPR?
  logic is_move;

  // Is this a load or a store?
  logic is_load;
  logic is_store;

  // Is this an instruction that executes in this sequencer?
  logic is_local;
  assign is_local = is_move || is_load || is_store;

  // Stalling?
  logic stall;
  logic lsu_stall;
  logic vlsu_stall;
  logic move_stall;
  assign stall = lsu_stall || vlsu_stall || move_stall || !operands_available || (!is_local && !issue_ready_i[i]);

  // Illegal instruction
  logic illegal_inst;

  // Are we retiring something?
  logic [1:0] retire;

  always_comb begin
    // Maintain state
    sb_d = sb_q;
    if (use_fd && !is_move && !stall)
      sb_d[fd] = 1'b1;
    if (retire[0])
      sb_d[fpr_waddr[0]] = 1'b0;
    if (retire[1])
      sb_d[fpr_waddr[1]] = 1'b0;
  end

  ///////////////////////////
  //  Instruction decoder  //
  ///////////////////////////

  typedef enum logic [1:0] {
    Byte     = 2'b00,
    HalfWord = 2'b01,
    Word     = 2'b10,
    Double   = 2'b11
  } ls_size_t;
  ls_size_t  ls_size;

  always_comb begin
    // We are not reading any operands
    use_fs1 = 1'b0;
    use_fs2 = 1'b0;
    use_fs3 = 1'b0;
    use_fd  = 1'b0;
    use_rd  = 1'b0;

    // Default element size
    ls_size  = Word;
    is_load  = 1'b0;
    is_store = 1'b0;
    is_move  = 1'b0;

    // Not an illegal instruction
    illegal_inst = 1'b0;

    if (issue_valid_i[i])
      unique casez (issue_req_i[i].data_op)
        // Byte Precision Floating-Point
        riscv_instr::FADD_B,
        riscv_instr::FSUB_B,
        riscv_instr::FMUL_B,
        riscv_instr::FDIV_B,
        riscv_instr::FSQRT_B,
        riscv_instr::FSGNJ_B,
        riscv_instr::FSGNJN_B,
        riscv_instr::FSGNJX_B,
        riscv_instr::FMIN_B,
        riscv_instr::FMAX_B,
        riscv_instr::FCLASS_B,
        riscv_instr::FLE_B,
        riscv_instr::FLT_B,
        riscv_instr::FEQ_B,
        riscv_instr::FCVT_B_W,
        riscv_instr::FCVT_B_WU,
        riscv_instr::FCVT_W_B,
        riscv_instr::FCVT_WU_B,
        riscv_instr::FMADD_B,
        riscv_instr::FMSUB_B,
        riscv_instr::FNMSUB_B,
        riscv_instr::FNMADD_B,
        riscv_instr::FCVT_B_H,
        riscv_instr::FCVT_H_B: begin
          if (RVF && (!(issue_req_i[i].data_op inside {riscv_instr::FDIV_B, riscv_instr::FSQRT_B}) || FDivSqrt)) begin
            use_fs1 = !(issue_req_i[i].data_op inside {riscv_instr::FCVT_B_W, riscv_instr::FCVT_B_WU});
            use_fs2 = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_B});
            use_fs3 = issue_req_i[i].data_op inside {riscv_instr::FMADD_B, riscv_instr::FMSUB_B, riscv_instr::FNMSUB_B, riscv_instr::FNMADD_B};
            use_fd  = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_B, riscv_instr::FLE_B, riscv_instr::FLT_B, riscv_instr::FEQ_B, riscv_instr::FCVT_W_B, riscv_instr::FCVT_WU_B});
          end else begin
            illegal_inst = 1'b1;
          end
        end
        riscv_instr::FMV_X_B: begin
          if (RVF) begin
            use_rd  = 1'b1;
            use_fs1 = 1'b1;
            is_move = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end
        riscv_instr::FMV_B_X: begin
          if (RVF) begin
            use_fd  = 1'b1;
            is_move = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end

        // Half Precision Floating-Point
        riscv_instr::FADD_H,
        riscv_instr::FSUB_H,
        riscv_instr::FMUL_H,
        riscv_instr::FDIV_H,
        riscv_instr::FSQRT_H,
        riscv_instr::FSGNJ_H,
        riscv_instr::FSGNJN_H,
        riscv_instr::FSGNJX_H,
        riscv_instr::FMIN_H,
        riscv_instr::FMAX_H,
        riscv_instr::FCLASS_H,
        riscv_instr::FLE_H,
        riscv_instr::FLT_H,
        riscv_instr::FEQ_H,
        riscv_instr::FCVT_H_W,
        riscv_instr::FCVT_H_WU,
        riscv_instr::FCVT_W_H,
        riscv_instr::FCVT_WU_H,
        riscv_instr::FMADD_H,
        riscv_instr::FMSUB_H,
        riscv_instr::FNMSUB_H,
        riscv_instr::FNMADD_H,
        riscv_instr::FCVT_H_S,
        riscv_instr::FCVT_S_H: begin
          if (RVF && (!(issue_req_i[i].data_op inside {riscv_instr::FDIV_H, riscv_instr::FSQRT_H}) || FDivSqrt)) begin
            use_fs1 = !(issue_req_i[i].data_op inside {riscv_instr::FCVT_H_W, riscv_instr::FCVT_H_WU});
            use_fs2 = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_H});
            use_fs3 = issue_req_i[i].data_op inside {riscv_instr::FMADD_H, riscv_instr::FMSUB_H, riscv_instr::FNMSUB_H, riscv_instr::FNMADD_H};
            use_fd  = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_H, riscv_instr::FLE_H, riscv_instr::FLT_H, riscv_instr::FEQ_H, riscv_instr::FCVT_W_H, riscv_instr::FCVT_WU_H});
          end else begin
            illegal_inst = 1'b1;
          end
        end
        riscv_instr::FMV_X_H: begin
          if (RVF) begin
            use_rd  = 1'b1;
            use_fs1 = 1'b1;
            is_move = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end
        riscv_instr::FMV_H_X: begin
          if (RVF) begin
            use_fd  = 1'b1;
            is_move = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end

        // Single Precision Floating-Point
        riscv_instr::FADD_S,
        riscv_instr::FSUB_S,
        riscv_instr::FMUL_S,
        riscv_instr::FDIV_S,
        riscv_instr::FSQRT_S,
        riscv_instr::FSGNJ_S,
        riscv_instr::FSGNJN_S,
        riscv_instr::FSGNJX_S,
        riscv_instr::FMIN_S,
        riscv_instr::FMAX_S,
        riscv_instr::FCLASS_S,
        riscv_instr::FLE_S,
        riscv_instr::FLT_S,
        riscv_instr::FEQ_S,
        riscv_instr::FCVT_S_W,
        riscv_instr::FCVT_S_WU,
        riscv_instr::FCVT_W_S,
        riscv_instr::FCVT_WU_S,
        riscv_instr::FMADD_S,
        riscv_instr::FMSUB_S,
        riscv_instr::FNMSUB_S,
        riscv_instr::FNMADD_S,
        riscv_instr::FCVT_S_D,
        riscv_instr::FCVT_D_S: begin
          if (RVF && (!(issue_req_i[i].data_op inside {riscv_instr::FDIV_S, riscv_instr::FSQRT_S}) || FDivSqrt)) begin
            use_fs1 = !(issue_req_i[i].data_op inside {riscv_instr::FCVT_S_W, riscv_instr::FCVT_S_WU});
            use_fs2 = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_S});
            use_fs3 = issue_req_i[i].data_op inside {riscv_instr::FMADD_S, riscv_instr::FMSUB_S, riscv_instr::FNMSUB_S, riscv_instr::FNMADD_S};
            use_fd  = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_S, riscv_instr::FLE_S, riscv_instr::FLT_S, riscv_instr::FEQ_S, riscv_instr::FCVT_W_S, riscv_instr::FCVT_WU_S});
          end else begin
            illegal_inst = 1'b1;
          end
        end
        riscv_instr::FMV_X_S: begin
          if (RVF) begin
            use_rd  = 1'b1;
            use_fs1 = 1'b1;
            is_move = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end
        riscv_instr::FMV_S_X: begin
          if (RVF) begin
            use_fd  = 1'b1;
            is_move = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end

        // Double Precision Floating-Point
        riscv_instr::FADD_D,
        riscv_instr::FSUB_D,
        riscv_instr::FMUL_D,
        riscv_instr::FDIV_D,
        riscv_instr::FSQRT_D,
        riscv_instr::FSGNJ_D,
        riscv_instr::FSGNJN_D,
        riscv_instr::FSGNJX_D,
        riscv_instr::FMIN_D,
        riscv_instr::FMAX_D,
        riscv_instr::FCLASS_D,
        riscv_instr::FLE_D,
        riscv_instr::FLT_D,
        riscv_instr::FEQ_D,
        riscv_instr::FCVT_D_W,
        riscv_instr::FCVT_D_WU,
        riscv_instr::FCVT_W_D,
        riscv_instr::FCVT_WU_D,
        riscv_instr::FMADD_D,
        riscv_instr::FMSUB_D,
        riscv_instr::FNMSUB_D,
        riscv_instr::FNMADD_D: begin
          if (RVD && (!(issue_req_i[i].data_op inside {riscv_instr::FDIV_D, riscv_instr::FSQRT_D}) || FDivSqrt)) begin
            use_fs1 = !(issue_req_i[i].data_op inside {riscv_instr::FCVT_D_W, riscv_instr::FCVT_D_WU});
            use_fs2 = 1'b1;
            use_fs3 = issue_req_i[i].data_op inside {riscv_instr::FMADD_D, riscv_instr::FMSUB_D, riscv_instr::FNMSUB_D, riscv_instr::FNMADD_D};
            use_fd  = !(issue_req_i[i].data_op inside {riscv_instr::FCLASS_D, riscv_instr::FLE_D, riscv_instr::FLT_D, riscv_instr::FEQ_D, riscv_instr::FCVT_W_D, riscv_instr::FCVT_WU_D});
          end else begin
            illegal_inst = 1'b1;
          end
        end

        // Floating-Point Load/Store
        riscv_instr::FLB,
        riscv_instr::FLH,
        riscv_instr::FLW,
        riscv_instr::FLD: begin
          use_fd = 1'b1;
          casez (issue_req_i[i].data_op)
            riscv_instr::FLB: ls_size          = Byte;
            riscv_instr::FLH: ls_size          = HalfWord;
            riscv_instr::FLW: ls_size          = Word;
            riscv_instr::FLD: if (RVD) ls_size = Double;
            default:;
          endcase
          is_load      = 1'b1;
          illegal_inst = !RVD && issue_req_i[i].data_op inside {riscv_instr::FLD};
        end
        riscv_instr::FSB,
        riscv_instr::FSH,
        riscv_instr::FSW,
        riscv_instr::FSD: begin
          use_fs2 = 1'b1;
          casez (issue_req_i[i].data_op)
            riscv_instr::FSB: ls_size          = Byte;
            riscv_instr::FSH: ls_size          = HalfWord;
            riscv_instr::FSW: ls_size          = Word;
            riscv_instr::FSD: if (RVD) ls_size = Double;
            default:;
          endcase
          is_store     = 1'b1;
          illegal_inst = !RVD && issue_req_i[i].data_op inside {riscv_instr::FSD};
        end

        // Vector instructions with FP scalar operand
        riscv_instr::VFADD_VF,
        riscv_instr::VFSUB_VF,
        riscv_instr::VFMIN_VF,
        riscv_instr::VFMAX_VF,
        riscv_instr::VMFEQ_VF,
        riscv_instr::VMFNE_VF,
        riscv_instr::VMFLT_VF,
        riscv_instr::VMFLE_VF,
        riscv_instr::VMFGT_VF,
        riscv_instr::VMFGE_VF,
        riscv_instr::VFSGNJ_VF,
        riscv_instr::VFSGNJN_VF,
        riscv_instr::VFSGNJX_VF,
        riscv_instr::VFSLIDE1UP_VF,
        riscv_instr::VFSLIDE1DOWN_VF,
        riscv_instr::VFMV_V_F,
        riscv_instr::VFMV_S_F,
        riscv_instr::VFMUL_VF,
        riscv_instr::VFXMUL_VF,
        riscv_instr::VFRSUB_VF,
        riscv_instr::VFMADD_VF,
        riscv_instr::VFNMADD_VF,
        riscv_instr::VFMSUB_VF,
        riscv_instr::VFNMSUB_VF,
        riscv_instr::VFMACC_VF,
        riscv_instr::VFXMACC_VF,
        riscv_instr::VFXMACC_VRF,
        riscv_instr::VFXMUL_VRF,
        riscv_instr::VFNMACC_VF,
        riscv_instr::VFMSAC_VF,
        riscv_instr::VFNMSAC_VF,
        riscv_instr::VFWADD_VF,
        riscv_instr::VFWADD_WF,
        riscv_instr::VFWSUB_VF,
        riscv_instr::VFWSUB_WF,
        riscv_instr::VFWMUL_VF,
        riscv_instr::VFWMACC_VF,
        riscv_instr::VFWNMACC_VF,
        riscv_instr::VFWMSAC_VF,
        riscv_instr::VFWNMSAC_VF,
        riscv_instr::VFWDOTP_VF: begin
          if (RVF) begin
            use_fs1 = 1'b1;
          end else begin
            illegal_inst = 1'b1;
          end
        end

        // Move to the FPR
        riscv_instr::VFMV_F_S: begin
          use_fd = 1'b1;
        end

        default:; // Do nothing
      endcase
  end

  //////////////////////////////
  //  Instruction dispatcher  //
  //////////////////////////////

  always_comb begin
    // By default, forward instructions to Spatz
    issue_req_o[i]   = issue_req_i[i];
    issue_valid_o[i] = issue_valid_i[i] && !stall && !is_local;
    issue_ready_o[i] = (is_local && !stall) || (!is_local && issue_ready_i[i] && !stall);

    // Replace integer operands with FP operands, if needed
    if (use_fs1)
      issue_req_o[i].data_arga = fpr_rdata[0];
    if (use_fs2)
      issue_req_o[i].data_argb = fpr_rdata[1];
    if (use_fs3)
      issue_req_o[i].data_argc = fpr_rdata[2];

    // Does this instruction write to the FPR?
    issue_req_o[i].id[5] = use_fd;

    // Forward the response back to Snitch
    if (!is_local)
      issue_rsp_o[i] = issue_rsp_i[i];
    else
      issue_rsp_o[i] = spatz_issue_rsp_t'{
        accept   : use_rd,
        writeback: use_rd,
        loadstore: is_load | is_store,
        exception: illegal_inst,
        default  : '0
      };
  end

  ///////////
  //  LSU  //
  ///////////

  logic [4:0]           fp_lsu_qtag;
  logic                 fp_lsu_qwrite;
  logic                 fp_lsu_qsigned;
  logic [AddrWidth-1:0] fp_lsu_qaddr;
  logic [DataWidth-1:0] fp_lsu_qdata;
  logic [1:0]           fp_lsu_qsize;
  reqrsp_pkg::amo_op_e  fp_lsu_qamo;
  logic fp_lsu_qvalid;
  logic fp_lsu_qready;

  logic [DataWidth-1:0] fp_lsu_pdata;
  logic [4:0]           fp_lsu_ptag;
  logic                 fp_lsu_pvalid;
  logic                 fp_lsu_pready;

  // TODO: remove hardcoding
  logic [AddrWidth-1:0] mem_qaddr;
  logic                 mem_qwrite;
  logic [DataWidth-1:0] mem_qdata;
  logic [StrbWidth-1:0] mem_qstrb;
  logic [IdWidth-1:0]   mem_qid;
  logic [DataWidth-1:0] mem_pdata;
  logic                 mem_perror;
  logic [IdWidth-1:0]   mem_pid;

  laq_t                           laq_in, laq_out;
  laq_t [NumOutstandingLoads-1:0] laq_mem_d;
  logic [LaqAddrWidth-1:0]        laq_rptr_d, laq_wptr_d, mem_rptr_d, mem_wptr_d;
  logic [LaqAddrWidth:0]          laq_cnt_d, mem_cnt_d;
  logic [NumOutstandingLoads-1:0] mem_mem_d;
  logic                           laq_full, laq_empty, laq_push, laq_pop;
  logic                           mem_full, mem_empty, mem_push, mem_pop, mem_out;
  logic [63:0]                    ld_result, lsu_qdata, data_qdata, shifted_data;

  assign laq_full  = (seq_v[i].laq_cnt == NumOutstandingLoads[LaqAddrWidth:0]);
  assign laq_empty = (seq_v[i].laq_cnt == '0);
  assign laq_out   = seq_v[i].laq_mem[seq_v[i].laq_rptr];
  assign laq_pop   = fp_lsu_mem_rsp_i[i].p_valid & fp_lsu_mem_req_o[i].p_ready & ~mem_out;
  assign mem_full  = (seq_v[i].mem_cnt == NumOutstandingLoads[LaqAddrWidth:0]);
  assign mem_empty = (seq_v[i].mem_cnt == '0);
  assign mem_out   = seq_v[i].mem_mem[seq_v[i].mem_rptr];
  assign mem_push  = fp_lsu_mem_req_o[i].q_valid & fp_lsu_mem_rsp_i[i].q_ready;
  assign mem_pop   = fp_lsu_mem_rsp_i[i].p_valid & fp_lsu_mem_req_o[i].p_ready;

  always_comb begin
    laq_mem_d  = seq_v[i].laq_mem;
    laq_rptr_d = seq_v[i].laq_rptr;
    laq_wptr_d = seq_v[i].laq_wptr;
    laq_cnt_d  = seq_v[i].laq_cnt;
    if (laq_push && !laq_full) begin
      laq_mem_d[seq_v[i].laq_wptr] = laq_in;
      laq_wptr_d = (seq_v[i].laq_wptr == LaqAddrWidth'(NumOutstandingLoads - 1)) ? '0 : seq_v[i].laq_wptr + 1'b1;
      laq_cnt_d  = seq_v[i].laq_cnt + 1'b1;
    end
    if (laq_pop && !laq_empty) begin
      laq_rptr_d = (seq_v[i].laq_rptr == LaqAddrWidth'(NumOutstandingLoads - 1)) ? '0 : seq_v[i].laq_rptr + 1'b1;
      laq_cnt_d  = seq_v[i].laq_cnt - 1'b1;
    end
    if (laq_push && laq_pop && !laq_full && !laq_empty)
      laq_cnt_d = seq_v[i].laq_cnt;
  end

  always_comb begin
    mem_mem_d  = seq_v[i].mem_mem;
    mem_rptr_d = seq_v[i].mem_rptr;
    mem_wptr_d = seq_v[i].mem_wptr;
    mem_cnt_d  = seq_v[i].mem_cnt;
    if (mem_push && !mem_full) begin
      mem_mem_d[seq_v[i].mem_wptr] = fp_lsu_qwrite;
      mem_wptr_d = (seq_v[i].mem_wptr == LaqAddrWidth'(NumOutstandingLoads - 1)) ? '0 : seq_v[i].mem_wptr + 1'b1;
      mem_cnt_d  = seq_v[i].mem_cnt + 1'b1;
    end
    if (mem_pop && !mem_empty) begin
      mem_rptr_d = (seq_v[i].mem_rptr == LaqAddrWidth'(NumOutstandingLoads - 1)) ? '0 : seq_v[i].mem_rptr + 1'b1;
      mem_cnt_d  = seq_v[i].mem_cnt - 1'b1;
    end
    if (mem_push && mem_pop && !mem_full && !mem_empty)
      mem_cnt_d = seq_v[i].mem_cnt;
  end

  assign seq_d[i].laq_mem  = laq_mem_d;
  assign seq_d[i].laq_rptr = laq_rptr_d;
  assign seq_d[i].laq_wptr = laq_wptr_d;
  assign seq_d[i].laq_cnt  = laq_cnt_d;
  assign seq_d[i].mem_mem  = mem_mem_d;
  assign seq_d[i].mem_rptr = mem_rptr_d;
  assign seq_d[i].mem_wptr = mem_wptr_d;
  assign seq_d[i].mem_cnt  = mem_cnt_d;

  assign laq_in = '{
    tag:      fp_lsu_qtag,
    sign_ext: fp_lsu_qsigned,
    offset:   fp_lsu_qaddr[DataAlign-1:0],
    size:     fp_lsu_qsize
  };

  assign fp_lsu_mem_req_o[i].q_valid = fp_lsu_qvalid & (fp_lsu_qwrite | ~laq_full) & ~mem_full;
  assign fp_lsu_mem_req_o[i].q.write = fp_lsu_qwrite;
  assign fp_lsu_mem_req_o[i].q.addr  = fp_lsu_qaddr;
  assign fp_lsu_mem_req_o[i].q.amo   = fp_lsu_qamo;
  assign fp_lsu_mem_req_o[i].q.size  = fp_lsu_qsize;

  always_comb begin
    unique case (fp_lsu_qsize)
      2'b00: fp_lsu_mem_req_o[i].q.strb = ('b1 << fp_lsu_qaddr[DataAlign-1:0]);
      2'b01: fp_lsu_mem_req_o[i].q.strb = ('b11 << fp_lsu_qaddr[DataAlign-1:0]);
      2'b10: fp_lsu_mem_req_o[i].q.strb = ('b1111 << fp_lsu_qaddr[DataAlign-1:0]);
      2'b11: fp_lsu_mem_req_o[i].q.strb = '1;
      default: fp_lsu_mem_req_o[i].q.strb = '0;
    endcase
  end

  /* verilator lint_off WIDTH */
  assign lsu_qdata = $unsigned(fp_lsu_qdata);
  always_comb begin
    unique case (3'(fp_lsu_qaddr[DataAlign-1:0]))
      3'b000: data_qdata = lsu_qdata;
      3'b001: data_qdata = {lsu_qdata[55:0], lsu_qdata[63:56]};
      3'b010: data_qdata = {lsu_qdata[47:0], lsu_qdata[63:48]};
      3'b011: data_qdata = {lsu_qdata[39:0], lsu_qdata[63:40]};
      3'b100: data_qdata = {lsu_qdata[31:0], lsu_qdata[63:32]};
      3'b101: data_qdata = {lsu_qdata[23:0], lsu_qdata[63:24]};
      3'b110: data_qdata = {lsu_qdata[15:0], lsu_qdata[63:16]};
      3'b111: data_qdata = {lsu_qdata[7:0],  lsu_qdata[63:8]};
      default: data_qdata = lsu_qdata;
    endcase
  end
  assign fp_lsu_mem_req_o[i].q.data = data_qdata[FLEN-1:0];
  /* verilator lint_on WIDTH */

  assign fp_lsu_qready = ~(fp_lsu_mem_req_o[i].q_valid & ~fp_lsu_mem_rsp_i[i].q_ready)
                       & (fp_lsu_qwrite | ~laq_full) & ~mem_full;
  assign laq_push = ~fp_lsu_qwrite & fp_lsu_mem_rsp_i[i].q_ready & fp_lsu_mem_req_o[i].q_valid & ~laq_full;

  assign shifted_data = fp_lsu_mem_rsp_i[i].p.data >> {laq_out.offset, 3'b000};
  always_comb begin
    unique case (laq_out.size)
      2'b00: ld_result = {{56{(shifted_data[7] | NaNBox) & laq_out.sign_ext}}, shifted_data[7:0]};
      2'b01: ld_result = {{48{(shifted_data[15] | NaNBox) & laq_out.sign_ext}}, shifted_data[15:0]};
      2'b10: ld_result = {{32{(shifted_data[31] | NaNBox) & laq_out.sign_ext}}, shifted_data[31:0]};
      2'b11: ld_result = shifted_data;
      default: ld_result = shifted_data;
    endcase
  end

  assign fp_lsu_pdata  = ld_result[FLEN-1:0];
  assign fp_lsu_ptag   = laq_out.tag;
  assign fp_lsu_pvalid = fp_lsu_mem_rsp_i[i].p_valid & ~mem_out;
  assign fp_lsu_mem_req_o[i].p_ready = fp_lsu_pready | mem_out;

  // Number of memory operations in the accelerator
  logic [2:0] acc_mem_cnt_q, acc_mem_cnt_d;
  assign acc_mem_cnt_q        = seq_v[i].acc_mem_cnt;
  assign seq_d[i].acc_mem_cnt = acc_mem_cnt_d;

  // Number of store operations in the accelerator
  logic [2:0] acc_mem_str_cnt_q, acc_mem_str_cnt_d;
  assign acc_mem_str_cnt_q        = seq_v[i].acc_mem_str_cnt;
  assign seq_d[i].acc_mem_str_cnt = acc_mem_str_cnt_d;

  // Is the current instruction a vector load?
  logic is_vector_load;
  assign is_vector_load = issue_req_i[i].data_op inside
    {riscv_instr::VLE8_V, riscv_instr::VLE16_V, riscv_instr::VLE32_V, riscv_instr::VLE64_V,
    riscv_instr::VLX8_V, riscv_instr::VLX16_V, riscv_instr::VLX32_V, riscv_instr::VLX64_V,
    riscv_instr::VLSE8_V, riscv_instr::VLSE16_V, riscv_instr::VLSE32_V, riscv_instr::VLSE64_V,
    riscv_instr::VLOXEI8_V, riscv_instr::VLOXEI16_V, riscv_instr::VLOXEI32_V, riscv_instr::VLOXEI64_V,
    riscv_instr::VLUXEI8_V, riscv_instr::VLUXEI16_V, riscv_instr::VLUXEI32_V, riscv_instr::VLUXEI64_V};

  // Is the current instruction a vector store?
  logic is_vector_store;
  assign is_vector_store = issue_req_i[i].data_op inside
    {riscv_instr::VSE8_V, riscv_instr::VSE16_V, riscv_instr::VSE32_V, riscv_instr::VSE64_V,
    riscv_instr::VSSE8_V, riscv_instr::VSSE16_V, riscv_instr::VSSE32_V, riscv_instr::VSSE64_V,
    riscv_instr::VSOXEI8_V, riscv_instr::VSOXEI16_V, riscv_instr::VSOXEI32_V, riscv_instr::VSOXEI64_V,
    riscv_instr::VSUXEI8_V, riscv_instr::VSUXEI16_V, riscv_instr::VSUXEI32_V, riscv_instr::VSUXEI64_V};

  // Do we need to delay is load/store because of the VLSU?
  assign vlsu_stall = (is_store && acc_mem_cnt_q != '0) || (is_load && acc_mem_str_cnt_q != '0) || acc_mem_cnt_q == '1;

  always_comb begin
    // Default values
    fp_lsu_qtag    = fd;
    fp_lsu_qwrite  = is_store;
    fp_lsu_qsigned = 1'b0;
    // lsu in mempool-snitch will write to argb
`ifdef MEMPOOL_SPATZ
    fp_lsu_qaddr   = issue_req_i[i].data_argb;
`else
    fp_lsu_qaddr   = issue_req_i[i].data_argc;
`endif
    fp_lsu_qdata   = fpr_rdata[1];
    fp_lsu_qsize   = ls_size;
    fp_lsu_qamo    = AMONone;
    fp_lsu_qvalid  = (is_load || is_store) && operands_available && !vlsu_stall;

    acc_mem_cnt_d     = acc_mem_cnt_q;
    acc_mem_str_cnt_d = acc_mem_str_cnt_q;

    // Is the LSU stalling?
    lsu_stall = fp_lsu_qvalid && !fp_lsu_qready;

`ifdef MEMPOOL_SPATZ
    // Assign TCDM data interface
    fp_lsu_mem_req_o = '{
      id     : mem_qid,
      addr   : mem_qaddr,
      size   : '1,
      write  : mem_qwrite,
      strb   : mem_qstrb,
      data   : mem_qdata,
      last   : 1'b1,
      default: '0
    };

    mem_pdata  = fp_lsu_mem_rsp_i.data;
    mem_perror = '0;
    mem_pid    = fp_lsu_mem_rsp_i.id;
`endif

    if ((is_vector_load || is_vector_store) && issue_ready_i[i] && issue_valid_o[i])
      acc_mem_cnt_d += 1;
    if (spatz_mem_finished_i[i])
      acc_mem_cnt_d -= 1;

    if (is_vector_store && issue_ready_i[i] && issue_valid_o[i])
      acc_mem_str_cnt_d += 1;
    if (spatz_mem_finished_i[i] && spatz_mem_str_finished_i[i])
      acc_mem_str_cnt_d -= 1;
  end

  ////////////
  //  Move  //
  ////////////

  spatz_rsp_t fp_move_result_i;
  logic       fp_move_result_valid_i;
  logic       fp_move_result_ready_o;

  spatz_rsp_t fp_move_result_o;
  logic       fp_move_result_valid_o;
  logic       fp_move_result_ready_i;

  logic fp_move_a_fill, fp_move_a_drain, fp_move_b_fill, fp_move_b_drain;

  assign fp_move_result_ready_o  = !seq_v[i].fp_move_a_full || !seq_v[i].fp_move_b_full;
  assign fp_move_result_valid_o  = seq_v[i].fp_move_a_full | seq_v[i].fp_move_b_full;
  assign fp_move_result_o        = seq_v[i].fp_move_b_full ? seq_v[i].fp_move_b_data : seq_v[i].fp_move_a_data;
  assign fp_move_a_fill          = fp_move_result_valid_i && fp_move_result_ready_o;
  assign fp_move_a_drain         = seq_v[i].fp_move_a_full && !seq_v[i].fp_move_b_full;
  assign fp_move_b_fill          = fp_move_a_drain && !fp_move_result_ready_i;
  assign fp_move_b_drain         = seq_v[i].fp_move_b_full && fp_move_result_ready_i;
  assign seq_d[i].fp_move_a_full = (fp_move_a_fill || fp_move_a_drain) ? fp_move_a_fill : seq_v[i].fp_move_a_full;
  assign seq_d[i].fp_move_b_full = (fp_move_b_fill || fp_move_b_drain) ? fp_move_b_fill : seq_v[i].fp_move_b_full;
  assign seq_d[i].fp_move_a_data = fp_move_a_fill ? fp_move_result_i : seq_v[i].fp_move_a_data;
  assign seq_d[i].fp_move_b_data = fp_move_b_fill ? seq_v[i].fp_move_a_data : seq_v[i].fp_move_b_data;

  //////////////
  //  Retire  //
  //////////////

  logic outstanding_store_q, outstanding_store_d;
  assign outstanding_store_q        = seq_v[i].outstanding_store;
  assign seq_d[i].outstanding_store = outstanding_store_d;

  always_comb begin
    // We are not retiring anything, by default
    retire        = '0;
    fp_lsu_pready = 1'b0;

    fpr_wdata = '0;
    fpr_we    = '0;
    fpr_waddr = '0;

    move_stall             = 1'b0;
    fp_move_result_i       = '0;
    fp_move_result_valid_i = 1'b0;
    fp_move_result_ready_i = 1'b0;

    outstanding_store_d = 1'b0;

    // Do not forward results to Snitch
    resp_o[i]       = '0;
    resp_valid_o[i] = 1'b0;
    resp_ready_o[i] = 1'b0;

    // Did we just finished writing something?
    fp_lsu_mem_finished_o[i]     = outstanding_store_q || (fp_lsu_qwrite && fp_lsu_qvalid && fp_lsu_qready);
    fp_lsu_mem_str_finished_o[i] = outstanding_store_q || (fp_lsu_qwrite && fp_lsu_qvalid && fp_lsu_qready);

    // Was there already a store committing in this cycle?
    outstanding_store_d = outstanding_store_q && (fp_lsu_qwrite && fp_lsu_qvalid && fp_lsu_qready);

    // Is there a move trying to commit during this cycle?
    move_stall = is_move && use_rd && !fp_move_result_ready_o;
    if (is_move && use_rd && operands_available) begin
      fp_move_result_i = spatz_rsp_t'{
        id     : issue_req_i[i].id,
        data   : fpr_rdata[0],
        default: '0
      };
      fp_move_result_valid_i = 1'b1;
    end

    // Commit a Spatz result to Snitch
    if (resp_valid_i[i] && !resp_i[i].id[5]) begin
      resp_o[i]       = resp_i[i];
      resp_valid_o[i] = resp_valid_i[i];
      resp_ready_o[i] = resp_ready_i[i];
    end
    // Commit a Spatz result to the FPR
    else if (resp_valid_i[i] && resp_i[i].id[5]) begin
      resp_ready_o[i] = 1'b1;
      retire[0]    = 1'b1;

      fpr_wdata[0] = resp_i[i].data;
      fpr_waddr[0] = resp_i[i].id[4:0];
      fpr_we[0]    = 1'b1;
    end
    // Commit a move result
    else if (fp_move_result_valid_o) begin
      resp_o[i]                 = fp_move_result_o;
      resp_valid_o[i]           = fp_move_result_valid_o;
      fp_move_result_ready_i = resp_ready_i[i];
    end

    // Commit a FP LSU response
    if (fp_lsu_pvalid && !outstanding_store_q) begin
      fp_lsu_pready = 1'b1;
      retire[1]     = 1'b1;

      fpr_wdata[1] = fp_lsu_pdata;
      fpr_waddr[1] = fp_lsu_ptag;
      fpr_we[1]    = 1'b1;

      // Was there a store being acknowledged in this cycle?
      outstanding_store_d = fp_lsu_mem_str_finished_o[i];

      // Finished a load
      fp_lsu_mem_finished_o[i]     = 1'b1;
      fp_lsu_mem_str_finished_o[i] = 1'b0;

      move_stall = is_move && use_fd;
    end
    // Commit moves to the RF
    else if (is_move && use_fd && !stall) begin
      fpr_wdata[1] = issue_req_i[i].data_arga;
      fpr_waddr[1] = fd;
      fpr_we[1]    = 1'b1;
    end
  end

  //////////////////
  //  Assertions  //
  //////////////////

  `ASSERT(MemoryOperationCounterRollover,
    acc_mem_cnt_q == '0 |=> acc_mem_cnt_q != '1, clk_i, !rst_ni)

  `ASSERT(MemoryStoreOperationCounterRollover,
    acc_mem_str_cnt_q == '0 |=> acc_mem_str_cnt_q != '1, clk_i, !rst_ni)

  `FF(seq_q[i], seq_d[i], '0)

  bitwise_TMR_voter_fail #(
    .DataWidth($bits(seq_t)),
    .VoterType(1           )
  ) i_seq_voter (
    .a_i             (seq_q[0]  ),
    .b_i             (seq_q[1]  ),
    .c_i             (seq_q[2]  ),
    .majority_o      (seq_v[i]  ),
    .fault_detected_o(seq_err[i])
  );

  end : gen_tmr

  snitch_regfileTMR #(
    .DATA_WIDTH    (FLEN        ),
    .ADDR_WIDTH    (FPRRegWidth ),
    .NR_READ_PORTS (NrReadPorts ),
    .NR_WRITE_PORTS(NrWritePorts),
    .ZERO_REG_ZERO (0           )
  ) i_fpr (
    .clk_i                     (clk_i           ),
    .rst_ni                    (rst_ni          ),
    .raddr_iA                  (fpr_raddr_tmr[0]),
    .raddr_iB                  (fpr_raddr_tmr[1]),
    .raddr_iC                  (fpr_raddr_tmr[2]),
    .rdata_oA                  (fpr_rdata_tmr[0]),
    .rdata_oB                  (fpr_rdata_tmr[1]),
    .rdata_oC                  (fpr_rdata_tmr[2]),
    .waddr_iA                  (fpr_waddr_tmr[0]),
    .waddr_iB                  (fpr_waddr_tmr[1]),
    .waddr_iC                  (fpr_waddr_tmr[2]),
    .wdata_iA                  (fpr_wdata_tmr[0]),
    .wdata_iB                  (fpr_wdata_tmr[1]),
    .wdata_iC                  (fpr_wdata_tmr[2]),
    .we_iA                     (fpr_we_tmr[0]   ),
    .we_iB                     (fpr_we_tmr[1]   ),
    .we_iC                     (fpr_we_tmr[2]   ),
    .snitch_regfile_tmr_fault_o(fpr_fault       )
  );

  assign sequencer_correctable_fault_o = (|seq_err) | fpr_fault;

endmodule: spatz_scalar_sequencer
