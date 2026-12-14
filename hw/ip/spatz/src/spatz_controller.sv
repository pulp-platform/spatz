// Copyright 2023 ETH Zurich and University of Bologna.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Author: Matheus Cavalcante, ETH Zurich
//
// The controller contains all of the CSR registers, the instruction decoder,
// the operation issuer, the register scoreboard, and the result write back to
// the main core.

module spatz_controller
  import spatz_pkg::*;
  import rvv_pkg::*;
`ifdef VENTAGLIO
  import vtl_pkg::*;
`endif
  import fpnew_pkg::roundmode_e;
  import fpnew_pkg::fmt_mode_t;
  #(
    parameter int  unsigned NrVregfilePorts   = 1,
    parameter int  unsigned NrWritePorts      = 1,
    parameter bit           RegisterRsp       = 0,
    parameter type          spatz_issue_req_t = logic,
    parameter type          spatz_issue_rsp_t = logic,
    parameter type          spatz_rsp_t       = logic,
    // implicit setting
    parameter int  unsigned NrReadPorts      = NrVregfilePorts - NrWritePorts
  ) (
    input  logic                                   clk_i,
    input  logic                                   rst_ni,
    // Snitch Issue
    input  logic                                   issue_valid_i,
    output logic                                   controller_correctable_fault_o,
    output logic                                   controller_uncorrectable_fault_o,
    output logic                                   issue_ready_o,
    input  spatz_issue_req_t                       issue_req_i,
    output spatz_issue_rsp_t                       issue_rsp_o,
    output logic                                   rsp_valid_o,
    input  logic                                   rsp_ready_i,
    output spatz_rsp_t                             rsp_o,
    // FPU untimed sidechannel
    input  roundmode_e                             fpu_rnd_mode_i,
    input  fmt_mode_t                              fpu_fmt_mode_i,
    // Spatz request
    output logic                                   spatz_req_valid_o,
    output spatz_req_t                             spatz_req_o,
    // VFU
    input  logic                                   vfu_req_ready_i,
    input  logic                                   vfu_rsp_valid_i,
    output logic                                   vfu_rsp_ready_o,
    input  vfu_rsp_t                               vfu_rsp_i,
    // VLSU
    input  logic                                   vlsu_req_ready_i,
    input  logic                                   vlsu_rsp_valid_i,
    input  vlsu_rsp_t                              vlsu_rsp_i,
    // VSLDU
    input  logic                                   vsldu_req_ready_i,
    input  logic                                   vsldu_rsp_valid_i,
    input  vsldu_rsp_t                             vsldu_rsp_i,
`ifdef VENTAGLIO
    // VTL (Ventaglio) — separate control path so VTL and VSLDU can share
    // the same physical VRF master port while keeping admit/retire
    // handshakes distinct. `vtl_rsp_*` only fires for vventclr; vfx ops
    // (ex_unit=VFU, op_vtl.use_vtl=1) retire via vfu_rsp.
    input  logic                                   vtl_req_ready_i,
    input  logic                                   vtl_rsp_valid_i,
    input  vsldu_rsp_t                             vtl_rsp_i,
`endif
    // VRF Scoreboard
    input  logic             [NrVregfilePorts-1:0]              sb_enable_i,
    input  logic             [NrWritePorts-1:0]                 sb_wrote_result_i,
    output logic             [NrVregfilePorts-1:0]              sb_enable_o,
    input  spatz_id_t        [NrVregfilePorts-1:0]              sb_id_i
`ifdef VENTAGLIO
    ,
    output logic             [NrVregfilePorts-NrWritePorts-1:0] sb_vtl_redirect_read_o,
    output logic             [NrWritePorts-1:0]                 sb_vtl_redirect_write_o,
    // Per-vreg "writer in flight" — combinational from write_table_q.valid
    // (which is cleared on retire). Exposed so the Ventaglio prefetch can
    // safely fire as soon as the next op's index vreg has no pending write.
    output logic             [NRVREG-1:0]                       vreg_write_pending_o
`endif
  );

  // TMR fault flags of the triplicated FFs
  logic [18-1:0] ff_tmr_err_0;
  logic ff_tmr_fault_any;
  assign ff_tmr_fault_any = (|ff_tmr_err_0);

// Include FF
`include "common_cells/registers.svh"

  /////////////
  // Signals //
  /////////////

  // Spatz request
  spatz_req_t spatz_req;
  logic       spatz_req_valid;
  logic       spatz_req_illegal;
`ifdef VENTAGLIO
  logic       spatz_req_vtl_illegal;
`endif

  //////////
  // CSRs //
  //////////
  typedef logic [NRVREG-1:0] vid_t;

  // CSR registers
  vlen_t   vstart_d,  vstart_q;
  vlen_t   vl_d,      vl_q;
  vtype_t  vtype_d,   vtype_q;
`ifdef VENTAGLIO
  logic    vtl_en_d,  vtl_en_q;     // VTL extension enable (1: VTL enabled; 0: VTL disabled)
  vid_t    VTLVreg_d, VTLVreg_q;    // Bit mask for register mapping in VTL (1: Vreg mapped to VTL)
  sp_cfg_t VTL_cfg_d, VTL_cfg_q;    // Formats
