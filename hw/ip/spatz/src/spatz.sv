// Copyright 2023 ETH Zurich and University of Bologna.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Author: Matheus Cavalcante, ETH Zurich
//
// This is the toplevel module of Spatz. It contains all other Spatz modules.
// This includes the Controller, which interfaces with the main core and handles
// instruction decoding, operation issuing to the other units, and result write
// back to the core. The Vector Functional Unit (VFU) is the high throughput
// unit that executes all arithmetic and logical operations. The Load/Store Unit
// (LSU) is used to load vectors from memory to the register file and store them
// back again. Finally, the Vector Register File (VRF) is the main register file
// that stores all of the currently used vectors close to the execution units.

module spatz import spatz_pkg::*; import rvv_pkg::*; import fpnew_pkg::*; #(
    parameter int                  unsigned NrMemPorts          = 1,
    parameter bit                           RegisterRsp         = 0,
    // Memory request (VLSU)
    parameter type                          spatz_mem_req_t     = logic,
    parameter type                          spatz_mem_rsp_t     = logic,
    parameter int unsigned                  TCDMAddrWidth       = 0,
    // Memory request (FP Sequencer)
    parameter type                          dreq_t              = logic,
    parameter type                          drsp_t              = logic,
    // Snitch interface
    parameter type                          spatz_issue_req_t   = logic,
    parameter type                          spatz_issue_rsp_t   = logic,
    parameter type                          spatz_rsp_t         = logic,
    /// FPU configuration.
    parameter fpu_implementation_t          FPUImplementation   = fpu_implementation_t'(0),
    // Derived parameters. DO NOT CHANGE!
    parameter int                  unsigned NumOutstandingLoads = 8
  ) (
    input  logic                              clk_i,
    input  logic                              rst_ni,
    input  logic                              testmode_i,
    input  logic             [31:0]           hart_id_i,
    // Snitch Interface
    input  logic                              issue_valid_i,
    output logic                              issue_ready_o,
    input  spatz_issue_req_t                  issue_req_i,
    output spatz_issue_rsp_t                  issue_rsp_o,
    output logic                              rsp_valid_o,
    input  logic                              rsp_ready_i,
    output spatz_rsp_t                        rsp_o,
    // Memory Request
    output spatz_mem_req_t   [NrMemPorts-1:0] spatz_mem_req_o,
    output logic             [NrMemPorts-1:0] spatz_mem_req_valid_o,
    input  logic             [NrMemPorts-1:0] spatz_mem_req_ready_i,
    input  spatz_mem_rsp_t   [NrMemPorts-1:0] spatz_mem_rsp_i,
    input  logic             [NrMemPorts-1:0] spatz_mem_rsp_valid_i,
    // Memory Finished
    output logic             [1:0]            spatz_mem_finished_o,
    output logic             [1:0]            spatz_mem_str_finished_o,
    // FPU memory interface interface
`ifdef MEMPOOL_SPATZ
    output logic                              fp_lsu_mem_req_valid_o,
    input  logic                              fp_lsu_mem_req_ready_i,
    input  logic                              fp_lsu_mem_rsp_valid_i,
    output logic                              fp_lsu_mem_rsp_ready_o,
`endif
    output dreq_t                             fp_lsu_mem_req_o,
    input  drsp_t                             fp_lsu_mem_rsp_i,
    // FPU side channel
    input  roundmode_e                        fpu_rnd_mode_i,
    input  fmt_mode_t                         fpu_fmt_mode_i,
    output status_t                           fpu_status_o,
    // ECC VRF outputs
    output logic                              vrf_single_error_o,
    output logic                              vrf_multi_error_o,
    // fpu_sequencer error outputs
    output logic                              fpu_sequencer_correctable_error_o,
    output logic                              fpu_sequencer_uncorrectable_error_o,
    // VLSU error outputs
    output logic                              vlsu_correctable_error_o,
    output logic                              vlsu_uncorrectable_error_o,
    // VFU error outputs
    output logic                              vfu_correctable_error_o,
    output logic                              vfu_uncorrectable_error_o,
    // controller errors
    output logic                              controller_correctable_error_o,
    output logic                              controller_uncorrectable_error_o,
    output logic                              vsldu_correctable_error_o,
    output logic                              vsldu_uncorrectable_error_o
  );

  ////////////////
  // Parameters //
  ////////////////

  // Number of ports of the vector register file
  localparam int unsigned NrWritePorts = 2 + NumVLSUInterfaces; // 1 for VFU and SLDU each and 1 for each VLSU
  localparam int unsigned NrReadPorts  = 4 + 2*NumVLSUInterfaces; // 3 for VFU, 1 for SLDU and 2 for each VLSU interface

  // FPU buffer size (need atleast depth of 2 to hide conflicts)
  localparam int unsigned FpuBufDepth = 4;
  localparam int unsigned VlsuBufDepth = 2;

  /////////////
  // Signals //
  /////////////

  // Spatz request
  spatz_req_t spatz_req;
  logic       spatz_req_valid;

  logic     vfu_req_ready;
  logic     vfu_rsp_ready;
  logic     vfu_rsp_valid, vfu_rsp_buf_valid;
  vfu_rsp_t vfu_rsp, vfu_rsp_buf;

  logic      vlsu_req_ready;
  logic      vlsu_rsp_valid, vlsu_rsp_buf_valid;
  vlsu_rsp_t vlsu_rsp, vlsu_rsp_buf;

  logic       vsldu_req_ready;
  logic       vsldu_rsp_valid;
  vsldu_rsp_t vsldu_rsp;

`ifdef VENTAGLIO
  // VTL gets its own control-path handshakes to the controller. Sharing
  // the physical VRF port with VSLDU does not extend to admit/retire —
  // the controller has to know which unit took an op and which unit is
  // retiring it.
  logic       vtl_req_ready;
  logic       vtl_rsp_valid;
  vsldu_rsp_t vtl_rsp;
`endif

  // Buffer structure to track data information for writes from FPU and VLSU to VRF
  // When the responses from EX units are not committed to the VRF,
  // buffers store the metadata to commit to the VRF in later cycles

  logic [$clog2(FpuBufDepth)-1:0] vfu_buf_usage;
  logic [$clog2(VlsuBufDepth)-1:0] vlsu_buf_usage;

  typedef struct packed {
    vrf_data_t wdata;
    vrf_addr_t waddr;
    vrf_be_t   wbe;
    spatz_id_t wid;
    vfu_rsp_t rsp;
    logic rsp_valid;
  } vfu_buf_t;

  vfu_buf_t vfu_buf_data;

  typedef struct packed {
    // ECC-width: VLSU (doublebw) interface 1 emits already-encoded codewords
    // directly (see spatz_doublebw_vlsu.sv), so this buffer must carry the
    // full codeword through, not the plain payload. CWWidth (=ELEN+7) isn't
    // declared until later in this file, so spelled out here to avoid a
    // forward reference.
    logic [N_FU*(ELEN+7)-1:0] wdata;
    vrf_addr_t waddr;
    vrf_be_t   wbe;
    spatz_id_t wid;
    vlsu_rsp_t rsp;
    logic rsp_valid;
  } vlsu_buf_t;

  vlsu_buf_t vlsu_buf_data;

  /////////////////////
  //  FPU sequencer  //
  /////////////////////

  // X Interface
  spatz_issue_req_t issue_req;
  logic             issue_valid;
  logic             issue_ready;
  spatz_issue_rsp_t issue_rsp;
  spatz_rsp_t       resp;
  logic             resp_valid;
  logic             resp_ready;

  // Did we finish a memory request?
  logic fp_lsu_mem_finished;
  logic fp_lsu_mem_str_finished;
  logic spatz_mem_finished;
  logic spatz_mem_str_finished;
  assign spatz_mem_finished_o     = {spatz_mem_finished, fp_lsu_mem_finished};
  assign spatz_mem_str_finished_o = {spatz_mem_str_finished, fp_lsu_mem_str_finished};

  if (!FPU) begin: gen_no_fpu_sequencer
    // Spatz configured without an FPU. Just forward the requests to Spatz.
    assign issue_req     = issue_req_i;
    assign issue_valid   = issue_valid_i;
    assign issue_ready_o = issue_ready;
    assign issue_rsp_o   = issue_rsp;

    assign rsp_o       = resp;
    assign rsp_valid_o = resp_valid;
    assign resp_ready  = rsp_ready_i;

    // Tie the memory interface to zero
    assign fp_lsu_mem_req_o        = '0;
