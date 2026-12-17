// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51
//
// Author: Chen Wu <chenwu@iis.ee.ethz.ch>
//
// The hardened (relaxi) AXI ports of the cluster towards the dora interconnect, so the
// interconnect needs no codec for the cluster.
//
// - In: the narrow subordinate port of the interconnect (ExtIdWidthIn) enters a rel_mgr_ingress.
//   rel_raw_axi_id_serialize maps its IDs onto the IdWidthIn of the narrow crossbar, as the
//   axi_id_serialize of dora's cluster_wrapper did. rel_raw_axi_cut is the external narrow cut of
//   spatz_cluster. rel_sbr_egress and rel_axi_sbr_codec hand the requests to the plain crossbar.
// - Out: the plain wide crossbar enters through rel_axi_mgr_codec and rel_mgr_ingress.
//   rel_raw_axi_cut is the external wide cut of spatz_cluster. rel_raw_axi_id_prepend widens the
//   IDs to ExtIdWidthOut, as the axi_iw_converter of the generated spatz_cluster_wrapper did, and
//   rel_sbr_egress drives the wide manager port of the interconnect.
// - Both cuts are bypassed unless RegisterExt, as the axi_cut they replace.
// - Inside, three domains with Hsiao(39,32) data words, as in rel_dora_top_interco. AW and AR are
//   decoded in full at the ingress and encoded again before the egress (no codeword fast path).
// - Only the dora configuration is supported. Faults are not reported yet: simulation prints
//   them as errors.