`endif

  // TMR: vstart_q (voted value in vstart_q, copies vstart_q0..2)
  vlen_t vstart_q0, vstart_q1, vstart_q2;
  `FF(vstart_q0, vstart_d, '0)
  `FF(vstart_q1, vstart_d, '0)
  `FF(vstart_q2, vstart_d, '0)
  logic [$bits(vstart_q)-1:0] vstart_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(vstart_q)), .VoterType(1)) i_vstart_q_voter (
    .a_i(vstart_q0), .b_i(vstart_q1), .c_i(vstart_q2), .majority_o(vstart_q_vote), .fault_detected_o(ff_tmr_err_0[0]));
  assign vstart_q = vlen_t'(vstart_q_vote);
  // TMR: vl_q (voted value in vl_q, copies vl_q0..2)
  vlen_t vl_q0, vl_q1, vl_q2;
  `FF(vl_q0, vl_d, '0)
  `FF(vl_q1, vl_d, '0)
  `FF(vl_q2, vl_d, '0)
  logic [$bits(vl_q)-1:0] vl_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(vl_q)), .VoterType(1)) i_vl_q_voter (
    .a_i(vl_q0), .b_i(vl_q1), .c_i(vl_q2), .majority_o(vl_q_vote), .fault_detected_o(ff_tmr_err_0[1]));
  assign vl_q = vlen_t'(vl_q_vote);
  // TMR: vtype_q (voted value in vtype_q, copies vtype_q0..2)
  vtype_t vtype_q0, vtype_q1, vtype_q2;
  `FF(vtype_q0, vtype_d, '{vill: 1'b1, vsew: EW_8, vlmul: LMUL_1, default: '0})
  `FF(vtype_q1, vtype_d, '{vill: 1'b1, vsew: EW_8, vlmul: LMUL_1, default: '0})
  `FF(vtype_q2, vtype_d, '{vill: 1'b1, vsew: EW_8, vlmul: LMUL_1, default: '0})
  logic [$bits(vtype_q)-1:0] vtype_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(vtype_q)), .VoterType(1)) i_vtype_q_voter (
    .a_i(vtype_q0), .b_i(vtype_q1), .c_i(vtype_q2), .majority_o(vtype_q_vote), .fault_detected_o(ff_tmr_err_0[2]));
  assign vtype_q = vtype_t'(vtype_q_vote);
`ifdef VENTAGLIO
  // TMR: vtl_en_q (voted value in vtl_en_q, copies vtl_en_q0..2)
  logic vtl_en_q0, vtl_en_q1, vtl_en_q2;
  `FF(vtl_en_q0, vtl_en_d, 1'b0)
  `FF(vtl_en_q1, vtl_en_d, 1'b0)
  `FF(vtl_en_q2, vtl_en_d, 1'b0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(vtl_en_q)), .VoterType(1)) i_vtl_en_q_voter (
    .a_i(vtl_en_q0), .b_i(vtl_en_q1), .c_i(vtl_en_q2), .majority_o(vtl_en_q), .fault_detected_o(ff_tmr_err_0[3]));
  // TMR: VTLVreg_q (voted value in VTLVreg_q, copies VTLVreg_q0..2)
  vid_t VTLVreg_q0, VTLVreg_q1, VTLVreg_q2;
  `FF(VTLVreg_q0, VTLVreg_d, '0)
  `FF(VTLVreg_q1, VTLVreg_d, '0)
  `FF(VTLVreg_q2, VTLVreg_d, '0)
  logic [$bits(VTLVreg_q)-1:0] VTLVreg_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(VTLVreg_q)), .VoterType(1)) i_VTLVreg_q_voter (
    .a_i(VTLVreg_q0), .b_i(VTLVreg_q1), .c_i(VTLVreg_q2), .majority_o(VTLVreg_q_vote), .fault_detected_o(ff_tmr_err_0[4]));
  assign VTLVreg_q = vid_t'(VTLVreg_q_vote);
  // TMR: VTL_cfg_q (voted value in VTL_cfg_q, copies VTL_cfg_q0..2)
  sp_cfg_t VTL_cfg_q0, VTL_cfg_q1, VTL_cfg_q2;
  `FF(VTL_cfg_q0, VTL_cfg_d, '0)
  `FF(VTL_cfg_q1, VTL_cfg_d, '0)
  `FF(VTL_cfg_q2, VTL_cfg_d, '0)
  logic [$bits(VTL_cfg_q)-1:0] VTL_cfg_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(VTL_cfg_q)), .VoterType(1)) i_VTL_cfg_q_voter (
    .a_i(VTL_cfg_q0), .b_i(VTL_cfg_q1), .c_i(VTL_cfg_q2), .majority_o(VTL_cfg_q_vote), .fault_detected_o(ff_tmr_err_0[5]));
  assign VTL_cfg_q = sp_cfg_t'(VTL_cfg_q_vote);
`else
  assign ff_tmr_err_0[5:3] = '0;
`endif


  always_comb begin : proc_vcsr
    automatic logic [$clog2(MAXVL):0] vlmax = 0;

    vstart_d   = vstart_q;
    vl_d       = vl_q;
    vtype_d    = vtype_q;
`ifdef VENTAGLIO
    vtl_en_d   = vtl_en_q;   // VTL extension enable
    VTLVreg_d  = VTLVreg_q;
    VTL_cfg_d  = VTL_cfg_q;
`endif

    if (spatz_req_valid) begin
      // Reset vstart to zero if we have a new non CSR operation
      if (spatz_req.op_cfg.reset_vstart)
        vstart_d = '0;

      // Set new vstart if we have a VCSR instruction
      // that accesses the vstart register.
      if (spatz_req.op == VCSR) begin
        if (spatz_req.op_cfg.write_vstart) begin
          vstart_d = vlen_t'(spatz_req.rs1);
        end else if (spatz_req.op_cfg.set_vstart) begin
          vstart_d = vstart_q | vlen_t'(spatz_req.rs1);
        end else if (spatz_req.op_cfg.clear_vstart) begin
          vstart_d = vstart_q & ~vlen_t'(spatz_req.rs1);
`ifdef VENTAGLIO
        end else if (spatz_req.op_cfg.vtl_redirect) begin // For the VTL extensions
          if (vtl_en_q && (VTLVreg_q == vid_t'(spatz_req.rs1))) begin
            vtl_en_d            = 1'b0;                   // Disable if the same register is written again
            VTLVreg_d           =   '0;
          end else begin
            vtl_en_d  = 1'b1;
            VTLVreg_d = vid_t'(spatz_req.rs1);            // Set which registers are mapped to VTL
          end
        end else if (spatz_req.op_cfg.set_vtl_index_width) begin
          VTL_cfg_d.sp_cfg_index_width = sp_idxw_e'(spatz_req.rs1);
        end else if (spatz_req.op_cfg.set_vtl_blk_size) begin
          VTL_cfg_d.sp_cfg_blk_size    = sp_blk_e'(spatz_req.rs1);
        end else if (spatz_req.op_cfg.set_vtl_ratio) begin
          VTL_cfg_d.sp_cfg_ratio       = sp_ratio_e'(spatz_req.rs1);
`endif
        end
      end // spatz_req.op == VCSR

      // Change vtype and vl if we have a config instruction
      if (spatz_req.op == VCFG) begin
        // Check if vtype is valid
        if ((spatz_req.vtype.vsew > MAXEW) || (spatz_req.vtype.vlmul inside {LMUL_RES, LMUL_F8}) || (signed'(spatz_req.vtype.vlmul) + signed'($clog2(ELEN)) < signed'(spatz_req.vtype.vsew))) begin
          // Invalid
          vtype_d = '{vill: 1'b1, vsew: EW_8, vlmul: LMUL_1, default: '0};
          vl_d    = '0;
        end else begin
          // Valid

          // Set new vtype
          vtype_d = spatz_req.vtype;
          if (!spatz_req.op_cfg.keep_vl) begin
            // Normal stripmining mode or set to MAXVL
            vlmax = VLENB >> spatz_req.vtype.vsew;

            unique case (spatz_req.vtype.vlmul)
              LMUL_F2: vlmax >>= 1;
              LMUL_F4: vlmax >>= 2;
              LMUL_1 : vlmax <<= 0;
              LMUL_2 : vlmax <<= 1;
              LMUL_4 : vlmax <<= 2;
              LMUL_8 : vlmax <<= 3;
              default: vlmax = vlmax;
            endcase

            vl_d = (int'(vlmax) < spatz_req.rs1) ? vlmax : spatz_req.rs1;
          end else begin
            // Keep vl mode

            // If new vtype changes ration, mark as illegal
            if (($signed(spatz_req.vtype.vsew) - $signed(vtype_q.vsew)) != ($signed(spatz_req.vtype.vlmul) - $signed(vtype_q.vlmul))) begin
              vtype_d = '{vill: 1'b1, vsew: EW_8, vlmul: LMUL_1, default: '0};
              vl_d    = '0;
            end
          end
        end
      end // spatz_req.op == VCFG
    end // spatz_req_valid
  end

  //////////////
  // Decoding //
  //////////////

  // Decoder req
  decoder_req_t decoder_req;
  logic         decoder_req_valid;
  // Decoder rsp
  decoder_rsp_t decoder_rsp;
  logic         decoder_rsp_valid;

  spatz_decoder i_decoder (
    .clk_i              (clk_i            ),
    .rst_ni             (rst_ni           ),
    // Request
    .decoder_req_i      (decoder_req      ),
    .decoder_req_valid_i(decoder_req_valid),
    // Response
    .decoder_rsp_o      (decoder_rsp      ),
    .decoder_rsp_valid_o(decoder_rsp_valid),
    // FPU untimed sidechannel
    .fpu_rnd_mode_i     (fpu_rnd_mode_i   ),
    .fpu_fmt_mode_i     (fpu_fmt_mode_i   )
  );

  // Decode new instruction if new request arrives
  always_comb begin : proc_decode
    decoder_req       = '0;
    decoder_req_valid = 1'b0;

    // Decode new instruction if one is received and spatz is ready
    if (issue_valid_i && issue_ready_o) begin
      decoder_req.instr = issue_req_i.data_op;
      decoder_req.rs1   = issue_req_i.data_arga;
      decoder_req.rs2   = issue_req_i.data_argb;
      decoder_req.rsd   = issue_req_i.data_argc;
      decoder_req.rd    = issue_req_i.id;
      decoder_req.vtype = vtype_q;
      decoder_req_valid = 1'b1;
    end
  end // proc_decode

  ////////////////////
  // Request Buffer //
  ////////////////////

  // Spatz request
  spatz_req_t buffer_spatz_req;
  // Buffer state signals
  logic       req_buffer_ready, req_buffer_valid, req_buffer_pop;

  logic req_buffer_ecc_correctable, req_buffer_ecc_uncorrectable, req_buffer_fifo_correctable;

  // One element wide instruction buffer
  rel_fall_through_register #(
    .T(spatz_req_t)
  ) i_req_buffer (
    .clk_i     (clk_i                ),
    .rst_ni    (rst_ni               ),
    .clr_i     (1'b0                 ),
    .testmode_i(1'b0                 ),
    .ready_o   (req_buffer_ready     ),
    .valid_o   (req_buffer_valid     ),
    .data_i    (decoder_rsp.spatz_req),
    .valid_i   (decoder_rsp_valid    ),
    .data_o    (buffer_spatz_req     ),
    .ready_i   (req_buffer_pop       ),
    .ecc_correctable_o   (req_buffer_ecc_correctable  ),
    .ecc_uncorrectable_o (req_buffer_ecc_uncorrectable),
    .fifo_correctable_o  (req_buffer_fifo_correctable )
  );

  ////////////////
  // Scoreboard //
  ////////////////

  // Which instruction is reading and writing to each vector register?
  typedef struct packed {
    spatz_id_t id;
    logic valid;
  } [NRVREG-1:0] table_t;
  table_t read_table_d, read_table_q, write_table_d, write_table_q;

  // TMR: read_table_q (voted value in read_table_q, copies read_table_q0..2)
  table_t read_table_q0, read_table_q1, read_table_q2;
  `FF(read_table_q0, read_table_d, '{default: '0})
  `FF(read_table_q1, read_table_d, '{default: '0})
  `FF(read_table_q2, read_table_d, '{default: '0})
  logic [$bits(read_table_q)-1:0] read_table_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(read_table_q)), .VoterType(1)) i_read_table_q_voter (
    .a_i(read_table_q0), .b_i(read_table_q1), .c_i(read_table_q2), .majority_o(read_table_q_vote), .fault_detected_o(ff_tmr_err_0[6]));
  assign read_table_q = table_t'(read_table_q_vote);
  // TMR: write_table_q (voted value in write_table_q, copies write_table_q0..2)
  table_t write_table_q0, write_table_q1, write_table_q2;
  `FF(write_table_q0, write_table_d, '{default: '0})
  `FF(write_table_q1, write_table_d, '{default: '0})
  `FF(write_table_q2, write_table_d, '{default: '0})
  logic [$bits(write_table_q)-1:0] write_table_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(write_table_q)), .VoterType(1)) i_write_table_q_voter (
    .a_i(write_table_q0), .b_i(write_table_q1), .c_i(write_table_q2), .majority_o(write_table_q_vote), .fault_detected_o(ff_tmr_err_0[7]));
  assign write_table_q = table_t'(write_table_q_vote);

  // Port scoreboard. Keeps track of the dependencies of this instruction with other instructions
  typedef struct packed {
    logic [NrParallelInstructions-1:0] deps;
    logic prevent_chaining; // Prevent chaining with some "risky" instructions
  } scoreboard_metadata_t;

  scoreboard_metadata_t [NrParallelInstructions-1:0] scoreboard_q, scoreboard_d;
  // TMR: scoreboard_q (voted value in scoreboard_q, copies scoreboard_q0..2)
  scoreboard_metadata_t [NrParallelInstructions-1:0] scoreboard_q0, scoreboard_q1, scoreboard_q2;
  `FF(scoreboard_q0, scoreboard_d, '0)
  `FF(scoreboard_q1, scoreboard_d, '0)
  `FF(scoreboard_q2, scoreboard_d, '0)
  logic [$bits(scoreboard_q)-1:0] scoreboard_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(scoreboard_q)), .VoterType(1)) i_scoreboard_q_voter (
    .a_i(scoreboard_q0), .b_i(scoreboard_q1), .c_i(scoreboard_q2), .majority_o(scoreboard_q_vote), .fault_detected_o(ff_tmr_err_0[8]));
  assign scoreboard_q = (scoreboard_q_vote);

`ifdef VENTAGLIO
  ///////////////
  // VTL Table //
  ///////////////

  // To track if the indices used for scatter/gather is already in the VTL buffer
  typedef struct packed {
    logic                          use_vtl;
    logic   [NrWritePorts-1:0]       write;
    logic   [NrReadPorts-1:0]         read;
  } vtl_table_t;
  vtl_table_t [NrParallelInstructions-1:0] vtl_table_d, vtl_table_q;
  // TMR: vtl_table_q (voted value in vtl_table_q, copies vtl_table_q0..2)
  vtl_table_t [NrParallelInstructions-1:0] vtl_table_q0, vtl_table_q1, vtl_table_q2;
  `FF(vtl_table_q0, vtl_table_d, '{default: '0})
  `FF(vtl_table_q1, vtl_table_d, '{default: '0})
  `FF(vtl_table_q2, vtl_table_d, '{default: '0})
  logic [$bits(vtl_table_q)-1:0] vtl_table_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(vtl_table_q)), .VoterType(1)) i_vtl_table_q_voter (
    .a_i(vtl_table_q0), .b_i(vtl_table_q1), .c_i(vtl_table_q2), .majority_o(vtl_table_q_vote), .fault_detected_o(ff_tmr_err_0[9]));
  assign vtl_table_q = (vtl_table_q_vote);

  // For better wiring
  logic [NrParallelInstructions-1:0][NrVregfilePorts-1:0] vtl_table_wr;
  always_comb begin
    for (int id = 0; id < NrParallelInstructions; id++) begin
      vtl_table_wr[id] = {vtl_table_q[id].write, vtl_table_q[id].read};
    end
  end
`else
  assign ff_tmr_err_0[9] = 1'b0;
`endif


  // Did the instruction write to the VRF in the previous cycle?
`ifdef DOUBLE_BW
  logic [NumVLSUInterfaces-1:0] [NrParallelInstructions-1:0] wrote_result_q, wrote_result_d;

  // Following counters are used only by DOUBLE_BW for tracking
  logic [NumVLSUInterfaces-1:0] [NrParallelInstructions-1:0] done_result_q, done_result_d;

  // Counter to track the vlen completed for each instruction
  vlen_t [NrParallelInstructions-1:0] vl_cnt_d, vl_cnt_q, vl_max_d, vl_max_q;

  // Is this instruction a narrowing instruction?
  logic [NrParallelInstructions-1:0] narrow_q, narrow_d;

  // TMR: done_result_q (voted value in done_result_q, copies done_result_q0..2)
  logic [NumVLSUInterfaces-1:0] [NrParallelInstructions-1:0] done_result_q0, done_result_q1, done_result_q2;
  `FF(done_result_q0, done_result_d, '0)
  `FF(done_result_q1, done_result_d, '0)
  `FF(done_result_q2, done_result_d, '0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(done_result_q)), .VoterType(1)) i_done_result_q_voter (
    .a_i(done_result_q0), .b_i(done_result_q1), .c_i(done_result_q2), .majority_o(done_result_q), .fault_detected_o(ff_tmr_err_0[10]));
  // TMR: vl_cnt_q (voted value in vl_cnt_q, copies vl_cnt_q0..2)
  vlen_t [NrParallelInstructions-1:0] vl_cnt_q0, vl_cnt_q1, vl_cnt_q2;
  `FF(vl_cnt_q0, vl_cnt_d, '0)
  `FF(vl_cnt_q1, vl_cnt_d, '0)
  `FF(vl_cnt_q2, vl_cnt_d, '0)
  logic [$bits(vl_cnt_q)-1:0] vl_cnt_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(vl_cnt_q)), .VoterType(1)) i_vl_cnt_q_voter (
    .a_i(vl_cnt_q0), .b_i(vl_cnt_q1), .c_i(vl_cnt_q2), .majority_o(vl_cnt_q_vote), .fault_detected_o(ff_tmr_err_0[11]));
  assign vl_cnt_q = (vl_cnt_q_vote);
  // TMR: vl_max_q (voted value in vl_max_q, copies vl_max_q0..2)
  vlen_t [NrParallelInstructions-1:0] vl_max_q0, vl_max_q1, vl_max_q2;
  `FF(vl_max_q0, vl_max_d, '0)
  `FF(vl_max_q1, vl_max_d, '0)
  `FF(vl_max_q2, vl_max_d, '0)
  logic [$bits(vl_max_q)-1:0] vl_max_q_vote;
  bitwise_TMR_voter_fail #(.DataWidth($bits(vl_max_q)), .VoterType(1)) i_vl_max_q_voter (
    .a_i(vl_max_q0), .b_i(vl_max_q1), .c_i(vl_max_q2), .majority_o(vl_max_q_vote), .fault_detected_o(ff_tmr_err_0[12]));
  assign vl_max_q = (vl_max_q_vote);
  // TMR: narrow_q (voted value in narrow_q, copies narrow_q0..2)
  logic [NrParallelInstructions-1:0] narrow_q0, narrow_q1, narrow_q2;
  `FF(narrow_q0, narrow_d, '0)
  `FF(narrow_q1, narrow_d, '0)
  `FF(narrow_q2, narrow_d, '0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(narrow_q)), .VoterType(1)) i_narrow_q_voter (
    .a_i(narrow_q0), .b_i(narrow_q1), .c_i(narrow_q2), .majority_o(narrow_q), .fault_detected_o(ff_tmr_err_0[13]));
`else
  logic [NrParallelInstructions-1:0] wrote_result_q, wrote_result_d;
`endif

  // TMR: wrote_result_q (voted value in wrote_result_q, copies wrote_result_q0..2)
  logic [$bits(wrote_result_q)-1:0] wrote_result_q0, wrote_result_q1, wrote_result_q2;
  `FF(wrote_result_q0, wrote_result_d, '0)
  `FF(wrote_result_q1, wrote_result_d, '0)
  `FF(wrote_result_q2, wrote_result_d, '0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(wrote_result_q)), .VoterType(1)) i_wrote_result_q_voter (
    .a_i(wrote_result_q0), .b_i(wrote_result_q1), .c_i(wrote_result_q2), .majority_o(wrote_result_q), .fault_detected_o(ff_tmr_err_0[14]));

  // Is this instruction a narrowing or widening instruction?
  logic [NrParallelInstructions-1:0] narrow_wide_q, narrow_wide_d;
  // TMR: narrow_wide_q (voted value in narrow_wide_q, copies narrow_wide_q0..2)
  logic [NrParallelInstructions-1:0] narrow_wide_q0, narrow_wide_q1, narrow_wide_q2;
  `FF(narrow_wide_q0, narrow_wide_d, '0)
  `FF(narrow_wide_q1, narrow_wide_d, '0)
  `FF(narrow_wide_q2, narrow_wide_d, '0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(narrow_wide_q)), .VoterType(1)) i_narrow_wide_q_voter (
    .a_i(narrow_wide_q0), .b_i(narrow_wide_q1), .c_i(narrow_wide_q2), .majority_o(narrow_wide_q), .fault_detected_o(ff_tmr_err_0[15]));

  // Did this narrowing instruction write to the VRF in the previous cycle?
  logic [NrParallelInstructions-1:0] wrote_result_narrowing_q, wrote_result_narrowing_d;
  // TMR: wrote_result_narrowing_q (voted value in wrote_result_narrowing_q, copies wrote_result_narrowing_q0..2)
  logic [NrParallelInstructions-1:0] wrote_result_narrowing_q0, wrote_result_narrowing_q1, wrote_result_narrowing_q2;
  `FF(wrote_result_narrowing_q0, wrote_result_narrowing_d, '0)
  `FF(wrote_result_narrowing_q1, wrote_result_narrowing_d, '0)
  `FF(wrote_result_narrowing_q2, wrote_result_narrowing_d, '0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(wrote_result_narrowing_q)), .VoterType(1)) i_wrote_result_narrowing_q_voter (
    .a_i(wrote_result_narrowing_q0), .b_i(wrote_result_narrowing_q1), .c_i(wrote_result_narrowing_q2), .majority_o(wrote_result_narrowing_q), .fault_detected_o(ff_tmr_err_0[16]));

  always_comb begin : scoreboard
`ifdef DOUBLE_BW
    logic intID;
    int   VRFWriteSize;
`endif
    // Maintain stated
    read_table_d             = read_table_q;
    write_table_d            = write_table_q;
    scoreboard_d             = scoreboard_q;
    narrow_wide_d            = narrow_wide_q;
    wrote_result_narrowing_d = wrote_result_narrowing_q;
`ifdef VENTAGLIO
    vtl_table_d              = vtl_table_q;
    sb_vtl_redirect_read_o    = '0;
    sb_vtl_redirect_write_o   = '0;
`endif


    // Nobody wrote to the VRF yet
    wrote_result_d = '0;
    sb_enable_o    = '0;

`ifdef DOUBLE_BW
    done_result_d        = done_result_q;
    narrow_d             = narrow_q;
    vl_cnt_d             = vl_cnt_q;
    vl_max_d             = vl_max_q;
    intID                = 1'b0;
    VRFWriteSize         = 0;
`endif

    for (int unsigned port = 0; port < NrVregfilePorts; port++) begin
`ifdef DOUBLE_BW
      // Calculate the load-store interface id to use here for chaining
      // For vlsu ports use the write status of the corresponding interface
      if (port inside {SB_VLSU_VS2_RD0, SB_VLSU_VD_RD0, SB_VLSU_VD_WD0}) begin
        intID = 0;
      end else if (port inside {SB_VLSU_VS2_RD1, SB_VLSU_VD_RD1, SB_VLSU_VD_WD1}) begin
        intID = 1;
      // For non vlsu ports, use the vector length to find the interface id for write status checks
      end else begin
        intID = (vl_cnt_q[sb_id_i[port]] < vl_max_d[sb_id_i[port]]) ? 0 : 1;
      end

      // Enable the VRF port if the dependant instructions wrote in the previous cycle
      sb_enable_o[port] = sb_enable_i[port] && &(~scoreboard_q[sb_id_i[port]].deps | wrote_result_q[intID] | done_result_q[intID]) && (!(|scoreboard_q[sb_id_i[port]].deps) || !scoreboard_q[sb_id_i[port]].prevent_chaining);
`else
      // Enable the VRF port if the dependant instructions wrote in the previous cycle
      // sb_enable_o[port] - scoreboard check if you can use this vrf port
      // sb_enable_i[port] - some unit want to use this vrf port
      // sb_id_i[port] - the instruction ID that is using this port
      // &(~scoreboard_q[sb_id_i[port]].deps | wrote_result_q) - we either do not care about the other instructions, or they have wrote to vrf
      //                                                         in words: All dependencies must have written their results in the previous cycle
      sb_enable_o[port] = sb_enable_i[port] && &(~scoreboard_q[sb_id_i[port]].deps | wrote_result_q) && (!(|scoreboard_q[sb_id_i[port]].deps) || !scoreboard_q[sb_id_i[port]].prevent_chaining);
`endif

`ifdef VENTAGLIO
      if (sb_enable_o[port] && vtl_en_q) begin : proc_vtl_rw_o
        if (port < NrReadPorts) begin // read
          if (vtl_table_q[sb_id_i[port]].read[port]) begin
            sb_vtl_redirect_read_o[port] = 1'b1;
          end else begin
            sb_vtl_redirect_read_o[port] = 1'b0;
          end
        end else begin // write
          if (vtl_table_q[sb_id_i[port]].write[port - NrReadPorts]) begin
            sb_vtl_redirect_write_o[port - NrReadPorts] = 1'b1;
          end else begin
            sb_vtl_redirect_write_o[port - NrReadPorts] = 1'b0;
          end
        end
      end // proc_vtl_rw_o
`endif
    end

`ifdef DOUBLE_BW
    // Store the decisions
    for (int unsigned port = 0; port < NrVregfilePorts; port++) begin
      automatic int unsigned port_idx = port - SB_VFU_VD_WD;
      if (sb_enable_o[port]) begin
        // VFU and VSLDU: intID derived from vl_cnt progress, vl_cnt updated every successful write
        if (port inside {SB_VFU_VD_WD, SB_VSLDU_VD_WD}) begin
          intID        = (vl_cnt_q[sb_id_i[port]] < vl_max_d[sb_id_i[port]]) ? 0 : 1; // vl_max_d: halfway mark
          VRFWriteSize = narrow_q[sb_id_i[port]] ? VRFWordBWidth >> 1 : VRFWordBWidth;

          // Update vl_cnt if actually written into the VRF
          if (sb_wrote_result_i[port_idx])
            vl_cnt_d[sb_id_i[port]] += VRFWriteSize;

          wrote_result_narrowing_d[sb_id_i[port]] = sb_wrote_result_i[port_idx] ^ narrow_wide_q[sb_id_i[port]];
          wrote_result_d[intID][sb_id_i[port]]    = sb_wrote_result_i[port_idx] && (!narrow_wide_q[sb_id_i[port]] || wrote_result_narrowing_q[sb_id_i[port]]);
          if (vl_cnt_q[sb_id_i[port]] >= (vl_max_d[sb_id_i[port]] * (intID + 1) - VRFWriteSize))
            done_result_d[intID][sb_id_i[port]] = wrote_result_d[intID][sb_id_i[port]];
        end
        // VLSU: intID is fixed per interface (0 for WD0, 1 for WD1).
        //
        // Unlike VFU/VSLDU, sb_wrote_result_i here is a raw per-commit VRF
        // write pulse from the coalescing buffer (spatz_doublebw_vlsu.sv):
        // it fires once a VRF word is fully assembled, but that can be the
        // *first* of two word-commits a single vl=8-class load needs (one
        // per interface). A RAW-dependent's own intID only ever checks ONE
        // interface at admission time, so latching this transient pulse
        // into wrote_result_q would let it chain in as soon as interface
        // intID alone finishes -- without any guarantee the *other*
        // interface (which the same load may still be writing) has
        // committed too. That's the exact "controller enables chaining
        // after the first partial write" hazard riscvTests/vls_chain.c
        // exists to catch.
        //
        // There is no cheap per-interface "this is the load's true last
        // write" signal available here (unlike VFU/VSLDU's vl_cnt
        // threshold), so don't populate the fast-path wrote_result_q for
        // VLSU writers at all. Dependents instead wait for the
        // guaranteed-correct signal: vlsu_rsp_valid_i, which only fires
        // once *both* interfaces have committed, and which directly clears
        // this dependency's bit below (see the vlsu_rsp_valid_i block).
        // This costs a little chaining latency for VLSU-sourced RAW
        // dependencies but is otherwise correct.
        if (port inside {SB_VLSU_VD_WD0, SB_VLSU_VD_WD1}) begin
          wrote_result_narrowing_d[sb_id_i[port]] = sb_wrote_result_i[port_idx] ^ narrow_wide_q[sb_id_i[port]];
        end
      end
    end
`else
    // Store the decisions for all write-destination ports: VFU, VLSU, VSLDU
    for (int unsigned port = 0; port < NrVregfilePorts; port++) begin
      if (sb_enable_o[port] && (port inside {SB_VFU_VD_WD, SB_VLSU_VD_WD, SB_VSLDU_VD_WD})) begin
        automatic int unsigned port_idx = port - SB_VFU_VD_WD;
        wrote_result_narrowing_d[sb_id_i[port]] = sb_wrote_result_i[port_idx] ^ narrow_wide_q[sb_id_i[port]];
        wrote_result_d[sb_id_i[port]]           = sb_wrote_result_i[port_idx] && (!narrow_wide_q[sb_id_i[port]] || wrote_result_narrowing_q[sb_id_i[port]]);
      end
    end
`endif

    // A unit has finished its VRF access. Reset the scoreboard. For each instruction, check
    // if a dependency existed. If so, invalidate it.
    if (vfu_rsp_valid_i) begin
      for (int unsigned vreg = 0; vreg < NRVREG; vreg++) begin
        if (read_table_q[vreg].id == vfu_rsp_i.id && read_table_q[vreg].valid)
          read_table_d[vreg] = '0;
        if (write_table_q[vreg].id == vfu_rsp_i.id && write_table_q[vreg].valid)
          write_table_d[vreg] = '0;
      end

      scoreboard_d[vfu_rsp_i.id]             = '0;
      narrow_wide_d[vfu_rsp_i.id]            = 1'b0;
      wrote_result_narrowing_d[vfu_rsp_i.id] = 1'b0;
`ifdef VENTAGLIO
      vtl_table_d[vfu_rsp_i.id]              = '0;
`endif
`ifdef DOUBLE_BW
      narrow_d[vfu_rsp_i.id]                 = 1'b0;
      wrote_result_d[0][vfu_rsp_i.id]        = 1'b0;
      wrote_result_d[1][vfu_rsp_i.id]        = 1'b0;
      done_result_d[0][vfu_rsp_i.id]         = 1'b0;
      done_result_d[1][vfu_rsp_i.id]         = 1'b0;
      vl_cnt_d[vfu_rsp_i.id]                 = '0;
`endif
      for (int unsigned insn = 0; insn < NrParallelInstructions; insn++)
        scoreboard_d[insn].deps[vfu_rsp_i.id] = 1'b0;
    end
    if (vlsu_rsp_valid_i) begin
      for (int unsigned vreg = 0; vreg < NRVREG; vreg++) begin
        if (read_table_q[vreg].id == vlsu_rsp_i.id && read_table_q[vreg].valid)
          read_table_d[vreg] = '0;
        if (write_table_q[vreg].id == vlsu_rsp_i.id && write_table_q[vreg].valid)
          write_table_d[vreg] = '0;
      end
      scoreboard_d[vlsu_rsp_i.id]             = '0;
      narrow_wide_d[vlsu_rsp_i.id]            = 1'b0;
      wrote_result_narrowing_d[vlsu_rsp_i.id] = 1'b0;
`ifdef VENTAGLIO
      vtl_table_d[vlsu_rsp_i.id]              = '0;
`endif
`ifdef DOUBLE_BW
      narrow_d[vlsu_rsp_i.id]                 = 1'b0;
      wrote_result_d[0][vlsu_rsp_i.id]        = 1'b0;
      wrote_result_d[1][vlsu_rsp_i.id]        = 1'b0;
      done_result_d[0][vlsu_rsp_i.id]         = 1'b0;
      done_result_d[1][vlsu_rsp_i.id]         = 1'b0;
      vl_cnt_d[vlsu_rsp_i.id]                 = '0;
`endif
      for (int unsigned insn = 0; insn < NrParallelInstructions; insn++)
        scoreboard_d[insn].deps[vlsu_rsp_i.id] = 1'b0;
    end
    if (vsldu_rsp_valid_i) begin
      for (int unsigned vreg = 0; vreg < NRVREG; vreg++) begin
        if (read_table_q[vreg].id == vsldu_rsp_i.id && read_table_q[vreg].valid)
          read_table_d[vreg] = '0;
        if (write_table_q[vreg].id == vsldu_rsp_i.id && write_table_q[vreg].valid)
          write_table_d[vreg] = '0;
      end

      scoreboard_d[vsldu_rsp_i.id]             = '0;
      narrow_wide_d[vsldu_rsp_i.id]            = 1'b0;
      wrote_result_narrowing_d[vsldu_rsp_i.id] = 1'b0;
`ifdef VENTAGLIO
      vtl_table_d[vsldu_rsp_i.id]              = '0;
`endif
`ifdef DOUBLE_BW
      narrow_d[vsldu_rsp_i.id]                 = 1'b0;
      wrote_result_d[0][vsldu_rsp_i.id]        = 1'b0;
      wrote_result_d[1][vsldu_rsp_i.id]        = 1'b0;
      done_result_d[0][vsldu_rsp_i.id]         = 1'b0;
      done_result_d[1][vsldu_rsp_i.id]         = 1'b0;
      vl_cnt_d[vsldu_rsp_i.id]                 = '0;
`endif
      for (int unsigned insn = 0; insn < NrParallelInstructions; insn++)
        scoreboard_d[insn].deps[vsldu_rsp_i.id] = 1'b0;
    end
`ifdef VENTAGLIO
    if (vtl_rsp_valid_i) begin
      for (int unsigned vreg = 0; vreg < NRVREG; vreg++) begin
        if (read_table_q[vreg].id == vtl_rsp_i.id && read_table_q[vreg].valid)
          read_table_d[vreg] = '0;
        if (write_table_q[vreg].id == vtl_rsp_i.id && write_table_q[vreg].valid)
          write_table_d[vreg] = '0;
      end

      scoreboard_d[vtl_rsp_i.id]             = '0;
      narrow_wide_d[vtl_rsp_i.id]            = 1'b0;
      wrote_result_narrowing_d[vtl_rsp_i.id] = 1'b0;
      vtl_table_d[vtl_rsp_i.id]              = '0;
      for (int unsigned insn = 0; insn < NrParallelInstructions; insn++)
        scoreboard_d[insn].deps[vtl_rsp_i.id] = 1'b0;
    end
`endif

    // Initialize the scoreboard metadata if we have a new instruction issued.
    if (spatz_req_valid && spatz_req.ex_unit != CON) begin
`ifdef VENTAGLIO
      // VTL forward extension
      vtl_table_d[spatz_req.id] = '{use_vtl: 1'b0, write: '0, read: '0}; // init a table entry
      if (vtl_en_q) begin
        case (spatz_req.ex_unit)
          VFU: begin
            // First mark this instruction with VTL usage
            if (spatz_req.op_vtl.use_vtl) begin
              vtl_table_d[spatz_req.id].use_vtl = 1'b1;
            end
            // Then mark the request from which port should be redirected to VTL
            // Let's say if v8 is mapped to VTL
            // for an instruction do not use VTL, v8 is still in Vregfile
            // This is distinguished from spatz_req.op_vtl settings
            if (spatz_req.use_vs1   && |((32'b1 << spatz_req.vs1) & VTLVreg_q) ) // VFU read: vs1
              vtl_table_d[spatz_req.id].read[SB_VFU_VS1_RD] = 1'b1;
            if (spatz_req.use_vs2   && |((32'b1 << spatz_req.vs2) & VTLVreg_q) ) // VFU read: vs2
              vtl_table_d[spatz_req.id].read[SB_VFU_VS2_RD] = 1'b1;
            if (spatz_req.vd_is_src && |((32'b1 << spatz_req.vd) & VTLVreg_q) ) // VFU read: vd
              vtl_table_d[spatz_req.id].read[SB_VFU_VD_RD] = 1'b1;
            if (spatz_req.use_vd    && |((32'b1 << spatz_req.vd) & VTLVreg_q) )   // VFU write: vd
              vtl_table_d[spatz_req.id].write[SB_VFU_VD_WD-NrReadPorts] = 1'b1;
          end
          LSU: begin
            // bowwang: we do not set ld/st instruction as `use_vtl`
            //          set 'use_vtl' is to add an addtional check for scoreboard, ensuring the index is ready to use
            //          which should be changed (?) if we want to support unstructured sparsity

            // Normal ld/st instructions are considered
            // `vlx` instructions never map to VTL
            if (spatz_req.use_vd && |((32'b1 << spatz_req.op_vtl.old_vd) & VTLVreg_q) && !spatz_req.op_vtl.is_load_idx && spatz_req.op_mem.is_load) begin
              vtl_table_d[spatz_req.id].write[SB_VLSU_VD_WD-NrReadPorts] = 1'b1; // w
            end
            if (spatz_req.use_vd && |((32'b1 << spatz_req.op_vtl.old_vd) & VTLVreg_q) && !spatz_req.op_vtl.is_load_idx && !spatz_req.op_mem.is_load) begin
              vtl_table_d[spatz_req.id].read[SB_VLSU_VD_RD] = 1'b1; // r
            end
          end
          default: begin
            vtl_table_d[spatz_req.id] = '{use_vtl: 1'b0, write: '0, read: '0};
          end
        endcase
      end
`endif

      // RAW hazard
      if (spatz_req.use_vs2) begin
        scoreboard_d[spatz_req.id].deps[write_table_d[spatz_req.vs2].id] |= write_table_d[spatz_req.vs2].valid;
        read_table_d[spatz_req.vs2] = {spatz_req.id, 1'b1};
      end
      if (spatz_req.use_vs1) begin
        scoreboard_d[spatz_req.id].deps[write_table_d[spatz_req.vs1].id] |= write_table_d[spatz_req.vs1].valid;
        read_table_d[spatz_req.vs1] = {spatz_req.id, 1'b1};
      end
      if (spatz_req.vd_is_src) begin
        scoreboard_d[spatz_req.id].deps[write_table_d[spatz_req.vd].id] |= write_table_d[spatz_req.vd].valid;
        read_table_d[spatz_req.vd] = {spatz_req.id, 1'b1};
      end
      // tackling v0 RAW hazard
      // v0 is only a source if the op is actually masked. The decoder sets vm in op_mem for
      // loads/stores (op_arith.vm stays 0), so use the per-unit vm bit: otherwise every
      // load/store (e.g. vle v0) overwrites read_table_d[0] with itself and loses the WAR
      // dependency on the real last reader of v0 checked in the WAW/WAR block below.
      if ((spatz_req.ex_unit == LSU) ? !spatz_req.op_mem.vm : !spatz_req.op_arith.vm) begin
        scoreboard_d[spatz_req.id].deps[write_table_d[0].id] |= write_table_d[0].valid;
        read_table_d[0] = {spatz_req.id, 1'b1};
      end

`ifdef VENTAGLIO
      // RAW hazard on the explicit index vreg used by vfxmacc.vrf
      if (spatz_req.op_vtl.use_vtl) begin
        scoreboard_d[spatz_req.id].deps[write_table_d[spatz_req.op_vtl.idx_vreg].id] |=
            write_table_d[spatz_req.op_vtl.idx_vreg].valid;
        read_table_d[spatz_req.op_vtl.idx_vreg] = {spatz_req.id, 1'b1};
      end
`endif

      // WAW and WAR hazards
      if (spatz_req.use_vd) begin
        scoreboard_d[spatz_req.id].deps[write_table_d[spatz_req.vd].id] |= write_table_d[spatz_req.vd].valid;
        scoreboard_d[spatz_req.id].deps[read_table_d[spatz_req.vd].id] |= read_table_d[spatz_req.vd].valid;
        if (spatz_req.op inside {VLX}) begin
          scoreboard_d[spatz_req.id].deps = '0;
        end
        write_table_d[spatz_req.vd] = {spatz_req.id, 1'b1};
      end

      // Is this a risky instruction which should not chain?
      if (spatz_req.op inside {VSLIDEUP, VLSE, VLXE, VSSE, VSXE})
        scoreboard_d[spatz_req.id].prevent_chaining = 1'b1;

      // Is this a narrowing or widening instruction?
      if (spatz_req.op_arith.is_narrowing || spatz_req.op_arith.widen_vs1 || spatz_req.op_arith.widen_vs2)
        narrow_wide_d[spatz_req.id] = 1'b1;

`ifdef DOUBLE_BW
      narrow_d[spatz_req.id] = spatz_req.op_arith.is_narrowing;

      // Track request vl for vector chaining, used only for DOUBLE_BW
      // Default spatz uses 1-bit credit counter using wrote_result_q for chaining
      vl_max_d[spatz_req.id] = (spatz_req.vl >> 1) << spatz_req.vtype.vsew;
      vl_cnt_d[spatz_req.id] = '0;
`endif
    end

    // An instruction never depends on itself
    for (int insn = 0; insn < NrParallelInstructions; insn++)
      scoreboard_d[insn].deps[insn] = 1'b0;
  end

  // Per-vreg "writer in flight" export. Sourced from `write_table_d` (the
  // about-to-register value) rather than `write_table_q` so the signal
  // falls the same cycle the writer's response fires, not one cycle
  // later. This lets Ventaglio's `fetch_for_next` prefetch a freshly-
  // written index vreg (e.g. sp-SpMV's v20 written by vlx) one cycle
  // sooner — saving one cycle of the inter-op bubble on `rvalid_o` at
  // the VFU boundary. Issue side is unaffected: write_table_d goes high
  // the cycle a writer is admitted, same as before. Safe because the
  // _d wire is a combinational fan-in of registered inputs only
  // (write_table_q, *_rsp_valid_i, *_rsp_i.id, and the issue claims),
  // and the prefetch consumer is itself fully combinational so cycle-
  // accurate visibility is what we want.
`ifdef VENTAGLIO
  for (genvar v = 0; v < NRVREG; v++) begin : gen_vreg_pending_export
    assign vreg_write_pending_o[v] = write_table_d[v].valid;
  end
`endif

  /////////////
  // Issuing //
  /////////////

  // Retire CSR instruction and write back result to main core.
  logic retire_csr;

  // We stall issuing a new instruction if the corresponding execution unit is
  // not ready yet. Or we have a change in LMUL, for which we need to let all the
  // units finish first before scheduling a new operation (to avoid running into
  // issues with the socreboard).
  logic stall, vfu_stall, vlsu_stall, vsldu_stall, vtl_stall;
  assign stall       = (vfu_stall | vlsu_stall | vsldu_stall | vtl_stall)
                       & req_buffer_valid;
  assign vfu_stall   = ~vfu_req_ready_i & (spatz_req.ex_unit == VFU);
  assign vlsu_stall  = ~vlsu_req_ready_i & (spatz_req.ex_unit == LSU);
`ifdef VENTAGLIO
  // VSLDU stalls only for true SLD-routed non-VTL ops (the VTL/VSLDU
  // shared-port arbiter routes use_vtl ops through ventaglio instead).
  assign vsldu_stall = ~vsldu_req_ready_i &
                       (spatz_req.ex_unit == SLD && !spatz_req.op_vtl.use_vtl);
  // VTL stalls for ANY use_vtl op (vventclr = SLD-routed, vfx = VFU-routed)
  // so vfxmacc/vfxmul wait for vventclr (and other in-flight VTL ops) to
  // drain ventaglio's spill register before admitting.
  assign vtl_stall   = ~vtl_req_ready_i & spatz_req.op_vtl.use_vtl;
`else
  assign vsldu_stall = ~vsldu_req_ready_i & (spatz_req.ex_unit == SLD);
  assign vtl_stall   = 1'b0;
`endif

  // Running instructions
  logic      [NrParallelInstructions-1:0] running_insn_d, running_insn_q;
  spatz_id_t                              next_insn_id;
  logic                                   running_insn_full;
  // TMR: running_insn_q (voted value in running_insn_q, copies running_insn_q0..2)
  logic      [NrParallelInstructions-1:0] running_insn_q0, running_insn_q1, running_insn_q2;
  `FF(running_insn_q0, running_insn_d, '0)
  `FF(running_insn_q1, running_insn_d, '0)
  `FF(running_insn_q2, running_insn_d, '0)
  bitwise_TMR_voter_fail #(.DataWidth($bits(running_insn_q)), .VoterType(1)) i_running_insn_q_voter (
    .a_i(running_insn_q0), .b_i(running_insn_q1), .c_i(running_insn_q2), .majority_o(running_insn_q), .fault_detected_o(ff_tmr_err_0[17]));
  logic                                   insn_shortcut_en;
  spatz_id_t                              insn_shortcut_id;

  find_first_one #(
    .WIDTH(NrParallelInstructions)
  ) i_ffo_next_insn_id (
    .in_i       (~running_insn_q  ),
    .first_one_o(next_insn_id     ),
    .no_ones_o  (running_insn_full)
  );

  // Pop the buffer if we do not have a unit stall
  assign req_buffer_pop = !stall && req_buffer_valid && !running_insn_full;

  // Issue new operation to execution units
  always_comb begin : ex_issue
    retire_csr = 1'b0;

    // Define new spatz request
    spatz_req             = buffer_spatz_req;
    spatz_req.id          = next_insn_id;
`ifdef VENTAGLIO
    spatz_req_vtl_illegal = !vtl_en_q && decoder_rsp.spatz_req.op_vtl.use_vtl; // illegal if vtl is disabled but used
    spatz_req_illegal     = decoder_rsp_valid ? decoder_rsp.instr_illegal || spatz_req_vtl_illegal : 1'b0;
`else
    spatz_req_illegal     = decoder_rsp_valid ? decoder_rsp.instr_illegal : 1'b0;
`endif
    spatz_req_valid       = req_buffer_pop && !spatz_req_illegal && (!running_insn_full);

    // We have a new instruction and there is no stall.
    if (spatz_req_valid) begin
      case (spatz_req.ex_unit)
        VFU: begin
          // Overwrite all csrs in request
          spatz_req.vtype  = vtype_q;
          spatz_req.vl     = spatz_req.op_arith.widen_vs1 || spatz_req.op_arith.widen_vs2 ? vl_q * 2 : vl_q;
          spatz_req.vstart = vstart_q;

          // Is this a scalar request?
          if (spatz_req.op_arith.is_scalar) begin
            spatz_req.vtype  = buffer_spatz_req.vtype;
            spatz_req.vl     = 1;
            spatz_req.vstart = '0;
          end

`ifdef VENTAGLIO
          // Is this a VTL related instruction?
          if (spatz_req.op_vtl.use_vtl) begin
            spatz_req.op_vtl.sp_cfg = VTL_cfg_q;
          end
`endif
        end

        LSU: begin
          // Overwrite vl and vstart in request (preserve vtype with vsew)
          spatz_req.vl     = vl_q;
          spatz_req.vstart = vstart_q;
          // The decoder's load/store branches set `op_vtl.old_vd = ls_vd`
          // unconditionally (the field stays defined regardless of
          // VENTAGLIO), but they comment out the direct `spatz_req.vd = ls_vd`
          // assignment. So we copy `op_vtl.old_vd -> vd` here in the
          // controller for ALL builds. When VENTAGLIO=off this is just
          // "use the decoded ls_vd"; when VENTAGLIO=on the VTL block below
          // may further remap `vd` based on the sparsity ratio.
          spatz_req.vd     = spatz_req.op_vtl.old_vd;
`ifdef VENTAGLIO
          // If VTL is enabled, we add vtl_cfg to support vlx instruction
          if (vtl_en_q) begin
            spatz_req.op_vtl.sp_cfg = VTL_cfg_q;
          end
          if (VTLVreg_q[spatz_req.op_vtl.old_vd] && vtl_en_q) begin
            // VTL extension is enabled, the target vreg is mapped to VTL
            spatz_req.vl = (VTL_cfg_q.sp_cfg_ratio == SP_RATIO_025) ? vl_q << 2 :
                           (VTL_cfg_q.sp_cfg_ratio == SP_RATIO_050) ? vl_q << 1 : vl_q;
            spatz_req.vd = (VTL_cfg_q.sp_cfg_ratio == SP_RATIO_025) ? spatz_req.op_vtl.old_vd << 2 :
                           (VTL_cfg_q.sp_cfg_ratio == SP_RATIO_050) ? spatz_req.op_vtl.old_vd << 1 : spatz_req.op_vtl.old_vd;
          end
`endif
        end

        SLD: begin
          // Overwrite all csrs in request
          spatz_req.vtype  = vtype_q;
          spatz_req.vl     = vl_q;
          spatz_req.vstart = vstart_q;

          // Is this a scalar request?
          if (spatz_req.op_arith.is_scalar) begin
            spatz_req.vl     = 1;
            spatz_req.vstart = '0;
          end
        end

        default: begin
          // Do not overwrite csrs, but retire new csr information
          retire_csr = 1'b1;
        end
      endcase
    end
  end // ex_issue

  always_comb begin: proc_next_insn_id
    // Maintain state
    running_insn_d = running_insn_q;

    // New instruction!
    if (spatz_req_valid && spatz_req.ex_unit != CON)
      running_insn_d[next_insn_id] = 1'b1;

    // Finished a instruction
    if (vfu_rsp_valid_i) begin
      running_insn_d[vfu_rsp_i.id] = 1'b0;
    end
    if (vlsu_rsp_valid_i) begin
      running_insn_d[vlsu_rsp_i.id] = 1'b0;
    end
    if (vsldu_rsp_valid_i) begin
      running_insn_d[vsldu_rsp_i.id] = 1'b0;
    end
`ifdef VENTAGLIO
    if (vtl_rsp_valid_i) begin
      running_insn_d[vtl_rsp_i.id] = 1'b0;
    end
`endif
  end: proc_next_insn_id

  // Respond to core about the decoded instruction.
  always_comb begin : acc_issue_resp
    issue_rsp_o = '0;

    // Is there something running on Spatz? If so, prevent Snitch from reading the fcsr register
    issue_rsp_o.isfloat = |running_insn_q;

    // We have a new valid instruction
    if (decoder_rsp_valid && !decoder_rsp.instr_illegal) begin
      // Accept the new instruction
      issue_rsp_o.accept = 1'b1;

      case (decoder_rsp.spatz_req.ex_unit)
        CON: begin
          issue_rsp_o.writeback = spatz_req.use_rd;
        end // CON
        VFU: begin
          // vtype is illegal -> illegal instruction
          if (vtype_q.vill) begin
            issue_rsp_o.accept = 1'b0;
          end
        end // VFU
        LSU: begin
          issue_rsp_o.loadstore = 1'b1;
          // vtype is illegal -> illegal instruction
          if (vtype_q.vill) begin
            issue_rsp_o.accept = 1'b0;
          end
        end // LSU
        SLD: begin
          // vtype is illegal -> illegal instruction
          if (vtype_q.vill) begin
            issue_rsp_o.accept = 1'b0;
          end
        end // SLD
        default:;
      endcase // Operation type
    // The decoding resulted in an illegal instruction
    end else if (decoder_rsp_valid && decoder_rsp.instr_illegal) begin
      // Do not accept it
      issue_rsp_o.accept = 1'b0;
    end
  end // acc_issue_resp

  //////////////
  // Retiring //
  //////////////

  vfu_rsp_t vfu_rsp;
  logic     vfu_rsp_valid;
  logic     vfu_rsp_ready;

  logic [1:0] vfu_scalar_response_err;
  rel_spill_register #(
    .TmrHandshake(1'b0),
    .T(vfu_rsp_t)
  ) i_vfu_scalar_response (
    .clk_i  (clk_i                          ),
    .rst_ni (rst_ni                         ),
    .data_i (vfu_rsp_i                      ),
    .valid_i(vfu_rsp_valid_i && vfu_rsp_i.wb),
    .ready_o(vfu_rsp_ready_o                ),
    .data_o (vfu_rsp                        ),
    .valid_o(vfu_rsp_valid                  ),
    .ready_i(vfu_rsp_ready                  ),
    .err_o            (vfu_scalar_response_err),
    .data_corrector_o (),
    .data_corrected_i ('0)
  );

  logic       rsp_valid_d;
  logic       rsp_ready_d;
  spatz_rsp_t rsp_d;
  logic [1:0] spatz_rsp_register_err;
  rel_spill_register #(
    .TmrHandshake(1'b0),
    .T     (spatz_rsp_t ),
    .Bypass(!RegisterRsp)
  ) i_spatz_rsp_register (
    .clk_i  (clk_i       ),
    .rst_ni (rst_ni      ),
    .data_i (rsp_d       ),
    .valid_i(rsp_valid_d ),
    .ready_o(rsp_ready_d ),
    .data_o (rsp_o       ),
    .valid_o(rsp_valid_o ),
    .ready_i(rsp_ready_i ),
    .err_o            (spatz_rsp_register_err),
    .data_corrector_o (),
    .data_corrected_i ('0)
  );

  // Retire an operation/instruction and write back result to core
  // if necessary.
  always_comb begin : retire
    rsp_d       = '0;
    rsp_valid_d = '0;

    vfu_rsp_ready = 1'b0;

    if (retire_csr) begin
`ifdef MEMPOOL_SPATZ
      rsp_d.write = 1'b1;
`endif
      // Read CSR and write back to cpu
      if (spatz_req.op == VCSR) begin
        if (spatz_req.use_rd) begin
          unique case (spatz_req.op_csr.addr)
            riscv_instr::CSR_VSTART: rsp_d.data = elen_t'(vstart_q);
            riscv_instr::CSR_VL    : rsp_d.data = elen_t'(vl_q);
            riscv_instr::CSR_VTYPE : rsp_d.data = elen_t'(vtype_q);
            riscv_instr::CSR_VLENB : rsp_d.data = elen_t'(VLENB);
            riscv_instr::CSR_VXSAT : rsp_d.data = '0;
            riscv_instr::CSR_VXRM  : rsp_d.data = '0;
            riscv_instr::CSR_VCSR  : rsp_d.data = '0;
            default: rsp_d.data                 = '0;
          endcase
        end
        rsp_d.id    = spatz_req.rd;
        rsp_valid_d = 1'b1;
      end else begin
        // Change configuration and send back vl
        rsp_d.id    = spatz_req.rd;
        rsp_d.data  = elen_t'(vl_d);
        rsp_valid_d = 1'b1;
      end
    end else if (vfu_rsp_valid) begin
      rsp_d.id      = vfu_rsp.rd;
      rsp_d.data    = vfu_rsp.result;
`ifdef MEMPOOL_SPATZ
      rsp_d.write   = 1'b1;
`endif
      rsp_valid_d   = 1'b1;
      vfu_rsp_ready = rsp_ready_d;
    end
  end // retire

  // Signal to core that Spatz is ready for a new instruction
  assign issue_ready_o = req_buffer_ready;

  // Send request off to execution units
  // Simulation only: unused scalar operands (e.g. rs2 of an FP convert) can
  // arrive as X from the core. The operation queues protect the whole
  // spatz_req_t with one Hsiao codeword, so a single X bit would turn the
  // entire decoded request into X. Replace X operand bits by 0 on the way out.
  spatz_req_t spatz_req_clean;
  always_comb begin
    spatz_req_clean = spatz_req;
`ifndef TARGET_SYNTHESIS
    for (int unsigned b = 0; b < $bits(spatz_req.rs1); b++) begin
      if ($isunknown(spatz_req.rs1[b])) spatz_req_clean.rs1[b] = 1'b0;
      if ($isunknown(spatz_req.rs2[b])) spatz_req_clean.rs2[b] = 1'b0;
      if ($isunknown(spatz_req.rsd[b])) spatz_req_clean.rsd[b] = 1'b0;
    end
`endif
  end
  assign spatz_req_o       = spatz_req_clean;
  assign spatz_req_valid_o = spatz_req_valid;

  assign controller_correctable_fault_o   = vfu_scalar_response_err[0] | spatz_rsp_register_err[0] | ff_tmr_fault_any
                                            | req_buffer_ecc_correctable | req_buffer_fifo_correctable;
  assign controller_uncorrectable_fault_o = vfu_scalar_response_err[1] | spatz_rsp_register_err[1]
                                            | req_buffer_ecc_uncorrectable;

endmodule : spatz_controller