`ifdef MEMPOOL_SPATZ
    assign fp_lsu_mem_req_valid_o  = 1'b0;
    assign fp_lsu_mem_rsp_ready_o  = 1'b0;
`endif
    assign fp_lsu_mem_finished     = 1'b0;
    assign fp_lsu_mem_str_finished = 1'b0;
    assign fpu_sequencer_correctable_error_o   = 1'b0;
    assign fpu_sequencer_uncorrectable_error_o = 1'b0;
  end: gen_no_fpu_sequencer else begin: gen_fpu_sequencer
    spatz_fpu_sequencer #(
      .dreq_t             (dreq_t              ),
      .drsp_t             (drsp_t              ),
      .spatz_issue_req_t  (spatz_issue_req_t   ),
      .spatz_issue_rsp_t  (spatz_issue_rsp_t   ),
      .spatz_rsp_t        (spatz_rsp_t         ),
      .NumOutstandingLoads(NumOutstandingLoads )
    ) i_fpu_sequencer (
      .clk_i                    ( clk_i                  ),
      .rst_ni                   ( rst_ni                 ),
      // Snitch interface
      .issue_req_i              ( issue_req_i            ),
      .issue_valid_i            ( issue_valid_i          ),
      .issue_ready_o            ( issue_ready_o          ),
      .issue_rsp_o              ( issue_rsp_o            ),
      .resp_o                   ( rsp_o                  ),
      .resp_valid_o             ( rsp_valid_o            ),
      .resp_ready_i             ( rsp_ready_i            ),
      // Spatz interface
      .issue_req_o              ( issue_req              ),
      .issue_valid_o            ( issue_valid            ),
      .issue_ready_i            ( issue_ready            ),
      .issue_rsp_i              ( issue_rsp              ),
      .resp_i                   ( resp                   ),
      .resp_valid_i             ( resp_valid             ),
      .resp_ready_o             ( resp_ready             ),
      // Memory interface
`ifdef MEMPOOL_SPATZ
      .fp_lsu_mem_req_valid_o   ( fp_lsu_mem_req_valid_o ),
      .fp_lsu_mem_req_ready_i   ( fp_lsu_mem_req_ready_i ),
      .fp_lsu_mem_rsp_valid_i   ( fp_lsu_mem_rsp_valid_i ),
      .fp_lsu_mem_rsp_ready_o   ( fp_lsu_mem_rsp_ready_o ),
`endif
      .fp_lsu_mem_req_o         ( fp_lsu_mem_req_o       ),
      .fp_lsu_mem_rsp_i         ( fp_lsu_mem_rsp_i       ),
      .fp_lsu_mem_finished_o    ( fp_lsu_mem_finished    ),
      .fp_lsu_mem_str_finished_o( fp_lsu_mem_str_finished),
      // Spatz VLSU side channel
      .spatz_mem_finished_i     ( spatz_mem_finished     ),
      .spatz_mem_str_finished_i ( spatz_mem_str_finished ),
      .fpu_sequencer_correctable_fault_o    (fpu_sequencer_correctable_error_o),
      .fpu_sequencer_uncorrectable_fault_o    (fpu_sequencer_uncorrectable_error_o)
    );
  end: gen_fpu_sequencer

  /////////
  // VRF //
  /////////

  localparam int unsigned CWWidth = ELEN + 7;

  // Write ports
  vrf_addr_t [NrWritePorts-1:0] vrf_waddr, vrf_waddr_buf;
  vrf_data_t [NrWritePorts-1:0] vrf_wdata, vrf_wdata_buf;
  logic      [NrWritePorts-1:0] vrf_we;
  vrf_be_t   [NrWritePorts-1:0] vrf_wbe, vrf_wbe_buf;
  logic      [NrWritePorts-1:0] vrf_wvalid;
`ifdef VENTAGLIO
  logic      [NrWritePorts-1:0] vrf_vtl_redirect_write;
`endif
  // Read ports
  vrf_addr_t [NrReadPorts-1:0]  vrf_raddr;
  logic      [NrReadPorts-1:0]  vrf_re;
  logic      [NrReadPorts-1:0][N_FU*CWWidth-1:0] vrf_rdata_ecc;
  vrf_data_t [NrReadPorts-1:0]  vrf_rdata;
  logic      [NrReadPorts-1:0]  vrf_rvalid;