`include "axi/typedef.svh"
`include "rel_axi/typedef.svh"
`include "rel/tmr.svh"

module rel_spatz_cluster_axi #(
  parameter int unsigned AddrWidth       = 32,
  parameter int unsigned UserWidth       = 1,
  parameter int unsigned NarrowDataWidth = 32,
  parameter int unsigned WideDataWidth   = 256,
  // ID width of the interconnect's narrow subordinate port
  parameter int unsigned ExtIdWidthIn    = 7,
  // Outstanding transactions of that port, and per ID after the serializer
  parameter int unsigned ExtMaxTrans     = 4,
  // ID width of the narrow crossbar's input
  parameter int unsigned IdWidthIn       = 2,
  // ID width of the wide crossbar's output
  parameter int unsigned IdWidthOut      = 3,
  // ID width of the interconnect's wide manager port
  parameter int unsigned ExtIdWidthOut   = 5,
  // Register the external ports (the two cuts), as spatz_cluster's RegisterExt
  parameter bit          RegisterExt     = 1'b0,
  // Cycles between two scrubs of a TMR bank
  parameter int unsigned ScrubPeriod     = 64,
  // Plain channels of the narrow crossbar's input (IdWidthIn, NarrowDataWidth)
  parameter type         in_aw_chan_t    = logic,
  parameter type         in_w_chan_t     = logic,
  parameter type         in_b_chan_t     = logic,
  parameter type         in_ar_chan_t    = logic,
  parameter type         in_r_chan_t     = logic,
  parameter type         in_req_t        = logic,
  parameter type         in_rsp_t        = logic,
  // Plain channels of the wide crossbar's output (IdWidthOut, WideDataWidth)
  parameter type         out_aw_chan_t   = logic,
  parameter type         out_w_chan_t    = logic,
  parameter type         out_b_chan_t    = logic,
  parameter type         out_ar_chan_t   = logic,
  parameter type         out_r_chan_t    = logic,
  parameter type         out_req_t       = logic,
  parameter type         out_rsp_t       = logic,
  // Derived, do not override: codeword layouts of the four ports
  parameter rel_pkg::axi_layout_t ExtInLayout = rel_pkg::axi_layout(
      AddrWidth, ExtIdWidthIn, NarrowDataWidth, UserWidth),
  parameter rel_pkg::axi_layout_t InLayout = rel_pkg::axi_with_id(ExtInLayout, IdWidthIn),
  parameter rel_pkg::axi_layout_t OutLayout = rel_pkg::axi_layout(
      AddrWidth, IdWidthOut, WideDataWidth, UserWidth),
  parameter rel_pkg::axi_layout_t ExtOutLayout = rel_pkg::axi_with_id(OutLayout, ExtIdWidthOut),
  parameter type         rel_ext_in_req_t  = `REL_AXI_REQ_T(ExtInLayout),
  parameter type         rel_ext_in_rsp_t  = `REL_AXI_RESP_T(ExtInLayout),
  parameter type         rel_ext_out_req_t = `REL_AXI_REQ_T(ExtOutLayout),
  parameter type         rel_ext_out_rsp_t = `REL_AXI_RESP_T(ExtOutLayout)
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  // From the interconnect
  input  rel_ext_in_req_t  rel_in_req_i,
  output rel_ext_in_rsp_t  rel_in_rsp_o,
  // To the narrow crossbar
  output in_req_t          in_req_o,
  input  in_rsp_t          in_rsp_i,
  // From the wide crossbar
  input  out_req_t         out_req_i,
  output out_rsp_t         out_rsp_o,
  // To the interconnect
  output rel_ext_out_req_t rel_out_req_o,
  input  rel_ext_out_rsp_t rel_out_rsp_i
);

  if (AddrWidth != 32 || UserWidth != 1 || NarrowDataWidth != 32 || WideDataWidth != 256 ||
      ExtIdWidthIn != 7 || ExtMaxTrans != 4 || IdWidthIn != 2 || IdWidthOut != 3 ||
      ExtIdWidthOut != 5) begin : gen_check_cfg
    $error("rel_spatz_cluster_axi: unsupported configuration");
  end

  logic [2:0] scrub;
  rel_repair_epoch #(
    .Period(ScrubPeriod)
  ) i_repair_epoch (
    .clk_i,
    .rst_ni,
    .scrub_o(scrub)
  );

  ///////////
  // Types //
  ///////////

  typedef logic [AddrWidth-1:0]             addr_t;
  typedef logic [UserWidth-1:0]             user_t;
  typedef logic [NarrowDataWidth-1:0]       narrow_data_t;
  typedef logic [NarrowDataWidth/8-1:0]     narrow_strb_t;
  typedef logic [WideDataWidth-1:0]         wide_data_t;
  typedef logic [WideDataWidth/8-1:0]       wide_strb_t;
  typedef logic [ExtIdWidthIn-1:0]          ext_in_id_t;
  typedef logic [IdWidthIn-1:0]             in_id_t;
  typedef logic [IdWidthOut-1:0]            out_id_t;
  typedef logic [ExtIdWidthOut-1:0]         ext_out_id_t;
  // Inside the domains every 32-bit data word is its Hsiao(39,32) codeword
  typedef logic [NarrowDataWidth/32*39-1:0] tr_narrow_data_t;
  typedef logic [WideDataWidth/32*39-1:0]   tr_wide_data_t;

  // Plain channels of the interconnect ports
  `AXI_TYPEDEF_ALL(ext_in, addr_t, ext_in_id_t, narrow_data_t, narrow_strb_t, user_t)
  `AXI_TYPEDEF_ALL(ext_out, addr_t, ext_out_id_t, wide_data_t, wide_strb_t, user_t)

  // Transport channels inside the domains
  `AXI_TYPEDEF_W_CHAN_T(tr_narrow_w_chan_t, tr_narrow_data_t, narrow_strb_t, user_t)
  `AXI_TYPEDEF_R_CHAN_T(tr_ext_in_r_chan_t, tr_narrow_data_t, ext_in_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_ext_in_req_t, ext_in_aw_chan_t, tr_narrow_w_chan_t, ext_in_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_ext_in_rsp_t, ext_in_b_chan_t, tr_ext_in_r_chan_t)
  `AXI_TYPEDEF_R_CHAN_T(tr_in_r_chan_t, tr_narrow_data_t, in_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_in_req_t, in_aw_chan_t, tr_narrow_w_chan_t, in_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_in_rsp_t, in_b_chan_t, tr_in_r_chan_t)

  `AXI_TYPEDEF_W_CHAN_T(tr_wide_w_chan_t, tr_wide_data_t, wide_strb_t, user_t)
  `AXI_TYPEDEF_R_CHAN_T(tr_out_r_chan_t, tr_wide_data_t, out_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_out_req_t, out_aw_chan_t, tr_wide_w_chan_t, out_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_out_rsp_t, out_b_chan_t, tr_out_r_chan_t)
  `AXI_TYPEDEF_R_CHAN_T(tr_ext_out_r_chan_t, tr_wide_data_t, ext_out_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_ext_out_req_t, ext_out_aw_chan_t, tr_wide_w_chan_t, ext_out_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_ext_out_rsp_t, ext_out_b_chan_t, tr_ext_out_r_chan_t)

  // Codeword ports towards the plain crossbars
  typedef `REL_AXI_REQ_T(InLayout) rel_in_req_t;
  typedef `REL_AXI_RESP_T(InLayout) rel_in_rsp_t;
  typedef `REL_AXI_REQ_T(OutLayout) rel_out_req_t;
  typedef `REL_AXI_RESP_T(OutLayout) rel_out_rsp_t;

  ////////////////////////////////////////
  // In: interconnect to narrow crossbar //
  ////////////////////////////////////////

  tr_ext_in_req_t [2:0] raw_ext_in_req;
  tr_ext_in_rsp_t [2:0] raw_ext_in_rsp;
  tr_in_req_t     [2:0] raw_ser_req, raw_in_req;
  tr_in_rsp_t     [2:0] raw_ser_rsp, raw_in_rsp;
  rel_in_req_t          rel_in_req;
  rel_in_rsp_t          rel_in_rsp;

  rel_pkg::fault_t       in_ingress_fault, in_egress_fault;
  rel_pkg::fault_t [2:0] in_serialize_fault;
  logic            [2:0] in_ingress_ue, in_egress_ue;
  logic                  in_ingress_hs_mm, in_egress_hs_mm, in_serialize_mm, in_cut_mm;
  logic                  in_codec_ce, in_codec_ue;

  rel_mgr_ingress #(
    .AddrWidth  (AddrWidth),
    .IdWidth    (ExtIdWidthIn),
    .DataWidth  (NarrowDataWidth),
    .UserWidth  (UserWidth),
    .aw_chan_t  (ext_in_aw_chan_t),
    .w_chan_t   (ext_in_w_chan_t),
    .b_chan_t   (ext_in_b_chan_t),
    .ar_chan_t  (ext_in_ar_chan_t),
    .r_chan_t   (ext_in_r_chan_t),
    .req_t      (tr_ext_in_req_t),
    .rsp_t      (tr_ext_in_rsp_t),
    .tr_w_chan_t(tr_narrow_w_chan_t),
    .tr_r_chan_t(tr_ext_in_r_chan_t),
    .rel_req_t  (rel_ext_in_req_t),
    .rel_rsp_t  (rel_ext_in_rsp_t),
    .DecodeAx   (1'b1)
  ) i_in_ingress (
    .rel_req_i  (rel_in_req_i),
    .rel_rsp_o  (rel_in_rsp_o),
    .req_o      (raw_ext_in_req),
    .rsp_i      (raw_ext_in_rsp),
    .aw_cw_o    (),
    .ar_cw_o    (),
    .fault_o    (in_ingress_fault),
    .domain_ue_o(in_ingress_ue),
    .hs_mm_o    (in_ingress_hs_mm)
  );

  rel_raw_axi_id_serialize #(
    .AxiSlvPortIdWidth     (ExtIdWidthIn),
    .AxiSlvPortMaxTxns     (ExtMaxTrans),
    .AxiMstPortIdWidth     (IdWidthIn),
    .AxiMstPortMaxUniqIds  (2 ** IdWidthIn),
    .AxiMstPortMaxTxnsPerId(ExtMaxTrans),
    .AxiAddrWidth          (AddrWidth),
    .AxiDataWidth          (NarrowDataWidth),
    .AxiUserWidth          (UserWidth),
    .AtopSupport           (1'b0),
    .slv_req_t             (tr_ext_in_req_t),
    .slv_resp_t            (tr_ext_in_rsp_t),
    .mst_req_t             (tr_in_req_t),
    .mst_resp_t            (tr_in_rsp_t),
    .PayloadCode           (1'b1),
    .EgressCode            (1'b0),
    .IngressCode           (1'b0)
  ) i_in_id_serialize (
    .scrub_i       (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i     (raw_ext_in_req),
    .slv_resp_o    (raw_ext_in_rsp),
    .mst_req_o     (raw_ser_req),
    .mst_resp_i    (raw_ser_rsp),
    .aw_cw_i       ('0),
    .ar_cw_i       ('0),
    .aw_cw_o       (),
    .ar_cw_o       (),
    .domain_fault_o(in_serialize_fault),
    .rel_mm_o      (in_serialize_mm)
  );

  rel_raw_axi_cut #(
    .Bypass     (!RegisterExt),
    .aw_chan_t  (in_aw_chan_t),
    .w_chan_t   (tr_narrow_w_chan_t),
    .b_chan_t   (in_b_chan_t),
    .ar_chan_t  (in_ar_chan_t),
    .r_chan_t   (tr_in_r_chan_t),
    .axi_req_t  (tr_in_req_t),
    .axi_resp_t (tr_in_rsp_t),
    .PayloadCode(1'b1)
  ) i_in_cut (
    .scrub_i   (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i (raw_ser_req),
    .slv_resp_o(raw_ser_rsp),
    .mst_req_o (raw_in_req),
    .mst_resp_i(raw_in_rsp),
    .rel_mm_o  (in_cut_mm)
  );

  // The serializer creates new IDs: encode AW and AR again
  logic [rel_pkg::cw_width(InLayout.aw)-1:0] in_aw_cw;
  logic [rel_pkg::cw_width(InLayout.ar)-1:0] in_ar_cw;
  rel_port_tx #(
    .Layout(InLayout.aw)
  ) i_in_aw_encode (
    .data_i ({raw_in_req[2].aw, raw_in_req[1].aw, raw_in_req[0].aw}),
    .cw_o   (in_aw_cw),
    .fault_o()
  );
  rel_port_tx #(
    .Layout(InLayout.ar)
  ) i_in_ar_encode (
    .data_i ({raw_in_req[2].ar, raw_in_req[1].ar, raw_in_req[0].ar}),
    .cw_o   (in_ar_cw),
    .fault_o()
  );

  rel_sbr_egress #(
    .DataWidth  (NarrowDataWidth),
    .UserWidth  (UserWidth),
    .aw_chan_t  (in_aw_chan_t),
    .w_chan_t   (in_w_chan_t),
    .b_chan_t   (in_b_chan_t),
    .ar_chan_t  (in_ar_chan_t),
    .r_chan_t   (in_r_chan_t),
    .req_t      (tr_in_req_t),
    .rsp_t      (tr_in_rsp_t),
    .tr_w_chan_t(tr_narrow_w_chan_t),
    .tr_r_chan_t(tr_in_r_chan_t),
    .rel_req_t  (rel_in_req_t),
    .rel_rsp_t  (rel_in_rsp_t)
  ) i_in_egress (
    .req_i      (raw_in_req),
    .rsp_o      (raw_in_rsp),
    .aw_cw_i    (in_aw_cw),
    .ar_cw_i    (in_ar_cw),
    .rel_req_o  (rel_in_req),
    .rel_rsp_i  (rel_in_rsp),
    .fault_o    (in_egress_fault),
    .domain_ue_o(in_egress_ue),
    .hs_mm_o    (in_egress_hs_mm)
  );

  rel_axi_sbr_codec #(
    .aw_chan_t(in_aw_chan_t),
    .w_chan_t (in_w_chan_t),
    .b_chan_t (in_b_chan_t),
    .ar_chan_t(in_ar_chan_t),
    .r_chan_t (in_r_chan_t),
    .req_t    (in_req_t),
    .rsp_t    (in_rsp_t),
    .rel_req_t(rel_in_req_t),
    .rel_rsp_t(rel_in_rsp_t),
    .Layout   (InLayout)
  ) i_in_codec (
    .rel_req_i(rel_in_req),
    .rel_rsp_o(rel_in_rsp),
    .req_o    (in_req_o),
    .rsp_i    (in_rsp_i),
    .ce_o     (in_codec_ce),
    .ue_o     (in_codec_ue)
  );

  //////////////////////////////////////
  // Out: wide crossbar to interconnect //
  //////////////////////////////////////

  rel_out_req_t          rel_out_req;
  rel_out_rsp_t          rel_out_rsp;
  tr_out_req_t     [2:0] raw_ing_out_req, raw_out_req;
  tr_out_rsp_t     [2:0] raw_ing_out_rsp, raw_out_rsp;
  tr_ext_out_req_t [2:0] raw_ext_out_req;
  tr_ext_out_rsp_t [2:0] raw_ext_out_rsp;

  rel_pkg::fault_t       out_ingress_fault, out_egress_fault;
  logic            [2:0] out_ingress_ue, out_egress_ue;
  logic                  out_ingress_hs_mm, out_egress_hs_mm, out_cut_mm;
  logic                  out_codec_ce, out_codec_ue;

  rel_axi_mgr_codec #(
    .aw_chan_t(out_aw_chan_t),
    .w_chan_t (out_w_chan_t),
    .b_chan_t (out_b_chan_t),
    .ar_chan_t(out_ar_chan_t),
    .r_chan_t (out_r_chan_t),
    .req_t    (out_req_t),
    .rsp_t    (out_rsp_t),
    .rel_req_t(rel_out_req_t),
    .rel_rsp_t(rel_out_rsp_t),
    .Layout   (OutLayout)
  ) i_out_codec (
    .req_i    (out_req_i),
    .rsp_o    (out_rsp_o),
    .rel_req_o(rel_out_req),
    .rel_rsp_i(rel_out_rsp),
    .ce_o     (out_codec_ce),
    .ue_o     (out_codec_ue)
  );

  rel_mgr_ingress #(
    .AddrWidth  (AddrWidth),
    .IdWidth    (IdWidthOut),
    .DataWidth  (WideDataWidth),
    .UserWidth  (UserWidth),
    .aw_chan_t  (out_aw_chan_t),
    .w_chan_t   (out_w_chan_t),
    .b_chan_t   (out_b_chan_t),
    .ar_chan_t  (out_ar_chan_t),
    .r_chan_t   (out_r_chan_t),
    .req_t      (tr_out_req_t),
    .rsp_t      (tr_out_rsp_t),
    .tr_w_chan_t(tr_wide_w_chan_t),
    .tr_r_chan_t(tr_out_r_chan_t),
    .rel_req_t  (rel_out_req_t),
    .rel_rsp_t  (rel_out_rsp_t),
    .DecodeAx   (1'b1)
  ) i_out_ingress (
    .rel_req_i  (rel_out_req),
    .rel_rsp_o  (rel_out_rsp),
    .req_o      (raw_ing_out_req),
    .rsp_i      (raw_ing_out_rsp),
    .aw_cw_o    (),
    .ar_cw_o    (),
    .fault_o    (out_ingress_fault),
    .domain_ue_o(out_ingress_ue),
    .hs_mm_o    (out_ingress_hs_mm)
  );

  rel_raw_axi_cut #(
    .Bypass     (!RegisterExt),
    .aw_chan_t  (out_aw_chan_t),
    .w_chan_t   (tr_wide_w_chan_t),
    .b_chan_t   (out_b_chan_t),
    .ar_chan_t  (out_ar_chan_t),
    .r_chan_t   (tr_out_r_chan_t),
    .axi_req_t  (tr_out_req_t),
    .axi_resp_t (tr_out_rsp_t),
    .PayloadCode(1'b1)
  ) i_out_cut (
    .scrub_i   (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i (raw_ing_out_req),
    .slv_resp_o(raw_ing_out_rsp),
    .mst_req_o (raw_out_req),
    .mst_resp_i(raw_out_rsp),
    .rel_mm_o  (out_cut_mm)
  );

  // The prepended ID bits are zero, as in the axi_iw_converter it replaces
  logic [2:0][ExtIdWidthOut-IdWidthOut-1:0] out_pre_id;
  assign out_pre_id = '0;

  rel_raw_axi_id_prepend #(
    .NoBus            (1),
    .AxiIdWidthSlvPort(IdWidthOut),
    .AxiIdWidthMstPort(ExtIdWidthOut),
    .slv_aw_chan_t    (out_aw_chan_t),
    .slv_w_chan_t     (tr_wide_w_chan_t),
    .slv_b_chan_t     (out_b_chan_t),
    .slv_ar_chan_t    (out_ar_chan_t),
    .slv_r_chan_t     (tr_out_r_chan_t),
    .mst_aw_chan_t    (ext_out_aw_chan_t),
    .mst_w_chan_t     (tr_wide_w_chan_t),
    .mst_b_chan_t     (ext_out_b_chan_t),
    .mst_ar_chan_t    (ext_out_ar_chan_t),
    .mst_r_chan_t     (tr_ext_out_r_chan_t)
  ) i_out_id_prepend (
    .pre_id_i        (out_pre_id),
    .slv_aw_chans_i  ({raw_out_req[2].aw, raw_out_req[1].aw, raw_out_req[0].aw}),
    .slv_aw_valids_i ({raw_out_req[2].aw_valid, raw_out_req[1].aw_valid, raw_out_req[0].aw_valid}),
    .slv_aw_readies_o({raw_out_rsp[2].aw_ready, raw_out_rsp[1].aw_ready, raw_out_rsp[0].aw_ready}),
    .slv_w_chans_i   ({raw_out_req[2].w, raw_out_req[1].w, raw_out_req[0].w}),
    .slv_w_valids_i  ({raw_out_req[2].w_valid, raw_out_req[1].w_valid, raw_out_req[0].w_valid}),
    .slv_w_readies_o ({raw_out_rsp[2].w_ready, raw_out_rsp[1].w_ready, raw_out_rsp[0].w_ready}),
    .slv_b_chans_o   ({raw_out_rsp[2].b, raw_out_rsp[1].b, raw_out_rsp[0].b}),
    .slv_b_valids_o  ({raw_out_rsp[2].b_valid, raw_out_rsp[1].b_valid, raw_out_rsp[0].b_valid}),
    .slv_b_readies_i ({raw_out_req[2].b_ready, raw_out_req[1].b_ready, raw_out_req[0].b_ready}),
    .slv_ar_chans_i  ({raw_out_req[2].ar, raw_out_req[1].ar, raw_out_req[0].ar}),
    .slv_ar_valids_i ({raw_out_req[2].ar_valid, raw_out_req[1].ar_valid, raw_out_req[0].ar_valid}),
    .slv_ar_readies_o({raw_out_rsp[2].ar_ready, raw_out_rsp[1].ar_ready, raw_out_rsp[0].ar_ready}),
    .slv_r_chans_o   ({raw_out_rsp[2].r, raw_out_rsp[1].r, raw_out_rsp[0].r}),
    .slv_r_valids_o  ({raw_out_rsp[2].r_valid, raw_out_rsp[1].r_valid, raw_out_rsp[0].r_valid}),
    .slv_r_readies_i ({raw_out_req[2].r_ready, raw_out_req[1].r_ready, raw_out_req[0].r_ready}),
    .mst_aw_chans_o  ({raw_ext_out_req[2].aw, raw_ext_out_req[1].aw, raw_ext_out_req[0].aw}),
    .mst_aw_valids_o ({
      raw_ext_out_req[2].aw_valid, raw_ext_out_req[1].aw_valid, raw_ext_out_req[0].aw_valid
    }),
    .mst_aw_readies_i({
      raw_ext_out_rsp[2].aw_ready, raw_ext_out_rsp[1].aw_ready, raw_ext_out_rsp[0].aw_ready
    }),
    .mst_w_chans_o   ({raw_ext_out_req[2].w, raw_ext_out_req[1].w, raw_ext_out_req[0].w}),
    .mst_w_valids_o  ({
      raw_ext_out_req[2].w_valid, raw_ext_out_req[1].w_valid, raw_ext_out_req[0].w_valid
    }),
    .mst_w_readies_i ({
      raw_ext_out_rsp[2].w_ready, raw_ext_out_rsp[1].w_ready, raw_ext_out_rsp[0].w_ready
    }),
    .mst_b_chans_i   ({raw_ext_out_rsp[2].b, raw_ext_out_rsp[1].b, raw_ext_out_rsp[0].b}),
    .mst_b_valids_i  ({
      raw_ext_out_rsp[2].b_valid, raw_ext_out_rsp[1].b_valid, raw_ext_out_rsp[0].b_valid
    }),
    .mst_b_readies_o ({
      raw_ext_out_req[2].b_ready, raw_ext_out_req[1].b_ready, raw_ext_out_req[0].b_ready
    }),
    .mst_ar_chans_o  ({raw_ext_out_req[2].ar, raw_ext_out_req[1].ar, raw_ext_out_req[0].ar}),
    .mst_ar_valids_o ({
      raw_ext_out_req[2].ar_valid, raw_ext_out_req[1].ar_valid, raw_ext_out_req[0].ar_valid
    }),
    .mst_ar_readies_i({
      raw_ext_out_rsp[2].ar_ready, raw_ext_out_rsp[1].ar_ready, raw_ext_out_rsp[0].ar_ready
    }),
    .mst_r_chans_i   ({raw_ext_out_rsp[2].r, raw_ext_out_rsp[1].r, raw_ext_out_rsp[0].r}),
    .mst_r_valids_i  ({
      raw_ext_out_rsp[2].r_valid, raw_ext_out_rsp[1].r_valid, raw_ext_out_rsp[0].r_valid
    }),
    .mst_r_readies_o ({
      raw_ext_out_req[2].r_ready, raw_ext_out_req[1].r_ready, raw_ext_out_req[0].r_ready
    })
  );

  // The ID changed: encode AW and AR again
  logic [rel_pkg::cw_width(ExtOutLayout.aw)-1:0] out_aw_cw;
  logic [rel_pkg::cw_width(ExtOutLayout.ar)-1:0] out_ar_cw;
  rel_port_tx #(
    .Layout(ExtOutLayout.aw)
  ) i_out_aw_encode (
    .data_i ({raw_ext_out_req[2].aw, raw_ext_out_req[1].aw, raw_ext_out_req[0].aw}),
    .cw_o   (out_aw_cw),
    .fault_o()
  );
  rel_port_tx #(
    .Layout(ExtOutLayout.ar)
  ) i_out_ar_encode (
    .data_i ({raw_ext_out_req[2].ar, raw_ext_out_req[1].ar, raw_ext_out_req[0].ar}),
    .cw_o   (out_ar_cw),
    .fault_o()
  );

  rel_sbr_egress #(
    .DataWidth  (WideDataWidth),
    .UserWidth  (UserWidth),
    .aw_chan_t  (ext_out_aw_chan_t),
    .w_chan_t   (ext_out_w_chan_t),
    .b_chan_t   (ext_out_b_chan_t),
    .ar_chan_t  (ext_out_ar_chan_t),
    .r_chan_t   (ext_out_r_chan_t),
    .req_t      (tr_ext_out_req_t),
    .rsp_t      (tr_ext_out_rsp_t),
    .tr_w_chan_t(tr_wide_w_chan_t),
    .tr_r_chan_t(tr_ext_out_r_chan_t),
    .rel_req_t  (rel_ext_out_req_t),
    .rel_rsp_t  (rel_ext_out_rsp_t)
  ) i_out_egress (
    .req_i      (raw_ext_out_req),
    .rsp_o      (raw_ext_out_rsp),
    .aw_cw_i    (out_aw_cw),
    .ar_cw_i    (out_ar_cw),
    .rel_req_o  (rel_out_req_o),
    .rel_rsp_i  (rel_out_rsp_i),
    .fault_o    (out_egress_fault),
    .domain_ue_o(out_egress_ue),
    .hs_mm_o    (out_egress_hs_mm)
  );

  ////////////
  // Faults //
  ////////////

  // Not reported yet (later through spatz_ras). Without injected faults none may rise.
`ifndef SYNTHESIS
  rel_pkg::fault_t fault, fault_q;
  always_comb begin
    fault = in_ingress_fault | in_egress_fault | out_ingress_fault | out_egress_fault |
            in_serialize_fault[0] | in_serialize_fault[1] | in_serialize_fault[2];
    fault.ecc_ce |= in_codec_ce | out_codec_ce;
    fault.ecc_ue |= in_codec_ue | out_codec_ue | (|in_ingress_ue) | (|in_egress_ue) |
                    (|out_ingress_ue) | (|out_egress_ue);
    fault.tmr_mm |= in_ingress_hs_mm | in_egress_hs_mm | in_serialize_mm | in_cut_mm |
                    out_ingress_hs_mm | out_egress_hs_mm | out_cut_mm;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      fault_q <= '0;
    end else begin
      fault_q <= fault;
      if (fault.ecc_ce && !fault_q.ecc_ce) $error("[rel_spatz_cluster_axi] corrected ECC error");
      if (fault.ecc_ue && !fault_q.ecc_ue) $error("[rel_spatz_cluster_axi] uncorrectable ECC error");
      if (fault.tmr_mm && !fault_q.tmr_mm) $error("[rel_spatz_cluster_axi] TMR mismatch");
    end
  end
`endif

endmodule