`ifdef VENTAGLIO
  logic      [NrReadPorts-1:0]  vrf_vtl_redirect_read;

  // Per-vreg "writer in flight" — sourced from controller, consumed by Ventaglio
  // for prefetch gating. Combinational from controller's write_table_q.valid.
  logic      [NRVREG-1:0]       vreg_write_pending;

  // VTL-VRF forwarding path
  vrf_addr_t                    vrf_vtl_waddr;
  vrf_data_t                    vrf_vtl_wdata;
  logic                         vrf_vtl_we;
  vrf_be_t                      vrf_vtl_wbe;
  logic                         vrf_vtl_wvalid;
  logic                         vrf_vtl_wscatter_en;
  // Read ports
  vrf_addr_t                    vrf_vtl_raddr;
  logic                         vrf_vtl_re;
  vrf_data_t                    vrf_vtl_rdata;
  logic                         vrf_vtl_rvalid;
  logic                         vrf_vtl_rgather_en;
`endif

  // Encoded write codewords sent to VRF (VFU/VSLDU via encoder; VLSU via decode-merge-encode)
  logic [NrWritePorts-1:0][N_FU*CWWidth-1:0] vrf_wdata_ecc;

  // Intermediate wires for VLSU VRF write-port byte-merge
  logic [N_FU*CWWidth-1:0] vlsu_wdata_ecc_raw; // raw encoded codewords from VLSU
  logic [N_FU*ELEN-1:0]    vlsu_wdata_dec;      // decoded 32-bit per cut

  // Per-port, per-cut ECC decoder error signals aggregated onto module outputs
  logic [NrReadPorts-1:0][N_FU-1:0] dec_sec_err, dec_ded_err;
  logic vrf_sec_err_raw, vrf_ded_err_raw;
  // VLSU errors not tied to a VRF read-port slot: load response and write-path decode
  logic vlsu_ld_sec_err, vlsu_ld_ded_err;
  logic vlsu_wr_sec_err, vlsu_wr_ded_err;
  assign vrf_single_error_o = vrf_sec_err_raw | (|dec_sec_err) | vlsu_ld_sec_err | vlsu_wr_sec_err;
  assign vrf_multi_error_o  = vrf_ded_err_raw | (|dec_ded_err) | vlsu_ld_ded_err | vlsu_wr_ded_err;

  spatz_vrf_ecc #(
    .NrReadPorts (NrReadPorts ),
    .NrWritePorts(NrWritePorts),
    .FpuBufDepth (FpuBufDepth )
  ) i_vrf (
    .clk_i           (clk_i          ),
    .rst_ni          (rst_ni         ),
    .testmode_i      (testmode_i     ),
    // Write Ports
    .waddr_i         (vrf_waddr_buf  ),
    .wdata_i         (vrf_wdata_ecc  ),
    .we_i            (vrf_we         ),
    .wbe_i           (vrf_wbe_buf    ),
    .wvalid_o        (vrf_wvalid     ),
  `ifdef BUF_FPU
    .fpu_buf_usage_i (vfu_buf_usage  ),
  `endif
    // Read Ports
    .raddr_i         (vrf_raddr     ),
    .re_i            (vrf_re        ),
    .rdata_o         (vrf_rdata_ecc ),
    .rvalid_o        (vrf_rvalid    ),
    // ECC outputs (decoders in spatz.sv collect errors; VRF drives raw placeholder)
    .single_error_o  (vrf_sec_err_raw),
    .multi_error_o   (vrf_ded_err_raw)
`ifdef VENTAGLIO
    ,
    .vtl_redirect_write_i (vrf_vtl_redirect_write),
    .vtl_redirect_read_i  (vrf_vtl_redirect_read ),
    // master ports to VTL (write side)
    .waddr_o        (vrf_vtl_waddr),
    .wdata_o        (vrf_vtl_wdata),
    .we_o           (vrf_vtl_we),
    .wbe_o          (vrf_vtl_wbe),
    .wvalid_i       (vrf_vtl_wvalid),
    .wscatter_en_o  (vrf_vtl_wscatter_en),
    // master ports to VTL (read side)
    .raddr_o        (vrf_vtl_raddr),
    .re_o           (vrf_vtl_re),
    .rdata_i        (vrf_vtl_rdata),
    .rvalid_i       (vrf_vtl_rvalid),
    .rgather_en_o   (vrf_vtl_rgather_en)
`endif
  );

  ////////////////
  // Controller //
  ////////////////

  // Scoreboard read enable and write enable input signals
  logic      [NrReadPorts-1:0]              sb_re;
  logic      [NrWritePorts-1:0]             sb_we, sb_we_buf;
  spatz_id_t [NrReadPorts+NrWritePorts-1:0] sb_id, sb_buf_id;

  spatz_controller #(
    .NrVregfilePorts  (NrReadPorts+NrWritePorts),
    .NrWritePorts     (NrWritePorts            ),
    .RegisterRsp      (RegisterRsp             ),
    .spatz_issue_req_t(spatz_issue_req_t       ),
    .spatz_issue_rsp_t(spatz_issue_rsp_t       ),
    .spatz_rsp_t      (spatz_rsp_t             )
  ) i_controller (
    .controller_correctable_fault_o   (controller_correctable_error_o  ),
    .controller_uncorrectable_fault_o (controller_uncorrectable_error_o),
    .clk_i            (clk_i           ),
    .rst_ni           (rst_ni          ),
    // X-intf
    .issue_valid_i    (issue_valid     ),
    .issue_ready_o    (issue_ready     ),
    .issue_req_i      (issue_req       ),
    .issue_rsp_o      (issue_rsp       ),
    .rsp_valid_o      (resp_valid      ),
    .rsp_ready_i      (resp_ready      ),
    .rsp_o            (resp            ),
    // FPU side channel
    .fpu_rnd_mode_i   (fpu_rnd_mode_i  ),
    .fpu_fmt_mode_i   (fpu_fmt_mode_i  ),
    // Spatz request
    .spatz_req_valid_o(spatz_req_valid ),
    .spatz_req_o      (spatz_req       ),
    // VFU
    .vfu_req_ready_i  (vfu_req_ready       ),
    .vfu_rsp_valid_i  (vfu_rsp_buf_valid   ),
    .vfu_rsp_ready_o  (vfu_rsp_ready       ),
    .vfu_rsp_i        (vfu_rsp_buf         ),
    // VLSU
    .vlsu_req_ready_i (vlsu_req_ready      ),
    .vlsu_rsp_valid_i (vlsu_rsp_buf_valid  ),
    .vlsu_rsp_i       (vlsu_rsp_buf        ),
    // VLSD
    .vsldu_req_ready_i(vsldu_req_ready ),
    .vsldu_rsp_valid_i(vsldu_rsp_valid ),
    .vsldu_rsp_i      (vsldu_rsp       ),
`ifdef VENTAGLIO
    // VTL (Ventaglio): separate admit/retire path
    .vtl_req_ready_i  (vtl_req_ready   ),
    .vtl_rsp_valid_i  (vtl_rsp_valid   ),
    .vtl_rsp_i        (vtl_rsp         ),
`endif
    // Scoreboard check
    .sb_id_i          (sb_buf_id         ),
    .sb_wrote_result_i(vrf_wvalid        ),
    .sb_enable_i      ({sb_we_buf, sb_re}),
    .sb_enable_o      ({vrf_we, vrf_re}  )
`ifdef VENTAGLIO
    ,
    .sb_vtl_redirect_read_o  (vrf_vtl_redirect_read ),
    .sb_vtl_redirect_write_o (vrf_vtl_redirect_write),
    // Per-vreg "writer in flight" feed to Ventaglio's prefetch trigger.
    .vreg_write_pending_o    (vreg_write_pending    )
`endif
  );

  /////////
  // BUF //
  /////////

logic vfu_buf_fault; // correctable fault of the VFU result buffer

`ifdef BUF_FPU
  // Buffering of FPU writes to VRF to hide the conflicts
  // This feature allows to not stall the FPU and achieve high FPU utilizations
  logic vfu_buf_en, vfu_buf_push, vfu_buf_pop, vrf_vfu_wvalid, vfu_buf_full, vfu_buf_empty;

  // If cannot write to VRF for a valid VFU result, enable the buffer
  assign vfu_buf_en =  sb_we[VFU_VD_WD] && (!vrf_wvalid[VFU_VD_WD] || (vrf_wvalid[VFU_VD_WD] && !vfu_buf_empty));
  assign vfu_buf_push = vfu_buf_en && !vfu_buf_full;
  assign vfu_buf_pop = vrf_wvalid[VFU_VD_WD] && !vfu_buf_empty;

  // Ack 1'b1 to the VFU as long as the buffer is not full
  assign vrf_vfu_wvalid = sb_we[VFU_VD_WD] && !vfu_buf_full;

  // rel_fifo (redundancy_cells) has no dtype parameter -- only a plain DataWidth --
  // so pack/unpack vfu_buf_t to flat bits at this boundary. data_i is already a
  // concatenation (flat bits), so only data_o needs an explicit cast back.
  // rel_fifo's backing memory is a single, unreplicated copy and none of this
  // concatenation carries ECC yet (vrf_wdata here is pre-ECC, encoded later
  // per-cut downstream) -- encode the whole word -> rel_fifo -> decode.
  localparam int unsigned VfuBufWidth     = $bits(vfu_buf_t);
  localparam int unsigned VfuBufProtWidth = hsiao_ecc_pkg::min_ecc(VfuBufWidth);
  localparam int unsigned VfuBufEccWidth  = VfuBufWidth + VfuBufProtWidth;

  logic [VfuBufWidth-1:0]     vfu_buf_data_bits;
  logic [VfuBufEccWidth-1:0]  vfu_buf_d_ecc, vfu_buf_q_ecc;
  logic [VfuBufProtWidth-1:0] vfu_buf_dec_syndrome;
  logic [1:0]                 vfu_buf_dec_err;
  logic                       vfu_buf_ecc_sec_err, vfu_buf_ecc_ded_err;
  assign vfu_buf_data = vfu_buf_t'(vfu_buf_data_bits);
  assign vfu_buf_ecc_sec_err = vfu_buf_pop & vfu_buf_dec_err[0];
  assign vfu_buf_ecc_ded_err = vfu_buf_pop & vfu_buf_dec_err[1];

  hsiao_ecc_enc #(
    .DataWidth(VfuBufWidth),
    .ProtWidth(VfuBufProtWidth)
  ) i_vfu_buf_ecc_enc (
    .in ({vrf_wdata[VFU_VD_WD],
          vrf_waddr[VFU_VD_WD],
          vrf_wbe  [VFU_VD_WD],
          sb_id [SB_VFU_VD_WD],
          vfu_rsp,
          vfu_rsp_valid}),
    .out(vfu_buf_d_ecc)
  );

  rel_fifo #(
    .FallThrough (1'b0           ),
    .DataWidth   (VfuBufEccWidth ),
    .Depth       (FpuBufDepth    )
  ) i_vfu_buf (
    .clk_i      (clk_i                   ),
    .rst_ni     (rst_ni                  ),
    .flush_i    (1'b0                    ),
    .testmode_i (1'b0                    ),
    .full_o     (vfu_buf_full            ),
    .empty_o    (vfu_buf_empty           ),
    .usage_o    (vfu_buf_usage           ),
    .data_i     (vfu_buf_d_ecc           ),
    .push_i     (vfu_buf_push            ),
    .data_o     (vfu_buf_q_ecc           ),
    .pop_i      (vfu_buf_pop             ),
    .fault_o    (vfu_buf_fault           )
  );

  hsiao_ecc_dec #(
    .DataWidth(VfuBufWidth),
    .ProtWidth(VfuBufProtWidth)
  ) i_vfu_buf_ecc_dec (
    .in        (vfu_buf_q_ecc       ),
    .out       (vfu_buf_data_bits   ),
    .syndrome_o(vfu_buf_dec_syndrome),
    .err_o     (vfu_buf_dec_err     )
  );

`ifdef DOUBLE_BW
  // Buffering of VLSU1 when conflicting with VLSU0
  logic vlsu_buf_en, vlsu_buf_push, vlsu_buf_pop, vrf_vlsu_wvalid, vlsu_buf_full, vlsu_buf_empty;

  // Raw ECC codewords straight from spatz_doublebw_vlsu.sv (it encodes
  // internally, mirroring spatz_vlsu.sv), indexed [intf]. Interface 0 is
  // unbuffered and feeds vrf_wdata_ecc[VLSU_VD_WD0] directly; interface 1
  // is what gets buffered here when it loses write-bank arbitration.
  logic [1:0][N_FU*(ELEN+7)-1:0] vlsu_doublebw_wdata_ecc_raw;
  // Interface 1's ECC-width write data actually driven to the VRF this
  // cycle: either the live output (buffer empty) or the buffered codeword.
  logic [N_FU*(ELEN+7)-1:0] vlsu_wd1_wdata_ecc;

  assign vlsu_buf_en =  sb_we[VLSU_VD_WD1] && (!vrf_wvalid[VLSU_VD_WD1] || (vrf_wvalid[VLSU_VD_WD1] && !vlsu_buf_empty));
  assign vlsu_buf_push = vlsu_buf_en && !vlsu_buf_full;
  assign vlsu_buf_pop = vrf_wvalid[VLSU_VD_WD1] && !vlsu_buf_empty;
  assign vrf_vlsu_wvalid = sb_we[VLSU_VD_WD1] && !vlsu_buf_full;

  // rel_fifo (redundancy_cells) has no dtype parameter -- only a plain DataWidth --
  // so pack/unpack vlsu_buf_t to flat bits at this boundary. data_i is already a
  // concatenation (flat bits), so only data_o needs an explicit cast back.
  // rel_fifo's backing memory is a single, unreplicated copy. The
  // vlsu_doublebw_wdata_ecc_raw[1] field already carries its own ECC codeword,
  // but the rest of the concatenation doesn't -- encode the whole word as one
  // -> rel_fifo -> decode, same as i_vfu_buf above.
  localparam int unsigned VlsuBufWidth     = $bits(vlsu_buf_t);
  localparam int unsigned VlsuBufProtWidth = hsiao_ecc_pkg::min_ecc(VlsuBufWidth);
  localparam int unsigned VlsuBufEccWidth  = VlsuBufWidth + VlsuBufProtWidth;

  logic [VlsuBufWidth-1:0]     vlsu_buf_data_bits;
  logic [VlsuBufEccWidth-1:0]  vlsu_buf_d_ecc, vlsu_buf_q_ecc;
  logic [VlsuBufProtWidth-1:0] vlsu_buf_dec_syndrome;
  logic [1:0]                  vlsu_buf_dec_err;
  logic                        vlsu_buf_ecc_sec_err, vlsu_buf_ecc_ded_err;
  assign vlsu_buf_data = vlsu_buf_t'(vlsu_buf_data_bits);
  assign vlsu_buf_ecc_sec_err = vlsu_buf_pop & vlsu_buf_dec_err[0];
  assign vlsu_buf_ecc_ded_err = vlsu_buf_pop & vlsu_buf_dec_err[1];
  logic vlsu_buf_fault; // correctable fault

  hsiao_ecc_enc #(
    .DataWidth(VlsuBufWidth),
    .ProtWidth(VlsuBufProtWidth)
  ) i_vlsu_buf_ecc_enc (
    .in ({vlsu_doublebw_wdata_ecc_raw[1],
          vrf_waddr[VLSU_VD_WD1],
          vrf_wbe  [VLSU_VD_WD1],
          sb_id [SB_VLSU_VD_WD1],
          vlsu_rsp,
          vlsu_rsp_valid}),
    .out(vlsu_buf_d_ecc)
  );

  rel_fifo #(
    .FallThrough (1'b0            ),
    .DataWidth   (VlsuBufEccWidth ),
    .Depth       (VlsuBufDepth    )
  ) i_vlsu_buf (
    .clk_i      (clk_i                    ),
    .rst_ni     (rst_ni                   ),
    .flush_i    (1'b0                     ),
    .testmode_i (1'b0                     ),
    .full_o     (vlsu_buf_full            ),
    .empty_o    (vlsu_buf_empty           ),
    .usage_o    (vlsu_buf_usage           ),
    .data_i     (vlsu_buf_d_ecc           ),
    .push_i     (vlsu_buf_push            ),
    .data_o     (vlsu_buf_q_ecc           ),
    .pop_i      (vlsu_buf_pop             ),
    .fault_o    (vlsu_buf_fault           ) // correctable fault
  );

  hsiao_ecc_dec #(
    .DataWidth(VlsuBufWidth),
    .ProtWidth(VlsuBufProtWidth)
  ) i_vlsu_buf_ecc_dec (
    .in        (vlsu_buf_q_ecc       ),
    .out       (vlsu_buf_data_bits   ),
    .syndrome_o(vlsu_buf_dec_syndrome),
    .err_o     (vlsu_buf_dec_err     )
  );

  // VLSU (doublebw) writes ECC codewords directly to the VRF, bypassing the
  // shared plain-width vrf_wdata_buf/gen_vfu_vrf_wdata_encoder path used by
  // VFU/VSLDU -- interface 0 has no buffering stage, interface 1 is either
  // its live output or the buffered codeword (set in the always_comb below).
  assign vrf_wdata_ecc[VLSU_VD_WD0] = vlsu_doublebw_wdata_ecc_raw[0];
  assign vrf_wdata_ecc[VLSU_VD_WD1] = vlsu_wd1_wdata_ecc;
`endif
`else
  assign vfu_buf_fault = 1'b0;
  assign vfu_buf_ecc_sec_err = 1'b0;
  assign vfu_buf_ecc_ded_err = 1'b0;
`endif

  always_comb begin
    // Default assignments
    sb_we_buf = sb_we;
    vrf_wdata_buf = vrf_wdata;
    vrf_waddr_buf = vrf_waddr;
    vrf_wbe_buf = vrf_wbe;
    sb_buf_id = sb_id;
    // Responses
    vfu_rsp_buf = vfu_rsp;
    vfu_rsp_buf_valid = vfu_rsp_valid;
    vlsu_rsp_buf = vlsu_rsp;
    vlsu_rsp_buf_valid = vlsu_rsp_valid;
`ifdef DOUBLE_BW
    // Live (unbuffered) interface-1 codeword by default; overridden below
    // when the buffer holds an older, not-yet-retired write.
    vlsu_wd1_wdata_ecc = vlsu_doublebw_wdata_ecc_raw[1];
`endif

    // If the buffering feature is used for the FPU or VLSU,
    // Use the metadata to commit the data to the VRF
`ifdef BUF_FPU
    if (!vfu_buf_empty) begin
      sb_we_buf    [VFU_VD_WD] = 1'b1;
      vrf_wdata_buf[VFU_VD_WD] = vfu_buf_data.wdata;
      vrf_waddr_buf[VFU_VD_WD] = vfu_buf_data.waddr;
      vrf_wbe_buf  [VFU_VD_WD] = vfu_buf_data.wbe;
      sb_buf_id    [SB_VFU_VD_WD] = vfu_buf_data.wid;
      vfu_rsp_buf = vfu_buf_data.rsp;
      vfu_rsp_buf_valid = vfu_buf_data.rsp_valid & vrf_wvalid[VFU_VD_WD];
    end else begin
      // If the buffer is being enabled in this cycle, don't send the response now
      if (vfu_buf_en) begin
        vfu_rsp_buf_valid = 1'b0;
      end
    end

`ifdef DOUBLE_BW
    // VLSU1 buffering
    // Check if interface 1 response is being buffered, if so do not send response now
    if (vlsu_rsp_valid && (vlsu_rsp.intf_id == 1'b1) && vlsu_buf_push)
      vlsu_rsp_buf_valid = 1'b0;

    if (!vlsu_buf_empty) begin
      sb_we_buf    [VLSU_VD_WD1] = 1'b1;
      vlsu_wd1_wdata_ecc         = vlsu_buf_data.wdata;
      vrf_waddr_buf[VLSU_VD_WD1] = vlsu_buf_data.waddr;
      vrf_wbe_buf  [VLSU_VD_WD1] = vlsu_buf_data.wbe;
      sb_buf_id    [SB_VLSU_VD_WD1] = vlsu_buf_data.wid;
      if (vlsu_buf_data.rsp_valid) begin
        vlsu_rsp_buf = vlsu_buf_data.rsp;
        vlsu_rsp_buf_valid = vrf_wvalid[VLSU_VD_WD1];
      end
    end else begin
      // If the buffer is being enabled in this cycle, don't send the response now
      if (vlsu_buf_en) begin
        vlsu_rsp_buf_valid = 1'b0;
      end
    end
`endif
`endif
  end // always_comb

  /////////
  // VFU //
  /////////

`ifdef VENTAGLIO
  logic vfu_vtl_req_ready;
`endif
  // ECC decoders for VFU read ports
  for (genvar vfu_rd_cut = 0; vfu_rd_cut < N_FU; vfu_rd_cut++) begin : gen_vfu_vrf_rd_data_decoder
    hsiao_ecc_dec #(.DataWidth(ELEN), .ProtWidth(7)) vfu_vd_rd_ecc_dec (
      .in        (vrf_rdata_ecc[VFU_VD_RD][(ELEN+7)*vfu_rd_cut +: (ELEN+7)]),
      .out       (vrf_rdata[VFU_VD_RD][ELEN*vfu_rd_cut +: ELEN]),
      .syndrome_o(),
      .err_o     ({dec_ded_err[VFU_VD_RD][vfu_rd_cut], dec_sec_err[VFU_VD_RD][vfu_rd_cut]})
    );
    hsiao_ecc_dec #(.DataWidth(ELEN), .ProtWidth(7)) vfu_vs1_rd_ecc_dec (
      .in        (vrf_rdata_ecc[VFU_VS1_RD][(ELEN+7)*vfu_rd_cut +: (ELEN+7)]),
      .out       (vrf_rdata[VFU_VS1_RD][ELEN*vfu_rd_cut +: ELEN]),
      .syndrome_o(),
      .err_o     ({dec_ded_err[VFU_VS1_RD][vfu_rd_cut], dec_sec_err[VFU_VS1_RD][vfu_rd_cut]})
    );
    hsiao_ecc_dec #(.DataWidth(ELEN), .ProtWidth(7)) vfu_vs2_rd_ecc_dec (
      .in        (vrf_rdata_ecc[VFU_VS2_RD][(ELEN+7)*vfu_rd_cut +: (ELEN+7)]),
      .out       (vrf_rdata[VFU_VS2_RD][ELEN*vfu_rd_cut +: ELEN]),
      .syndrome_o(),
      .err_o     ({dec_ded_err[VFU_VS2_RD][vfu_rd_cut], dec_sec_err[VFU_VS2_RD][vfu_rd_cut]})
    );
  end : gen_vfu_vrf_rd_data_decoder

  // ECC encoder for VFU write port (encodes post-buffer data)
  for (genvar vfu_wr_cut = 0; vfu_wr_cut < N_FU; vfu_wr_cut++) begin : gen_vfu_vrf_wdata_encoder
    hsiao_ecc_enc #(.DataWidth(ELEN), .ProtWidth(7)) vfu_vd_wr_ecc_enc (
      .in  (vrf_wdata_buf[VFU_VD_WD][ELEN*vfu_wr_cut +: ELEN]),
      .out (vrf_wdata_ecc [VFU_VD_WD][(ELEN+7)*vfu_wr_cut +: (ELEN+7)])
    );
  end : gen_vfu_vrf_wdata_encoder

logic vfu_correctable_error_internal;
logic vfu_uncorrectable_error_internal;
  spatz_vfu #(
    .FPUImplementation(FPUImplementation)
  ) i_vfu (
    .clk_i            (clk_i                                                   ),
    .rst_ni           (rst_ni                                                  ),
    .hart_id_i        (hart_id_i                                               ),
    // Request
    .spatz_req_i         (spatz_req                                            ),
    .spatz_req_valid_i   (spatz_req_valid                                      ),
    .spatz_req_ready_o   (vfu_req_ready                                        ),
`ifdef VENTAGLIO
    .vfu_vtl_req_ready_o (vfu_vtl_req_ready                                    ),
`endif
    // Response
    .vfu_rsp_valid_o  (vfu_rsp_valid                                           ),
    .vfu_rsp_ready_i  (vfu_rsp_ready                                           ),
    .vfu_rsp_o        (vfu_rsp                                                 ),
    // VRF
    .vrf_waddr_o      (vrf_waddr[VFU_VD_WD]                                    ),
    .vrf_wdata_o      (vrf_wdata[VFU_VD_WD]                                    ),
    .vrf_we_o         (sb_we[VFU_VD_WD]                                        ),
    .vrf_wbe_o        (vrf_wbe[VFU_VD_WD]                                      ),
`ifdef BUF_FPU
    .vrf_wvalid_i     (vrf_vfu_wvalid                                          ),
`else
    .vrf_wvalid_i     (vrf_wvalid[VFU_VD_WD]                                   ),
`endif
    .vrf_raddr_o      (vrf_raddr[VFU_VD_RD:VFU_VS2_RD]                         ),
    .vrf_re_o         (sb_re[VFU_VD_RD:VFU_VS2_RD]                             ),
    .vrf_rdata_i      (vrf_rdata[VFU_VD_RD:VFU_VS2_RD]                         ),
    .vrf_rvalid_i     (vrf_rvalid[VFU_VD_RD:VFU_VS2_RD]                        ),
    .vrf_id_o         ({sb_id[SB_VFU_VD_WD], sb_id[SB_VFU_VD_RD:SB_VFU_VS2_RD]}),
    // FPU side-channel
    .fpu_status_o     (fpu_status_o                                            ),
    .vfu_correctable_fault_o      (vfu_correctable_error_internal              ),
    .vfu_uncorrectable_fault_o    (vfu_uncorrectable_error_internal            )
  );

  //////////
  // VLSU //
  //////////
 logic vlsu_correctable_error_internal;
 logic vlsu_uncorrectable_error_internal;
`ifdef DOUBLE_BW
  spatz_doublebw_vlsu #(
    .NrMemPorts      (NrMemPorts      ),
    .spatz_mem_req_t (spatz_mem_req_t ),
    .spatz_mem_rsp_t (spatz_mem_rsp_t ),
    .TCDMAddrWidth   (TCDMAddrWidth   )
  ) i_vlsu (
    .clk_i                   (clk_i                                                ),
    .rst_ni                  (rst_ni                                               ),
    // Request
    .spatz_req_i             (spatz_req                                            ),
    .spatz_req_valid_i       (spatz_req_valid                                      ),
    .spatz_req_ready_o       (vlsu_req_ready                                       ),
    // Response
    .vlsu_rsp_valid_o        (vlsu_rsp_valid                                       ),
    .vlsu_rsp_o              (vlsu_rsp                                             ),
    .vlsu_buf_full_i         (vlsu_buf_full                                        ),
    .vlsu_buf_empty_i        (vlsu_buf_empty                                       ),
    // VRF
    .vrf_wvalid_i            ({vrf_vlsu_wvalid, vrf_wvalid[VLSU_VD_WD0]}           ),
    .vrf_waddr_o             (vrf_waddr[VLSU_VD_WD1:VLSU_VD_WD0]                   ),
    .vrf_wdata_ecc_o         (vlsu_doublebw_wdata_ecc_raw                          ),
    .vrf_we_o                (sb_we[VLSU_VD_WD1:VLSU_VD_WD0]                       ),
    .vrf_wbe_o               (vrf_wbe[VLSU_VD_WD1:VLSU_VD_WD0]                     ),
    // Read from VRF
    .vrf_raddr_o             (vrf_raddr[VLSU_VS2_RD1:VLSU_VD_RD0]                  ),
    .vrf_re_o                (sb_re[VLSU_VS2_RD1:VLSU_VD_RD0]                      ),
    .vrf_rdata_ecc           (vrf_rdata_ecc[VLSU_VS2_RD1:VLSU_VD_RD0]              ),
    .vrf_rvalid_i            (vrf_rvalid[VLSU_VS2_RD1:VLSU_VD_RD0]                 ),
    .vrf_id_o                ({sb_id[SB_VLSU_VD_WD1], sb_id[SB_VLSU_VS2_RD1], sb_id[SB_VLSU_VD_RD1],   // VLSU Interface-1
                               sb_id[SB_VLSU_VD_WD0], sb_id[SB_VLSU_VS2_RD0], sb_id[SB_VLSU_VD_RD0]}), // VLSU Interface-0
    // Interface Memory
    .spatz_mem_req_o         (spatz_mem_req_o                                      ),
    .spatz_mem_req_valid_o   (spatz_mem_req_valid_o                                ),
    .spatz_mem_req_ready_i   (spatz_mem_req_ready_i                                ),
    .spatz_mem_rsp_i         (spatz_mem_rsp_i                                      ),
    .spatz_mem_rsp_valid_i   (spatz_mem_rsp_valid_i                                ),
    .spatz_mem_finished_o    (spatz_mem_finished                                   ),
    .spatz_mem_str_finished_o(spatz_mem_str_finished                               ),
    .vlsu_correctable_error_o (vlsu_correctable_error_internal                     ),
    .vlsu_uncorrectable_error_o (vlsu_uncorrectable_error_internal                 )
  );
`else
  spatz_vlsu #(
    .NrMemPorts      (NrMemPorts      ),
    .spatz_mem_req_t (spatz_mem_req_t ),
    .spatz_mem_rsp_t (spatz_mem_rsp_t )
  ) i_vlsu (
    .clk_i                   (clk_i                                                ),
    .rst_ni                  (rst_ni                                               ),
    // Request
    .spatz_req_i             (spatz_req                                            ),
    .spatz_req_valid_i       (spatz_req_valid                                      ),
    .spatz_req_ready_o       (vlsu_req_ready                                       ),
    // Response
    .vlsu_rsp_valid_o        (vlsu_rsp_valid                                       ),
    .vlsu_rsp_o              (vlsu_rsp                                             ),
    // VRF
    .vrf_waddr_o             (vrf_waddr[VLSU_VD_WD]                                         ),
    .vrf_wdata_ecc_o         (vlsu_wdata_ecc_raw                                            ),
    .vrf_we_o                (sb_we[VLSU_VD_WD]                                             ),
    .vrf_wbe_o               (vrf_wbe[VLSU_VD_WD]                                           ),
    .vrf_wvalid_i            (vrf_wvalid[VLSU_VD_WD]                                        ),
    .vrf_raddr_o             ({vrf_raddr[VLSU_VS2_RD],      vrf_raddr[VLSU_VD_RD]    }      ),
    .vrf_re_o                ({sb_re[VLSU_VS2_RD],          sb_re[VLSU_VD_RD]        }      ),
    .vrf_rdata_ecc           ({vrf_rdata_ecc[VLSU_VS2_RD],  vrf_rdata_ecc[VLSU_VD_RD]}      ),
    .vrf_rvalid_i            ({vrf_rvalid[VLSU_VS2_RD],     vrf_rvalid[VLSU_VD_RD]   }      ),
    .vrf_id_o                ({sb_id[SB_VLSU_VD_WD], sb_id[VLSU_VS2_RD], sb_id[VLSU_VD_RD]}),
    // Interface Memory
    .spatz_mem_req_o         (spatz_mem_req_o                                      ),
    .spatz_mem_req_valid_o   (spatz_mem_req_valid_o                                ),
    .spatz_mem_req_ready_i   (spatz_mem_req_ready_i                                ),
    .spatz_mem_rsp_i         (spatz_mem_rsp_i                                      ),
    .spatz_mem_rsp_valid_i   (spatz_mem_rsp_valid_i                                ),
    .spatz_mem_finished_o    (spatz_mem_finished                                   ),
    .spatz_mem_str_finished_o(spatz_mem_str_finished                               ),
    .vlsu_vs2_sec_err_o      (dec_sec_err[VLSU_VS2_RD]                             ),
    .vlsu_vs2_ded_err_o      (dec_ded_err[VLSU_VS2_RD]                             ),
    .vlsu_ld_sec_err_o       (vlsu_ld_sec_err                                      ),
    .vlsu_ld_ded_err_o       (vlsu_ld_ded_err                                      )
  );
`endif

logic [1:0] vlsu_prev_tmr_fault;
assign vlsu_correctable_error_o = vlsu_correctable_error_internal | vlsu_buf_fault
                                  | vlsu_buf_ecc_sec_err | (|vlsu_prev_tmr_fault);
assign vlsu_uncorrectable_error_o = vlsu_uncorrectable_error_internal | vlsu_buf_ecc_ded_err;
assign vfu_correctable_error_o = vfu_correctable_error_internal | vfu_buf_fault | vfu_buf_ecc_sec_err;
assign vfu_uncorrectable_error_o = vfu_uncorrectable_error_internal | vfu_buf_ecc_ded_err;

`ifdef DOUBLE_BW
  // tie off fault-monitor signals that are otherwise
  // completely undriven for DOUBLE_BW (the single-BW branch below assigns
  // these, but references single-BW-only enum members so cannot compile
  // under DOUBLE_BW).
  assign vlsu_ld_sec_err = 1'b0;
  assign vlsu_ld_ded_err = 1'b0;
  assign vlsu_wr_sec_err = 1'b0;
  assign vlsu_wr_ded_err = 1'b0;
  assign dec_sec_err[VLSU_VD_RD0]  = '0;
  assign dec_ded_err[VLSU_VD_RD0]  = '0;
  assign dec_sec_err[VLSU_VD_RD1]  = '0;
  assign dec_ded_err[VLSU_VD_RD1]  = '0;
  assign dec_sec_err[VLSU_VS2_RD0] = '0;
  assign dec_ded_err[VLSU_VS2_RD0] = '0;
  assign dec_sec_err[VLSU_VS2_RD1] = '0;
  assign dec_ded_err[VLSU_VS2_RD1] = '0;
  assign vrf_wdata[VLSU_VD_WD0]    = '0;
  assign vrf_wdata[VLSU_VD_WD1]    = '0;
  assign vlsu_prev_tmr_fault       = '0;
`else
  // VLSU read ports: raw ECC consumed directly inside VLSU; stub decoded data.
  // VS2_RD errors are now driven by VLSU outputs above; VD_RD is store-source only.
  assign dec_sec_err[VLSU_VD_RD]  = '0;
  assign dec_ded_err[VLSU_VD_RD]  = '0;
  assign vrf_rdata[VLSU_VS2_RD]   = '0;
  assign vrf_rdata[VLSU_VD_RD]    = '0;

  // Write-through register: accumulates per-byte results across consecutive partial VLSU writes
  // to the same VRF word so that successive narrow-element commits do not corrupt earlier bytes.
  logic [N_FU*ELEN-1:0] vlsu_prev_merged_d, vlsu_prev_merged_q;
  vrf_addr_t            vlsu_prev_waddr_d,  vlsu_prev_waddr_q;

  always_comb begin
    vlsu_prev_merged_d = vlsu_prev_merged_q; // hold unless a write occurs
    vlsu_prev_waddr_d  = vlsu_prev_waddr_q;
    if (vrf_we[VLSU_VD_WD]) begin
      vlsu_prev_waddr_d = vrf_waddr_buf[VLSU_VD_WD];
      if (vrf_waddr_buf[VLSU_VD_WD] != vlsu_prev_waddr_q)
        vlsu_prev_merged_d = '0; // new register word: clear accumulator
      for (int c = 0; c < N_FU; c++)
        for (int b = 0; b < ELENB; b++)
          if (vrf_wbe_buf[VLSU_VD_WD][ELENB*c + b])
            vlsu_prev_merged_d[ELEN*c + 8*b +: 8] = vlsu_wdata_dec[ELEN*c + 8*b +: 8];
    end
  end

  // TMR: vlsu_prev_merged_q / vlsu_prev_waddr_q hold the voted value, copies hold the state
  logic [N_FU*ELEN-1:0] vlsu_prev_merged_q_c [3];
  vrf_addr_t            vlsu_prev_waddr_q_c  [3];
  for (genvar t = 0; t < 3; t++) begin : gen_vlsu_prev_rep
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        vlsu_prev_merged_q_c[t] <= '0;
        vlsu_prev_waddr_q_c[t]  <= '0;
      end else begin
        vlsu_prev_merged_q_c[t] <= vlsu_prev_merged_d;
        vlsu_prev_waddr_q_c[t]  <= vlsu_prev_waddr_d;
      end
    end
  end
  bitwise_TMR_voter_fail #(.DataWidth($bits(vlsu_prev_merged_q)), .VoterType(1)) i_vlsu_prev_merged_voter (
    .a_i(vlsu_prev_merged_q_c[0]), .b_i(vlsu_prev_merged_q_c[1]), .c_i(vlsu_prev_merged_q_c[2]),
    .majority_o(vlsu_prev_merged_q), .fault_detected_o(vlsu_prev_tmr_fault[0]));
  bitwise_TMR_voter_fail #(.DataWidth($bits(vlsu_prev_waddr_q)), .VoterType(1)) i_vlsu_prev_waddr_voter (
    .a_i(vlsu_prev_waddr_q_c[0]), .b_i(vlsu_prev_waddr_q_c[1]), .c_i(vlsu_prev_waddr_q_c[2]),
    .majority_o(vlsu_prev_waddr_q), .fault_detected_o(vlsu_prev_tmr_fault[1]));

  // Per-cut: decode VLSU write codeword, merge with accumulated bytes, re-encode for VRF
  logic [N_FU-1:0] vlsu_wr_sec_err_vec, vlsu_wr_ded_err_vec;
  assign vlsu_wr_sec_err = |vlsu_wr_sec_err_vec;
  assign vlsu_wr_ded_err = |vlsu_wr_ded_err_vec;
  for (genvar vlsu_cut = 0; vlsu_cut < N_FU; vlsu_cut++) begin : gen_vlsu_vrf_ecc
    hsiao_ecc_dec #(.DataWidth(ELEN), .ProtWidth(7)) vlsu_vd_wr_ecc_dec (
      .in        (vlsu_wdata_ecc_raw[(ELEN+7)*vlsu_cut +: (ELEN+7)]),
      .out       (vlsu_wdata_dec[ELEN*vlsu_cut +: ELEN]),
      .syndrome_o(),
      .err_o     ({vlsu_wr_ded_err_vec[vlsu_cut], vlsu_wr_sec_err_vec[vlsu_cut]})
    );

    logic [ELEN-1:0] vlsu_merged_cut;
    for (genvar b = 0; b < ELENB; b++) begin : gen_vlsu_byte_merge
      // Gate the entire mux on vrf_we: when VLSU is not writing, feed the encoder a known
      // value (accumulated register) to prevent X from undriven inputs propagating through
      // the combinational ECC encoder and corrupting vrf_wdata_ecc[VLSU_VD_WD].
      assign vlsu_merged_cut[8*b +: 8] =
        !vrf_we[VLSU_VD_WD] ? vlsu_prev_merged_q[ELEN*vlsu_cut + 8*b +: 8] :
        vrf_wbe_buf[VLSU_VD_WD][ELENB*vlsu_cut + b] ?
          vlsu_wdata_dec[ELEN*vlsu_cut + 8*b +: 8] :
          ((vrf_waddr_buf[VLSU_VD_WD] == vlsu_prev_waddr_q) ?
           vlsu_prev_merged_q[ELEN*vlsu_cut + 8*b +: 8] : '0);
    end : gen_vlsu_byte_merge

    hsiao_ecc_enc #(.DataWidth(ELEN), .ProtWidth(7)) vlsu_vd_wr_ecc_enc (
      .in  (vlsu_merged_cut),
      .out (vrf_wdata_ecc[VLSU_VD_WD][(ELEN+7)*vlsu_cut +: (ELEN+7)])
    );
  end : gen_vlsu_vrf_ecc

  // Should be unreachable now that spatz_vlsu.sv performs its own RMW merge
  // (vlsu_rmw_needed/vlsu_ld_rmw_fsm) for any load whose first write to a
  // fresh word could otherwise leave bytes partially updated. Note the
  // invariant is PER-CUT, not whole-word: a short-vl operation legitimately
  // leaves many cuts entirely untouched (wbe=='0 for that cut), which is
  // safe since spatz_vrf_ecc.sv simply doesn't write an all-zero-wbe cut.
  // Only a cut with SOME-but-not-all bytes set indicates a coverage gap.
`ifndef SYNTHESIS
  logic vlsu_new_word_partial_cut;
  always_comb begin
    vlsu_new_word_partial_cut = 1'b0;
    for (int c = 0; c < N_FU; c++)
      if (vrf_wbe_buf[VLSU_VD_WD][c*ELENB +: ELENB] != '0 &&
          vrf_wbe_buf[VLSU_VD_WD][c*ELENB +: ELENB] != {ELENB{1'b1}})
        vlsu_new_word_partial_cut = 1'b1;
  end

  assert property (@(posedge clk_i) disable iff (!rst_ni)
    !(vrf_we[VLSU_VD_WD] && (vrf_waddr_buf[VLSU_VD_WD] != vlsu_prev_waddr_q) &&
      vlsu_new_word_partial_cut))
    else $error("VLSU first-write-to-new-word arrived with a partial-cut wbe — RMW coverage gap: waddr=%0d prev_waddr_q=%0d wbe=%0b",
                vrf_waddr_buf[VLSU_VD_WD], vlsu_prev_waddr_q, vrf_wbe_buf[VLSU_VD_WD]);
`endif
`endif

  /////////////////
  // VSLDU + VTL //
  /////////////////
  //
  // With Ventaglio compiled in (`ifdef VENTAGLIO), VSLDU and VTL share the
  // physical VRF write/read slot (VSLDU_VD_WD / VSLDU_VS2_RD) through a
  // priority mux (VTL wins). The two units have separate admit/retire
  // handshakes to the controller (vsldu_* and vtl_*).
  //
  // Without Ventaglio, only VSLDU exists; it wires directly to the slot
  // and the cluster is vanilla Spatz.

`ifdef VENTAGLIO
  // Per-unit master signals that feed the priority arbiter below.
  vrf_addr_t mst_vtl_waddr,  mst_vsldu_waddr;
  vrf_data_t mst_vtl_wdata,  mst_vsldu_wdata;
  logic      mst_vtl_we,     mst_vsldu_we;
  vrf_be_t   mst_vtl_wbe,    mst_vsldu_wbe;
  logic      mst_vtl_wvalid, mst_vsldu_wvalid;
  spatz_id_t mst_vtl_wid,    mst_vsldu_wid;

  vrf_addr_t mst_vtl_raddr,  mst_vsldu_raddr;
  logic      mst_vtl_re,     mst_vsldu_re;
  vrf_data_t mst_vtl_rdata,  mst_vsldu_rdata;
  logic      mst_vtl_rvalid, mst_vsldu_rvalid;
  spatz_id_t mst_vtl_rid,    mst_vsldu_rid;

  always_comb begin : proc_arbitrate_vtl_vsldu_write
    sb_we[VSLDU_VD_WD]     = 1'b0; // default disable
    vrf_waddr[VSLDU_VD_WD] = '0;
    vrf_wdata[VSLDU_VD_WD] = '0;
    vrf_wbe[VSLDU_VD_WD]   = '0;
    mst_vtl_wvalid         = '0;
    mst_vsldu_wvalid       = '0;
    sb_id[SB_VSLDU_VD_WD]  = '0;
    // VTL issues write requests with priority
    if (mst_vtl_we) begin
      vrf_waddr[VSLDU_VD_WD] = mst_vtl_waddr;
      vrf_wdata[VSLDU_VD_WD] = mst_vtl_wdata;
      sb_we[VSLDU_VD_WD]     = 1'b1;
      vrf_wbe[VSLDU_VD_WD]   = mst_vtl_wbe;
      mst_vtl_wvalid         = vrf_wvalid[VSLDU_VD_WD];
      sb_id[SB_VSLDU_VD_WD]  = mst_vtl_wid;
    end else if (mst_vsldu_we) begin
      vrf_waddr[VSLDU_VD_WD] = mst_vsldu_waddr;
      vrf_wdata[VSLDU_VD_WD] = mst_vsldu_wdata;
      sb_we[VSLDU_VD_WD]     = 1'b1;
      vrf_wbe[VSLDU_VD_WD]   = mst_vsldu_wbe;
      mst_vsldu_wvalid       = vrf_wvalid[VSLDU_VD_WD];
      sb_id[SB_VSLDU_VD_WD]  = mst_vsldu_wid;
    end
  end

  always_comb begin : proc_arbitrate_vtl_vsldu_read
    vrf_raddr[VSLDU_VS2_RD] = '0;
    sb_re[VSLDU_VS2_RD]     = 1'b0;
    mst_vtl_rdata           = '0;
    mst_vtl_rvalid          = '0;
    mst_vsldu_rdata         = '0;
    mst_vsldu_rvalid        = '0;
    sb_id[SB_VSLDU_VS2_RD]  = '0;
    if (mst_vtl_re) begin
      vrf_raddr[VSLDU_VS2_RD] = mst_vtl_raddr;
      sb_re[VSLDU_VS2_RD]     = 1'b1;
      mst_vtl_rdata           = vrf_rdata[VSLDU_VS2_RD];
      mst_vtl_rvalid          = vrf_rvalid[VSLDU_VS2_RD];
      sb_id[SB_VSLDU_VS2_RD]  = mst_vtl_rid;
    end else if (mst_vsldu_re) begin
      vrf_raddr[VSLDU_VS2_RD] = mst_vsldu_raddr;
      sb_re[VSLDU_VS2_RD]     = 1'b1;
      mst_vsldu_rdata         = vrf_rdata[VSLDU_VS2_RD];
      mst_vsldu_rvalid        = vrf_rvalid[VSLDU_VS2_RD];
      sb_id[SB_VSLDU_VS2_RD]  = mst_vsldu_rid;
    end
  end

  ventaglio #(
    .NarrowDataWidth  (VRFWordWidth ),
    .WideDataWidth    (VRFWordWidth * VENTAGLIO_WFACTOR)
  ) i_vtl (
    .clk_i            (clk_i             ),
    .rst_ni           (rst_ni            ),
    .testmode_i       (testmode_i        ),

    // Request
    .spatz_req_i          (spatz_req                                      ),
    .spatz_req_valid_i    (spatz_req_valid                                ),
    // VTL has its own admit handshake to the controller. Ventaglio drives
    // vtl_req_ready high when its spill is free to accept the next
    // use_vtl op (vventclr or vfx); the controller gates vtl_stall on it.
    .vtl_req_ready_o      (vtl_req_ready                                  ),
    // req_ready signal from VFU
    .spatz_vfu_req_ready_i(vfu_vtl_req_ready                              ),
    // Response — VTL retirement path, distinct from VSLDU.
    // Only fires for vventclr; vfxmacc/vfxmul retire via vfu_rsp.
    .vtl_rsp_valid_o  (vtl_rsp_valid                                  ),
    .vtl_rsp_o        (vtl_rsp                                        ),
    // from VFU
    .vfu_rsp_valid_i  (vfu_rsp_valid    ),
    .vfu_rsp_i        (vfu_rsp          ),

    // slave ports from VRF
    .waddr_i          (vrf_vtl_waddr     ),
    .wdata_i          (vrf_vtl_wdata     ),
    .we_i             (vrf_vtl_we        ),
    .wbe_i            (vrf_vtl_wbe       ),
    .wvalid_o         (vrf_vtl_wvalid    ),
    .wscatter_en_i    (vrf_vtl_wscatter_en),

    .raddr_i          (vrf_vtl_raddr     ),
    .re_i             (vrf_vtl_re        ),
    .rdata_o          (vrf_vtl_rdata     ),
    .rvalid_o         (vrf_vtl_rvalid    ),
    .rgather_en_i     (vrf_vtl_rgather_en),
    // master ports to VRF (routed through the arbiter above)
    .vrf_waddr_o      (mst_vtl_waddr       ),
    .vrf_wdata_o      (mst_vtl_wdata       ),
    .vrf_we_o         (mst_vtl_we          ),
    .vrf_wbe_o        (mst_vtl_wbe         ),
    .vrf_wvalid_i     (mst_vtl_wvalid      ),
    .vrf_raddr_o      (mst_vtl_raddr       ),
    .vrf_re_o         (mst_vtl_re          ),
    .vrf_rdata_i      (mst_vtl_rdata       ),
    .vrf_rvalid_i     (mst_vtl_rvalid      ),
    .vrf_id_o         ({mst_vtl_wid, mst_vtl_rid})
  );

`else // !VENTAGLIO — vanilla Spatz: VSLDU wires directly to its slot.

  ///////////
  // VSLDU //
  ///////////
  // ECC decoder for VSLDU read port
  for (genvar vsldu_cut = 0; vsldu_cut < N_FU; vsldu_cut++) begin : gen_vsldu_vrf_rd_data_decoder
    hsiao_ecc_dec #(.DataWidth(ELEN), .ProtWidth(7)) vsldu_vs2_rd_ecc_dec (
      .in        (vrf_rdata_ecc[VSLDU_VS2_RD][(ELEN+7)*vsldu_cut +: (ELEN+7)]),
      .out       (vrf_rdata[VSLDU_VS2_RD][ELEN*vsldu_cut +: ELEN]),
      .syndrome_o(),
      .err_o     ({dec_ded_err[VSLDU_VS2_RD][vsldu_cut], dec_sec_err[VSLDU_VS2_RD][vsldu_cut]})
    );
  end : gen_vsldu_vrf_rd_data_decoder

  // ECC encoder for VSLDU write port (encodes post-buffer data)
  for (genvar vsldu_wr_cut = 0; vsldu_wr_cut < N_FU; vsldu_wr_cut++) begin : gen_vsldu_vrf_wdata_encoder
    hsiao_ecc_enc #(.DataWidth(ELEN), .ProtWidth(7)) vsldu_vd_wr_ecc_enc (
      .in  (vrf_wdata_buf[VSLDU_VD_WD][ELEN*vsldu_wr_cut +: ELEN]),
      .out (vrf_wdata_ecc[VSLDU_VD_WD][(ELEN+7)*vsldu_wr_cut +: (ELEN+7)])
    );
  end : gen_vsldu_vrf_wdata_encoder

  spatz_vsldu i_vsldu (
    .clk_i            (clk_i                                          ),
    .rst_ni           (rst_ni                                         ),
    // Request
    .spatz_req_i      (spatz_req                                      ),
    .spatz_req_valid_i(spatz_req_valid                                ),
    .spatz_req_ready_o(vsldu_req_ready                                ),
    // Response
    .vsldu_rsp_valid_o(vsldu_rsp_valid                                ),
    .vsldu_rsp_o      (vsldu_rsp                                      ),
    // VRF (direct connection to the VSLDU slot)
    .vrf_waddr_o      (vrf_waddr[VSLDU_VD_WD]                         ),
    .vrf_wdata_o      (vrf_wdata[VSLDU_VD_WD]                         ),
    .vrf_we_o         (sb_we[VSLDU_VD_WD]                             ),
    .vrf_wbe_o        (vrf_wbe[VSLDU_VD_WD]                           ),
    .vrf_wvalid_i     (vrf_wvalid[VSLDU_VD_WD]                        ),
    .vrf_raddr_o      (vrf_raddr[VSLDU_VS2_RD]                        ),
    .vrf_re_o         (sb_re[VSLDU_VS2_RD]                            ),
    .vrf_rdata_i      (vrf_rdata[VSLDU_VS2_RD]                        ),
    .vrf_rvalid_i     (vrf_rvalid[VSLDU_VS2_RD]                       ),
    .vrf_id_o         ({sb_id[SB_VSLDU_VD_WD], sb_id[SB_VSLDU_VS2_RD]}),
    .vsldu_correctable_fault_o  (vsldu_correctable_error_o  ),
    .vsldu_uncorrectable_fault_o(vsldu_uncorrectable_error_o)
  );
`endif // VENTAGLIO

  ////////////////
  // Assertions //
  ////////////////

  if (spatz_pkg::N_IPU == 0)
    $error("[spatz] Each Spatz needs at least one IPU");

  if (spatz_pkg::N_FU != 2**$clog2(spatz_pkg::N_FU))
    $error("[spatz] The number of FUs needs to be a power of two");

  if (spatz_pkg::VLEN != 2**$clog2(spatz_pkg::VLEN))
    $error("[spatz] The vector length needs to be a power of two");

  if (spatz_pkg::ELEN*spatz_pkg::N_FU > spatz_pkg::VLEN)
    $error("[spatz] VLEN needs a min size of N_FU*%d.", spatz_pkg::ELEN);

  if (NrMemPorts == 0)
    $error("[spatz] Spatz requires at least one memory port.");

endmodule : spatz
