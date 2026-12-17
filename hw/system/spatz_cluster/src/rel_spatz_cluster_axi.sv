// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51
//
// Author: Chen Wu <chenwu@iis.ee.ethz.ch>
//
// The hardened (relaxi) AXI network of the cluster: both crossbars, the SoC port bridge between
// them and the ports towards the dora interconnect, in one set of three domains. The interconnect
// needs no codec for the cluster, and the cluster's AXI traffic stays hardened from the
// interconnect to the codecs at the inner ports.
//
// - In: the narrow subordinate port of the interconnect (ExtIdWidthIn) enters a rel_mgr_ingress.
//   rel_raw_axi_id_serialize maps its IDs onto NarrowIdWidthIn, as the axi_id_serialize of dora's
//   cluster_wrapper did. rel_raw_axi_cut is the external narrow cut of spatz_cluster. The requests
//   enter the narrow crossbar at SoCDMAIn.
// - Narrow crossbar (rel_raw_axi_xbar_unmuxed and one rel_raw_axi_mux per manager port): CoreReq
//   and SoCDMAIn to TCDM, ClusterPeripherals, SoC and ClusterRas. ATOPs are off and the atop field
//   is tied to zero at its inputs, as before.
// - SoC port bridge, as the axi_iw_converter and axi_dw_converter of spatz_cluster:
//   rel_raw_axi_id_remap (NarrowIdWidthOut to WideIdWidthIn) and rel_raw_axi_dw_upsizer
//   (NarrowDataWidth to WideDataWidth) into CoreReqWide of the wide crossbar.
// - Wide crossbar: CoreReqWide, SDMAMst and ICache to TCDMDMA, SoCDMAOut and BootROM.
// - Out: rel_raw_axi_cut is the external wide cut of spatz_cluster. rel_raw_axi_id_prepend widens
//   the IDs to ExtIdWidthOut, as the axi_iw_converter of the generated spatz_cluster_wrapper did,
//   and rel_sbr_egress drives the wide manager port of the interconnect.
// - Inner ports: the plain managers (CoreReq, SDMAMst, ICache) enter through rel_axi_mgr_codec and
//   rel_mgr_ingress, the plain subordinates (TCDM, ClusterPeripherals, ClusterRas, TCDMDMA,
//   BootROM) leave through rel_sbr_egress and rel_axi_sbr_codec.
// - The address rules follow cluster_base_addr_i, as before, and are fanned out to the three
//   domains.
// - Inside, three domains with Hsiao(39,32) data words, as in rel_dora_top_interco. AW and AR are
//   decoded in full at the ingresses and encoded again before the egresses (no codeword fast path).
// - Both external cuts are bypassed unless RegisterExt, as the axi_cut they replace.
// - Only the dora configuration is supported. The port indices are those of snitch_pkg
//   (spatz_cluster checks them). Faults are not reported yet: simulation prints them as errors.

`include "axi/typedef.svh"
`include "rel_axi/typedef.svh"

module rel_spatz_cluster_axi #(
  parameter int unsigned            AddrWidth         = 32,
  parameter int unsigned            UserWidth         = 1,
  parameter int unsigned            NarrowDataWidth   = 32,
  parameter int unsigned            WideDataWidth     = 256,
  // ID width of the interconnect's narrow subordinate port
  parameter int unsigned            ExtIdWidthIn      = 7,
  // Outstanding transactions of that port, and per ID after the serializer
  parameter int unsigned            ExtMaxTrans       = 4,
  // ID width of the narrow crossbar's subordinate ports
  parameter int unsigned            NarrowIdWidthIn   = 2,
  // ID width of the wide crossbar's manager ports
  parameter int unsigned            WideIdWidthOut    = 3,
  // ID width of the interconnect's wide manager port
  parameter int unsigned            ExtIdWidthOut     = 5,
  // Crossbars, as spatz_cluster's ClusterXbarCfg and DmaXbarCfg
  parameter int unsigned            MaxMstTrans       = 4,
  parameter int unsigned            MaxSlvTrans       = 4,
  parameter axi_pkg::xbar_latency_e XbarLatency       = axi_pkg::CUT_ALL_PORTS,
  // Address map, as spatz_cluster's
  parameter int unsigned            TCDMSize          = 32'h20000,
  parameter int unsigned            ClusterPeriphSize = 64,  // KiB
  parameter int unsigned            ClusterRasSize    = 4096,
  parameter logic [AddrWidth-1:0]   BootAddr          = '0,
  // Register the external ports (the two cuts), as spatz_cluster's RegisterExt
  parameter bit                     RegisterExt       = 1'b0,
  // Cycles between two scrubs of a TMR bank
  parameter int unsigned            ScrubPeriod       = 64,
  // Plain ports of the narrow crossbar (NarrowIdWidthIn in, NarrowIdWidthIn + 1 out)
  parameter type                    narrow_in_req_t   = logic,
  parameter type                    narrow_in_rsp_t   = logic,
  parameter type                    narrow_out_req_t  = logic,
  parameter type                    narrow_out_rsp_t  = logic,
  // Plain ports of the wide crossbar (WideIdWidthOut - 2 in, WideIdWidthOut out)
  parameter type                    wide_in_req_t     = logic,
  parameter type                    wide_in_rsp_t     = logic,
  parameter type                    wide_out_req_t    = logic,
  parameter type                    wide_out_rsp_t    = logic,
  // Derived, do not override: codeword layouts and types of the interconnect ports
  parameter rel_pkg::axi_layout_t ExtInLayout = rel_pkg::axi_layout(
      AddrWidth, ExtIdWidthIn, NarrowDataWidth, UserWidth),
  parameter rel_pkg::axi_layout_t ExtOutLayout = rel_pkg::axi_layout(
      AddrWidth, ExtIdWidthOut, WideDataWidth, UserWidth),
  parameter type                    rel_ext_in_req_t  = `REL_AXI_REQ_T(ExtInLayout),
  parameter type                    rel_ext_in_rsp_t  = `REL_AXI_RESP_T(ExtInLayout),
  parameter type                    rel_ext_out_req_t = `REL_AXI_REQ_T(ExtOutLayout),
  parameter type                    rel_ext_out_rsp_t = `REL_AXI_RESP_T(ExtOutLayout)
) (
  input  logic                 clk_i,
  input  logic                 rst_ni,
  input  logic [AddrWidth-1:0] cluster_base_addr_i,
  // From the interconnect
  input  rel_ext_in_req_t      rel_in_req_i,
  output rel_ext_in_rsp_t      rel_in_rsp_o,
  // To the interconnect
  output rel_ext_out_req_t     rel_out_req_o,
  input  rel_ext_out_rsp_t     rel_out_rsp_i,
  // Narrow crossbar: core requests in
  input  narrow_in_req_t       core_req_i,
  output narrow_in_rsp_t       core_rsp_o,
  // Narrow crossbar: TCDM, cluster peripherals and RAS out
  output narrow_out_req_t      tcdm_req_o,
  input  narrow_out_rsp_t      tcdm_rsp_i,
  output narrow_out_req_t      periph_req_o,
  input  narrow_out_rsp_t      periph_rsp_i,
  output narrow_out_req_t      ras_req_o,
  input  narrow_out_rsp_t      ras_rsp_i,
  // Wide crossbar: DMA and instruction cache in
  input  wide_in_req_t         sdma_req_i,
  output wide_in_rsp_t         sdma_rsp_o,
  input  wide_in_req_t         icache_req_i,
  output wide_in_rsp_t         icache_rsp_o,
  // Wide crossbar: DMA TCDM port and boot ROM out
  output wide_out_req_t        tcdm_dma_req_o,
  input  wide_out_rsp_t        tcdm_dma_rsp_i,
  output wide_out_req_t        bootrom_req_o,
  input  wide_out_rsp_t        bootrom_rsp_i
);

  ////////////////
  // Parameters //
  ////////////////

  // Ports of the narrow crossbar (snitch_pkg)
  localparam int unsigned NrNarrowMasters    = 2;
  localparam int unsigned CoreReq            = 0;
  localparam int unsigned SoCDMAIn           = 1;
  localparam int unsigned NrNarrowSlaves     = 4;
  localparam int unsigned TCDM               = 0;
  localparam int unsigned ClusterPeripherals = 1;
  localparam int unsigned SoC                = 2;
  localparam int unsigned ClusterRas         = 3;
  // Ports of the wide crossbar (snitch_pkg)
  localparam int unsigned NrWideMasters      = 3;
  localparam int unsigned CoreReqWide        = 0;
  localparam int unsigned SDMAMst            = 1;
  localparam int unsigned ICache             = 2;
  localparam int unsigned NrWideSlaves       = 3;
  localparam int unsigned TCDMDMA            = 0;
  localparam int unsigned SoCDMAOut          = 1;
  localparam int unsigned BootROM            = 2;

  localparam int unsigned NarrowIdWidthOut = NarrowIdWidthIn + $clog2(NrNarrowMasters);
  localparam int unsigned WideIdWidthIn    = WideIdWidthOut - $clog2(NrWideMasters);

  localparam axi_pkg::xbar_cfg_t NarrowXbarCfg = '{
    NoSlvPorts        : NrNarrowMasters,
    NoMstPorts        : NrNarrowSlaves,
    MaxMstTrans       : MaxMstTrans,
    MaxSlvTrans       : MaxSlvTrans,
    FallThrough       : 1'b0,
    LatencyMode       : XbarLatency,
    AxiIdWidthSlvPorts: NarrowIdWidthIn,
    AxiIdUsedSlvPorts : NarrowIdWidthIn,
    UniqueIds         : 1'b0,
    AxiAddrWidth      : AddrWidth,
    AxiDataWidth      : NarrowDataWidth,
    NoAddrRules       : NrNarrowSlaves - 1,
    default           : '0
  };

  localparam axi_pkg::xbar_cfg_t WideXbarCfg = '{
    NoSlvPorts        : NrWideMasters,
    NoMstPorts        : NrWideSlaves,
    MaxMstTrans       : MaxMstTrans,
    MaxSlvTrans       : MaxSlvTrans,
    FallThrough       : 1'b0,
    LatencyMode       : XbarLatency,
    AxiIdWidthSlvPorts: WideIdWidthIn,
    AxiIdUsedSlvPorts : WideIdWidthIn,
    UniqueIds         : 1'b0,
    AxiAddrWidth      : AddrWidth,
    AxiDataWidth      : WideDataWidth,
    NoAddrRules       : 2,
    default           : '0
  };

  // Codeword layouts inside the cluster
  localparam rel_pkg::axi_layout_t NarrowInLayout  = rel_pkg::axi_with_id(ExtInLayout,
                                                                          NarrowIdWidthIn);
  localparam rel_pkg::axi_layout_t NarrowOutLayout = rel_pkg::axi_with_id(ExtInLayout,
                                                                          NarrowIdWidthOut);
  localparam rel_pkg::axi_layout_t WideInLayout    = rel_pkg::axi_with_id(ExtOutLayout,
                                                                          WideIdWidthIn);
  localparam rel_pkg::axi_layout_t WideOutLayout   = rel_pkg::axi_with_id(ExtOutLayout,
                                                                          WideIdWidthOut);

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
  typedef logic [NarrowIdWidthIn-1:0]       narrow_in_id_t;
  typedef logic [NarrowIdWidthOut-1:0]      narrow_out_id_t;
  typedef logic [WideIdWidthIn-1:0]         wide_in_id_t;
  typedef logic [WideIdWidthOut-1:0]        wide_out_id_t;
  typedef logic [ExtIdWidthOut-1:0]         ext_out_id_t;
  // Inside the domains every 32-bit data word is its Hsiao(39,32) codeword
  typedef logic [NarrowDataWidth/32*39-1:0] tr_narrow_data_t;
  typedef logic [WideDataWidth/32*39-1:0]   tr_wide_data_t;

  // Plain channels of all ports. The p_ types of the inner ports have the layout of the port
  // types, which the parameter check below compares.
  `AXI_TYPEDEF_ALL(ext_in, addr_t, ext_in_id_t, narrow_data_t, narrow_strb_t, user_t)
  `AXI_TYPEDEF_ALL(ext_out, addr_t, ext_out_id_t, wide_data_t, wide_strb_t, user_t)
  `AXI_TYPEDEF_ALL(p_narrow_in, addr_t, narrow_in_id_t, narrow_data_t, narrow_strb_t, user_t)
  `AXI_TYPEDEF_ALL(p_narrow_out, addr_t, narrow_out_id_t, narrow_data_t, narrow_strb_t, user_t)
  `AXI_TYPEDEF_ALL(p_wide_in, addr_t, wide_in_id_t, wide_data_t, wide_strb_t, user_t)
  `AXI_TYPEDEF_ALL(p_wide_out, addr_t, wide_out_id_t, wide_data_t, wide_strb_t, user_t)

  // Transport channels inside the domains
  `AXI_TYPEDEF_W_CHAN_T(tr_narrow_w_chan_t, tr_narrow_data_t, narrow_strb_t, user_t)
  `AXI_TYPEDEF_W_CHAN_T(tr_wide_w_chan_t, tr_wide_data_t, wide_strb_t, user_t)

  `AXI_TYPEDEF_R_CHAN_T(tr_ext_in_r_chan_t, tr_narrow_data_t, ext_in_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_ext_in_req_t, ext_in_aw_chan_t, tr_narrow_w_chan_t, ext_in_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_ext_in_rsp_t, ext_in_b_chan_t, tr_ext_in_r_chan_t)

  `AXI_TYPEDEF_R_CHAN_T(tr_narrow_in_r_chan_t, tr_narrow_data_t, narrow_in_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_narrow_in_req_t, p_narrow_in_aw_chan_t, tr_narrow_w_chan_t,
                     p_narrow_in_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_narrow_in_rsp_t, p_narrow_in_b_chan_t, tr_narrow_in_r_chan_t)

  `AXI_TYPEDEF_R_CHAN_T(tr_narrow_out_r_chan_t, tr_narrow_data_t, narrow_out_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_narrow_out_req_t, p_narrow_out_aw_chan_t, tr_narrow_w_chan_t,
                     p_narrow_out_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_narrow_out_rsp_t, p_narrow_out_b_chan_t, tr_narrow_out_r_chan_t)

  // Between the ID remapper and the upsizer: narrow data, wide crossbar IDs
  `AXI_TYPEDEF_R_CHAN_T(tr_soc_r_chan_t, tr_narrow_data_t, wide_in_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_soc_req_t, p_wide_in_aw_chan_t, tr_narrow_w_chan_t, p_wide_in_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_soc_rsp_t, p_wide_in_b_chan_t, tr_soc_r_chan_t)

  `AXI_TYPEDEF_R_CHAN_T(tr_wide_in_r_chan_t, tr_wide_data_t, wide_in_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_wide_in_req_t, p_wide_in_aw_chan_t, tr_wide_w_chan_t,
                     p_wide_in_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_wide_in_rsp_t, p_wide_in_b_chan_t, tr_wide_in_r_chan_t)

  `AXI_TYPEDEF_R_CHAN_T(tr_wide_out_r_chan_t, tr_wide_data_t, wide_out_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_wide_out_req_t, p_wide_out_aw_chan_t, tr_wide_w_chan_t,
                     p_wide_out_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_wide_out_rsp_t, p_wide_out_b_chan_t, tr_wide_out_r_chan_t)

  `AXI_TYPEDEF_R_CHAN_T(tr_ext_out_r_chan_t, tr_wide_data_t, ext_out_id_t, user_t)
  `AXI_TYPEDEF_REQ_T(tr_ext_out_req_t, ext_out_aw_chan_t, tr_wide_w_chan_t, ext_out_ar_chan_t)
  `AXI_TYPEDEF_RESP_T(tr_ext_out_rsp_t, ext_out_b_chan_t, tr_ext_out_r_chan_t)

  // Codeword types of the inner ports
  typedef `REL_AXI_REQ_T(NarrowInLayout) rel_narrow_in_req_t;
  typedef `REL_AXI_RESP_T(NarrowInLayout) rel_narrow_in_rsp_t;
  typedef `REL_AXI_REQ_T(NarrowOutLayout) rel_narrow_out_req_t;
  typedef `REL_AXI_RESP_T(NarrowOutLayout) rel_narrow_out_rsp_t;
  typedef `REL_AXI_REQ_T(WideInLayout) rel_wide_in_req_t;
  typedef `REL_AXI_RESP_T(WideInLayout) rel_wide_in_rsp_t;
  typedef `REL_AXI_REQ_T(WideOutLayout) rel_wide_out_req_t;
  typedef `REL_AXI_RESP_T(WideOutLayout) rel_wide_out_rsp_t;

  // As spatz_cluster's xbar_rule_t
  typedef struct packed {
    int unsigned idx;
    addr_t       start_addr;
    addr_t       end_addr;
  } xbar_rule_t;

  if (AddrWidth != 32 || UserWidth != 1 || NarrowDataWidth != 32 || WideDataWidth != 256 ||
      ExtIdWidthIn != 7 || ExtMaxTrans != 4 || NarrowIdWidthIn != 2 || WideIdWidthOut != 3 ||
      ExtIdWidthOut != 5) begin : gen_check_cfg
    $error("rel_spatz_cluster_axi: unsupported configuration");
  end
  if ($bits(narrow_in_req_t) != $bits(p_narrow_in_req_t) ||
      $bits(narrow_in_rsp_t) != $bits(p_narrow_in_resp_t) ||
      $bits(narrow_out_req_t) != $bits(p_narrow_out_req_t) ||
      $bits(narrow_out_rsp_t) != $bits(p_narrow_out_resp_t) ||
      $bits(wide_in_req_t) != $bits(p_wide_in_req_t) ||
      $bits(wide_in_rsp_t) != $bits(p_wide_in_resp_t) ||
      $bits(wide_out_req_t) != $bits(p_wide_out_req_t) ||
      $bits(wide_out_rsp_t) != $bits(p_wide_out_resp_t)) begin : gen_check_types
    $error("rel_spatz_cluster_axi: port types do not match the widths");
  end

  ////////////
  // Common //
  ////////////

  logic [2:0] scrub;
  rel_repair_epoch #(
    .Period(ScrubPeriod)
  ) i_repair_epoch (
    .clk_i,
    .rst_ni,
    .scrub_o(scrub)
  );

  // Address map from cluster_base_addr_i, as in spatz_cluster
  localparam logic [AddrWidth-1:0] TCDMMask = ~(TCDMSize - 1);

  addr_t tcdm_start_address, tcdm_end_address;
  assign tcdm_start_address = (cluster_base_addr_i & TCDMMask);
  assign tcdm_end_address   = (tcdm_start_address + TCDMSize) & TCDMMask;

  addr_t cluster_periph_start_address, cluster_periph_end_address;
  assign cluster_periph_start_address = tcdm_end_address;
  assign cluster_periph_end_address   = tcdm_end_address + ClusterPeriphSize * 1024;

  addr_t cluster_ras_start_address, cluster_ras_end_address;
  assign cluster_ras_start_address = cluster_periph_end_address;
  assign cluster_ras_end_address   = cluster_periph_end_address + ClusterRasSize;

  xbar_rule_t [NarrowXbarCfg.NoAddrRules-1:0] narrow_rules;
  xbar_rule_t [WideXbarCfg.NoAddrRules-1:0]   wide_rules;
  assign narrow_rules = '{
    '{idx: TCDM, start_addr: tcdm_start_address, end_addr: tcdm_end_address},
    '{
      idx       : ClusterPeripherals,
      start_addr: cluster_periph_start_address,
      end_addr  : cluster_periph_end_address
    },
    '{
      idx       : ClusterRas,
      start_addr: cluster_ras_start_address,
      end_addr  : cluster_ras_end_address
    }
  };
  assign wide_rules = '{
    '{idx: TCDMDMA, start_addr: tcdm_start_address, end_addr: tcdm_end_address},
    '{idx: BootROM, start_addr: BootAddr, end_addr: BootAddr + 'h1000}
  };

  // The same rules and default ports in all three domains
  xbar_rule_t [2:0][NarrowXbarCfg.NoAddrRules-1:0]       narrow_dom_rules;
  xbar_rule_t [2:0][WideXbarCfg.NoAddrRules-1:0]         wide_dom_rules;
  logic       [2:0][NrNarrowMasters-1:0][1:0]            narrow_default_port;
  logic       [2:0][NrWideMasters-1:0][1:0]              wide_default_port;
  for (genvar d = 0; d < 3; d++) begin : gen_rule_domain
    assign narrow_dom_rules[d] = narrow_rules;
    assign wide_dom_rules[d]   = wide_rules;
    for (genvar i = 0; i < NrNarrowMasters; i++) begin : gen_narrow_default
      assign narrow_default_port[d][i] = 2'(SoC);
    end
    for (genvar i = 0; i < NrWideMasters; i++) begin : gen_wide_default
      assign wide_default_port[d][i] = 2'(SoCDMAOut);
    end
  end

  // Fault sources: ports (ingress or egress, codec), raw modules
  localparam int unsigned NumPorts = 10;
  localparam int unsigned PortCore = 0, PortSdma = 1, PortICache = 2, PortExtIn = 3;
  localparam int unsigned PortTcdm = 4, PortPeriph = 5, PortRas = 6, PortTcdmDma = 7;
  localparam int unsigned PortBootRom = 8, PortExtOut = 9;

  rel_pkg::fault_t [NumPorts-1:0]      port_fault;
  logic            [NumPorts-1:0][2:0] port_ue;
  logic            [NumPorts-1:0]      port_hs_mm, codec_ce, codec_ue;
  rel_pkg::fault_t [NumPorts-1:0][1:0] port_tx_fault;

  /////////////////////
  // Inner managers  //
  /////////////////////

  tr_narrow_in_req_t [2:0][NrNarrowMasters-1:0] narrow_slv_req;
  tr_narrow_in_rsp_t [2:0][NrNarrowMasters-1:0] narrow_slv_rsp;
  tr_wide_in_req_t   [2:0][NrWideMasters-1:0]   wide_slv_req;
  tr_wide_in_rsp_t   [2:0][NrWideMasters-1:0]   wide_slv_rsp;

  // CoreReq. Atomics are supported only to the TCDM, which the cores reach without this
  // crossbar: the atop field is tied to zero.
  p_narrow_in_req_t   core_req;
  p_narrow_in_resp_t  core_rsp;
  rel_narrow_in_req_t rel_core_req;
  rel_narrow_in_rsp_t rel_core_rsp;
  tr_narrow_in_req_t  [2:0] raw_core_req;

  always_comb begin
    core_req         = core_req_i;
    core_req.aw.atop = '0;
  end
  assign core_rsp_o = core_rsp;

  rel_axi_mgr_codec #(
    .aw_chan_t(p_narrow_in_aw_chan_t),
    .w_chan_t (p_narrow_in_w_chan_t),
    .b_chan_t (p_narrow_in_b_chan_t),
    .ar_chan_t(p_narrow_in_ar_chan_t),
    .r_chan_t (p_narrow_in_r_chan_t),
    .req_t    (p_narrow_in_req_t),
    .rsp_t    (p_narrow_in_resp_t),
    .rel_req_t(rel_narrow_in_req_t),
    .rel_rsp_t(rel_narrow_in_rsp_t),
    .Layout   (NarrowInLayout)
  ) i_core_codec (
    .req_i    (core_req),
    .rsp_o    (core_rsp),
    .rel_req_o(rel_core_req),
    .rel_rsp_i(rel_core_rsp),
    .ce_o     (codec_ce[PortCore]),
    .ue_o     (codec_ue[PortCore])
  );

  rel_mgr_ingress #(
    .AddrWidth  (AddrWidth),
    .IdWidth    (NarrowIdWidthIn),
    .DataWidth  (NarrowDataWidth),
    .UserWidth  (UserWidth),
    .aw_chan_t  (p_narrow_in_aw_chan_t),
    .w_chan_t   (p_narrow_in_w_chan_t),
    .b_chan_t   (p_narrow_in_b_chan_t),
    .ar_chan_t  (p_narrow_in_ar_chan_t),
    .r_chan_t   (p_narrow_in_r_chan_t),
    .req_t      (tr_narrow_in_req_t),
    .rsp_t      (tr_narrow_in_rsp_t),
    .tr_w_chan_t(tr_narrow_w_chan_t),
    .tr_r_chan_t(tr_narrow_in_r_chan_t),
    .rel_req_t  (rel_narrow_in_req_t),
    .rel_rsp_t  (rel_narrow_in_rsp_t),
    .DecodeAx   (1'b1)
  ) i_core_ingress (
    .rel_req_i  (rel_core_req),
    .rel_rsp_o  (rel_core_rsp),
    .req_o      (raw_core_req),
    .rsp_i      ({narrow_slv_rsp[2][CoreReq], narrow_slv_rsp[1][CoreReq],
                  narrow_slv_rsp[0][CoreReq]}),
    .aw_cw_o    (),
    .ar_cw_o    (),
    .fault_o    (port_fault[PortCore]),
    .domain_ue_o(port_ue[PortCore]),
    .hs_mm_o    (port_hs_mm[PortCore])
  );
  for (genvar d = 0; d < 3; d++) begin : gen_core_domain
    assign narrow_slv_req[d][CoreReq] = raw_core_req[d];
  end
  assign port_tx_fault[PortCore] = '0;

  // SDMAMst and ICache
  for (genvar i = 0; i < 2; i++) begin : gen_wide_mgr
    localparam int unsigned Idx  = i == 0 ? SDMAMst : ICache;
    localparam int unsigned Port = i == 0 ? PortSdma : PortICache;
    p_wide_in_req_t   req;
    p_wide_in_resp_t  rsp;
    rel_wide_in_req_t rel_req;
    rel_wide_in_rsp_t rel_rsp;
    tr_wide_in_req_t  [2:0] raw_req;

    if (i == 0) begin : gen_sdma
      assign req        = sdma_req_i;
      assign sdma_rsp_o = rsp;
    end else begin : gen_icache
      assign req          = icache_req_i;
      assign icache_rsp_o = rsp;
    end

    rel_axi_mgr_codec #(
      .aw_chan_t(p_wide_in_aw_chan_t),
      .w_chan_t (p_wide_in_w_chan_t),
      .b_chan_t (p_wide_in_b_chan_t),
      .ar_chan_t(p_wide_in_ar_chan_t),
      .r_chan_t (p_wide_in_r_chan_t),
      .req_t    (p_wide_in_req_t),
      .rsp_t    (p_wide_in_resp_t),
      .rel_req_t(rel_wide_in_req_t),
      .rel_rsp_t(rel_wide_in_rsp_t),
      .Layout   (WideInLayout)
    ) i_codec (
      .req_i    (req),
      .rsp_o    (rsp),
      .rel_req_o(rel_req),
      .rel_rsp_i(rel_rsp),
      .ce_o     (codec_ce[Port]),
      .ue_o     (codec_ue[Port])
    );

    rel_mgr_ingress #(
      .AddrWidth  (AddrWidth),
      .IdWidth    (WideIdWidthIn),
      .DataWidth  (WideDataWidth),
      .UserWidth  (UserWidth),
      .aw_chan_t  (p_wide_in_aw_chan_t),
      .w_chan_t   (p_wide_in_w_chan_t),
      .b_chan_t   (p_wide_in_b_chan_t),
      .ar_chan_t  (p_wide_in_ar_chan_t),
      .r_chan_t   (p_wide_in_r_chan_t),
      .req_t      (tr_wide_in_req_t),
      .rsp_t      (tr_wide_in_rsp_t),
      .tr_w_chan_t(tr_wide_w_chan_t),
      .tr_r_chan_t(tr_wide_in_r_chan_t),
      .rel_req_t  (rel_wide_in_req_t),
      .rel_rsp_t  (rel_wide_in_rsp_t),
      .DecodeAx   (1'b1)
    ) i_ingress (
      .rel_req_i  (rel_req),
      .rel_rsp_o  (rel_rsp),
      .req_o      (raw_req),
      .rsp_i      ({wide_slv_rsp[2][Idx], wide_slv_rsp[1][Idx], wide_slv_rsp[0][Idx]}),
      .aw_cw_o    (),
      .ar_cw_o    (),
      .fault_o    (port_fault[Port]),
      .domain_ue_o(port_ue[Port]),
      .hs_mm_o    (port_hs_mm[Port])
    );
    for (genvar d = 0; d < 3; d++) begin : gen_domain
      assign wide_slv_req[d][Idx] = raw_req[d];
    end
    assign port_tx_fault[Port] = '0;
  end

  //////////////////////////////////////////
  // In: interconnect to narrow crossbar  //
  //////////////////////////////////////////

  tr_ext_in_req_t    [2:0] raw_ext_in_req;
  tr_ext_in_rsp_t    [2:0] raw_ext_in_rsp;
  tr_narrow_in_req_t [2:0] raw_ser_req, raw_in_req;
  tr_narrow_in_rsp_t [2:0] raw_ser_rsp;

  rel_pkg::fault_t [2:0] in_serialize_fault;
  logic                  in_serialize_mm, in_cut_mm;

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
    .fault_o    (port_fault[PortExtIn]),
    .domain_ue_o(port_ue[PortExtIn]),
    .hs_mm_o    (port_hs_mm[PortExtIn])
  );
  assign codec_ce[PortExtIn]      = 1'b0;
  assign codec_ue[PortExtIn]      = 1'b0;
  assign port_tx_fault[PortExtIn] = '0;

  rel_raw_axi_id_serialize #(
    .AxiSlvPortIdWidth     (ExtIdWidthIn),
    .AxiSlvPortMaxTxns     (ExtMaxTrans),
    .AxiMstPortIdWidth     (NarrowIdWidthIn),
    .AxiMstPortMaxUniqIds  (2 ** NarrowIdWidthIn),
    .AxiMstPortMaxTxnsPerId(ExtMaxTrans),
    .AxiAddrWidth          (AddrWidth),
    .AxiDataWidth          (NarrowDataWidth),
    .AxiUserWidth          (UserWidth),
    .AtopSupport           (1'b0),
    .slv_req_t             (tr_ext_in_req_t),
    .slv_resp_t            (tr_ext_in_rsp_t),
    .mst_req_t             (tr_narrow_in_req_t),
    .mst_resp_t            (tr_narrow_in_rsp_t),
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
    .aw_chan_t  (p_narrow_in_aw_chan_t),
    .w_chan_t   (tr_narrow_w_chan_t),
    .b_chan_t   (p_narrow_in_b_chan_t),
    .ar_chan_t  (p_narrow_in_ar_chan_t),
    .r_chan_t   (tr_narrow_in_r_chan_t),
    .axi_req_t  (tr_narrow_in_req_t),
    .axi_resp_t (tr_narrow_in_rsp_t),
    .PayloadCode(1'b1)
  ) i_in_cut (
    .scrub_i   (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i (raw_ser_req),
    .slv_resp_o(raw_ser_rsp),
    .mst_req_o (raw_in_req),
    .mst_resp_i({narrow_slv_rsp[2][SoCDMAIn], narrow_slv_rsp[1][SoCDMAIn],
                 narrow_slv_rsp[0][SoCDMAIn]}),
    .rel_mm_o  (in_cut_mm)
  );

  // The atop field is tied to zero at the crossbar inputs, as for CoreReq
  for (genvar d = 0; d < 3; d++) begin : gen_in_domain
    always_comb begin
      narrow_slv_req[d][SoCDMAIn]         = raw_in_req[d];
      narrow_slv_req[d][SoCDMAIn].aw.atop = '0;
    end
  end

  /////////////////////
  // Narrow crossbar //
  /////////////////////

  tr_narrow_in_req_t  [2:0][NrNarrowSlaves-1:0][NrNarrowMasters-1:0] narrow_xbar_req;
  tr_narrow_in_rsp_t  [2:0][NrNarrowSlaves-1:0][NrNarrowMasters-1:0] narrow_xbar_rsp;
  tr_narrow_out_req_t [NrNarrowSlaves-1:0][2:0]                      narrow_mst_req;
  tr_narrow_out_rsp_t [NrNarrowSlaves-1:0][2:0]                      narrow_mst_rsp;

  rel_pkg::fault_t [2:0]                narrow_xbar_fault;
  logic                                 narrow_xbar_mm;
  logic            [NrNarrowSlaves-1:0] narrow_mux_mm;

  rel_raw_axi_xbar_unmuxed #(
    .Cfg        (NarrowXbarCfg),
    .ATOPs      (1'b0),
    .aw_chan_t  (p_narrow_in_aw_chan_t),
    .w_chan_t   (tr_narrow_w_chan_t),
    .b_chan_t   (p_narrow_in_b_chan_t),
    .ar_chan_t  (p_narrow_in_ar_chan_t),
    .r_chan_t   (tr_narrow_in_r_chan_t),
    .req_t      (tr_narrow_in_req_t),
    .resp_t     (tr_narrow_in_rsp_t),
    .rule_t     (xbar_rule_t),
    .PayloadCode(1'b1),
    .Layout     (NarrowInLayout)
  ) i_narrow_xbar (
    .scrub_i              (scrub),
    .clk_i,
    .rst_ni,
    .test_i               ('0),
    .slv_ports_req_i      (narrow_slv_req),
    .slv_ports_resp_o     (narrow_slv_rsp),
    .mst_ports_req_o      (narrow_xbar_req),
    .mst_ports_resp_i     (narrow_xbar_rsp),
    .addr_map_i           (narrow_dom_rules),
    .en_default_mst_port_i('1),
    .default_mst_port_i   (narrow_default_port),
    .aw_cw_i              ('0),
    .ar_cw_i              ('0),
    .aw_cw_o              (),
    .ar_cw_o              (),
    .domain_fault_o       (narrow_xbar_fault),
    .rel_mm_o             (narrow_xbar_mm)
  );

  for (genvar j = 0; j < NrNarrowSlaves; j++) begin : gen_narrow_mux
    rel_raw_axi_mux #(
      .SlvAxiIDWidth(NarrowIdWidthIn),
      .slv_aw_chan_t(p_narrow_in_aw_chan_t),
      .mst_aw_chan_t(p_narrow_out_aw_chan_t),
      .w_chan_t     (tr_narrow_w_chan_t),
      .slv_b_chan_t (p_narrow_in_b_chan_t),
      .mst_b_chan_t (p_narrow_out_b_chan_t),
      .slv_ar_chan_t(p_narrow_in_ar_chan_t),
      .mst_ar_chan_t(p_narrow_out_ar_chan_t),
      .slv_r_chan_t (tr_narrow_in_r_chan_t),
      .mst_r_chan_t (tr_narrow_out_r_chan_t),
      .slv_req_t    (tr_narrow_in_req_t),
      .slv_resp_t   (tr_narrow_in_rsp_t),
      .mst_req_t    (tr_narrow_out_req_t),
      .mst_resp_t   (tr_narrow_out_rsp_t),
      .NoSlvPorts   (NrNarrowMasters),
      .MaxWTrans    (NarrowXbarCfg.MaxSlvTrans),
      .FallThrough  (NarrowXbarCfg.FallThrough),
      .SpillAw      (NarrowXbarCfg.LatencyMode[4]),
      .SpillW       (NarrowXbarCfg.LatencyMode[3]),
      .SpillB       (NarrowXbarCfg.LatencyMode[2]),
      .SpillAr      (NarrowXbarCfg.LatencyMode[1]),
      .SpillR       (NarrowXbarCfg.LatencyMode[0]),
      .PayloadCode  (1'b1),
      .SharedWrite  (1'b1),
      .InLayout     (NarrowInLayout)
    ) i_mux (
      .scrub_i    (scrub),
      .clk_i,
      .rst_ni,
      .test_i     ('0),
      .slv_reqs_i ({narrow_xbar_req[2][j], narrow_xbar_req[1][j], narrow_xbar_req[0][j]}),
      .slv_resps_o({narrow_xbar_rsp[2][j], narrow_xbar_rsp[1][j], narrow_xbar_rsp[0][j]}),
      .mst_req_o  (narrow_mst_req[j]),
      .mst_resp_i (narrow_mst_rsp[j]),
      .aw_cw_i    ('0),
      .ar_cw_i    ('0),
      .aw_cw_o    (),
      .ar_cw_o    (),
      .rel_mm_o   (narrow_mux_mm[j])
    );
  end

  // TCDM, ClusterPeripherals and ClusterRas leave the domains
  p_narrow_out_req_t  [NrNarrowSlaves-1:0] narrow_out_req;
  p_narrow_out_resp_t [NrNarrowSlaves-1:0] narrow_out_rsp;

  for (genvar j = 0; j < NrNarrowSlaves; j++) begin : gen_narrow_sbr
    if (j != SoC) begin : gen_port
      localparam int unsigned Port = j == TCDM ? PortTcdm :
                                     j == ClusterPeripherals ? PortPeriph : PortRas;
      rel_narrow_out_req_t rel_req;
      rel_narrow_out_rsp_t rel_rsp;

      logic [rel_pkg::cw_width(NarrowOutLayout.aw)-1:0] aw_cw;
      logic [rel_pkg::cw_width(NarrowOutLayout.ar)-1:0] ar_cw;
      rel_port_tx #(
        .Layout(NarrowOutLayout.aw)
      ) i_aw_encode (
        .data_i ({narrow_mst_req[j][2].aw, narrow_mst_req[j][1].aw, narrow_mst_req[j][0].aw}),
        .cw_o   (aw_cw),
        .fault_o(port_tx_fault[Port][0])
      );
      rel_port_tx #(
        .Layout(NarrowOutLayout.ar)
      ) i_ar_encode (
        .data_i ({narrow_mst_req[j][2].ar, narrow_mst_req[j][1].ar, narrow_mst_req[j][0].ar}),
        .cw_o   (ar_cw),
        .fault_o(port_tx_fault[Port][1])
      );

      rel_sbr_egress #(
        .DataWidth  (NarrowDataWidth),
        .UserWidth  (UserWidth),
        .aw_chan_t  (p_narrow_out_aw_chan_t),
        .w_chan_t   (p_narrow_out_w_chan_t),
        .b_chan_t   (p_narrow_out_b_chan_t),
        .ar_chan_t  (p_narrow_out_ar_chan_t),
        .r_chan_t   (p_narrow_out_r_chan_t),
        .req_t      (tr_narrow_out_req_t),
        .rsp_t      (tr_narrow_out_rsp_t),
        .tr_w_chan_t(tr_narrow_w_chan_t),
        .tr_r_chan_t(tr_narrow_out_r_chan_t),
        .rel_req_t  (rel_narrow_out_req_t),
        .rel_rsp_t  (rel_narrow_out_rsp_t)
      ) i_egress (
        .req_i      (narrow_mst_req[j]),
        .rsp_o      (narrow_mst_rsp[j]),
        .aw_cw_i    (aw_cw),
        .ar_cw_i    (ar_cw),
        .rel_req_o  (rel_req),
        .rel_rsp_i  (rel_rsp),
        .fault_o    (port_fault[Port]),
        .domain_ue_o(port_ue[Port]),
        .hs_mm_o    (port_hs_mm[Port])
      );

      rel_axi_sbr_codec #(
        .aw_chan_t(p_narrow_out_aw_chan_t),
        .w_chan_t (p_narrow_out_w_chan_t),
        .b_chan_t (p_narrow_out_b_chan_t),
        .ar_chan_t(p_narrow_out_ar_chan_t),
        .r_chan_t (p_narrow_out_r_chan_t),
        .req_t    (p_narrow_out_req_t),
        .rsp_t    (p_narrow_out_resp_t),
        .rel_req_t(rel_narrow_out_req_t),
        .rel_rsp_t(rel_narrow_out_rsp_t),
        .Layout   (NarrowOutLayout)
      ) i_codec (
        .rel_req_i(rel_req),
        .rel_rsp_o(rel_rsp),
        .req_o    (narrow_out_req[j]),
        .rsp_i    (narrow_out_rsp[j]),
        .ce_o     (codec_ce[Port]),
        .ue_o     (codec_ue[Port])
      );
    end else begin : gen_soc
      assign narrow_out_req[j] = '0;
    end
  end

  assign tcdm_req_o                         = narrow_out_req[TCDM];
  assign narrow_out_rsp[TCDM]               = tcdm_rsp_i;
  assign periph_req_o                       = narrow_out_req[ClusterPeripherals];
  assign narrow_out_rsp[ClusterPeripherals] = periph_rsp_i;
  assign ras_req_o                          = narrow_out_req[ClusterRas];
  assign narrow_out_rsp[ClusterRas]         = ras_rsp_i;
  assign narrow_out_rsp[SoC]                = '0;

  /////////////////////
  // SoC port bridge //
  /////////////////////

  tr_soc_req_t     [2:0] soc_req;
  tr_soc_rsp_t     [2:0] soc_rsp;
  tr_wide_in_req_t [2:0] soc_wide_req;
  logic                  soc_remap_mm, soc_upsize_mm;

  rel_raw_axi_id_remap #(
    .AxiSlvPortIdWidth   (NarrowIdWidthOut),
    .AxiSlvPortMaxUniqIds(1),
    .AxiMaxTxnsPerId     (1),
    .AxiMstPortIdWidth   (WideIdWidthIn),
    .slv_req_t           (tr_narrow_out_req_t),
    .slv_resp_t          (tr_narrow_out_rsp_t),
    .mst_req_t           (tr_soc_req_t),
    .mst_resp_t          (tr_soc_rsp_t)
  ) i_soc_id_remap (
    .scrub_i   (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i (narrow_mst_req[SoC]),
    .slv_resp_o(narrow_mst_rsp[SoC]),
    .mst_req_o (soc_req),
    .mst_resp_i(soc_rsp),
    .rel_mm_o  (soc_remap_mm)
  );

  rel_raw_axi_dw_upsizer #(
    .AxiMaxReads        (2),
    .AxiSlvPortDataWidth(NarrowDataWidth),
    .AxiMstPortDataWidth(WideDataWidth),
    .AxiAddrWidth       (AddrWidth),
    .AxiIdWidth         (WideIdWidthIn),
    .aw_chan_t          (p_wide_in_aw_chan_t),
    .mst_w_chan_t       (tr_wide_w_chan_t),
    .slv_w_chan_t       (tr_narrow_w_chan_t),
    .b_chan_t           (p_wide_in_b_chan_t),
    .ar_chan_t          (p_wide_in_ar_chan_t),
    .mst_r_chan_t       (tr_wide_in_r_chan_t),
    .slv_r_chan_t       (tr_soc_r_chan_t),
    .axi_mst_req_t      (tr_wide_in_req_t),
    .axi_mst_resp_t     (tr_wide_in_rsp_t),
    .axi_slv_req_t      (tr_soc_req_t),
    .axi_slv_resp_t     (tr_soc_rsp_t),
    .PayloadCode        (1'b1)
  ) i_soc_dw_upsize (
    .scrub_i   (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i (soc_req),
    .slv_resp_o(soc_rsp),
    .mst_req_o (soc_wide_req),
    .mst_resp_i({wide_slv_rsp[2][CoreReqWide], wide_slv_rsp[1][CoreReqWide],
                 wide_slv_rsp[0][CoreReqWide]}),
    .rel_mm_o  (soc_upsize_mm)
  );
  for (genvar d = 0; d < 3; d++) begin : gen_soc_domain
    assign wide_slv_req[d][CoreReqWide] = soc_wide_req[d];
  end

  ///////////////////
  // Wide crossbar //
  ///////////////////

  tr_wide_in_req_t  [2:0][NrWideSlaves-1:0][NrWideMasters-1:0] wide_xbar_req;
  tr_wide_in_rsp_t  [2:0][NrWideSlaves-1:0][NrWideMasters-1:0] wide_xbar_rsp;
  tr_wide_out_req_t [NrWideSlaves-1:0][2:0]                    wide_mst_req;
  tr_wide_out_rsp_t [NrWideSlaves-1:0][2:0]                    wide_mst_rsp;

  rel_pkg::fault_t [2:0]              wide_xbar_fault;
  logic                               wide_xbar_mm;
  logic            [NrWideSlaves-1:0] wide_mux_mm;

  rel_raw_axi_xbar_unmuxed #(
    .Cfg        (WideXbarCfg),
    .ATOPs      (1'b0),
    .aw_chan_t  (p_wide_in_aw_chan_t),
    .w_chan_t   (tr_wide_w_chan_t),
    .b_chan_t   (p_wide_in_b_chan_t),
    .ar_chan_t  (p_wide_in_ar_chan_t),
    .r_chan_t   (tr_wide_in_r_chan_t),
    .req_t      (tr_wide_in_req_t),
    .resp_t     (tr_wide_in_rsp_t),
    .rule_t     (xbar_rule_t),
    .PayloadCode(1'b1),
    .Layout     (WideInLayout)
  ) i_wide_xbar (
    .scrub_i              (scrub),
    .clk_i,
    .rst_ni,
    .test_i               ('0),
    .slv_ports_req_i      (wide_slv_req),
    .slv_ports_resp_o     (wide_slv_rsp),
    .mst_ports_req_o      (wide_xbar_req),
    .mst_ports_resp_i     (wide_xbar_rsp),
    .addr_map_i           (wide_dom_rules),
    .en_default_mst_port_i('1),
    .default_mst_port_i   (wide_default_port),
    .aw_cw_i              ('0),
    .ar_cw_i              ('0),
    .aw_cw_o              (),
    .ar_cw_o              (),
    .domain_fault_o       (wide_xbar_fault),
    .rel_mm_o             (wide_xbar_mm)
  );

  for (genvar j = 0; j < NrWideSlaves; j++) begin : gen_wide_mux
    rel_raw_axi_mux #(
      .SlvAxiIDWidth(WideIdWidthIn),
      .slv_aw_chan_t(p_wide_in_aw_chan_t),
      .mst_aw_chan_t(p_wide_out_aw_chan_t),
      .w_chan_t     (tr_wide_w_chan_t),
      .slv_b_chan_t (p_wide_in_b_chan_t),
      .mst_b_chan_t (p_wide_out_b_chan_t),
      .slv_ar_chan_t(p_wide_in_ar_chan_t),
      .mst_ar_chan_t(p_wide_out_ar_chan_t),
      .slv_r_chan_t (tr_wide_in_r_chan_t),
      .mst_r_chan_t (tr_wide_out_r_chan_t),
      .slv_req_t    (tr_wide_in_req_t),
      .slv_resp_t   (tr_wide_in_rsp_t),
      .mst_req_t    (tr_wide_out_req_t),
      .mst_resp_t   (tr_wide_out_rsp_t),
      .NoSlvPorts   (NrWideMasters),
      .MaxWTrans    (WideXbarCfg.MaxSlvTrans),
      .FallThrough  (WideXbarCfg.FallThrough),
      .SpillAw      (WideXbarCfg.LatencyMode[4]),
      .SpillW       (WideXbarCfg.LatencyMode[3]),
      .SpillB       (WideXbarCfg.LatencyMode[2]),
      .SpillAr      (WideXbarCfg.LatencyMode[1]),
      .SpillR       (WideXbarCfg.LatencyMode[0]),
      .PayloadCode  (1'b1),
      .SharedWrite  (1'b1),
      .InLayout     (WideInLayout)
    ) i_mux (
      .scrub_i    (scrub),
      .clk_i,
      .rst_ni,
      .test_i     ('0),
      .slv_reqs_i ({wide_xbar_req[2][j], wide_xbar_req[1][j], wide_xbar_req[0][j]}),
      .slv_resps_o({wide_xbar_rsp[2][j], wide_xbar_rsp[1][j], wide_xbar_rsp[0][j]}),
      .mst_req_o  (wide_mst_req[j]),
      .mst_resp_i (wide_mst_rsp[j]),
      .aw_cw_i    ('0),
      .ar_cw_i    ('0),
      .aw_cw_o    (),
      .ar_cw_o    (),
      .rel_mm_o   (wide_mux_mm[j])
    );
  end

  // TCDMDMA and BootROM leave the domains
  p_wide_out_req_t  [NrWideSlaves-1:0] wide_out_req;
  p_wide_out_resp_t [NrWideSlaves-1:0] wide_out_rsp;

  for (genvar j = 0; j < NrWideSlaves; j++) begin : gen_wide_sbr
    if (j != SoCDMAOut) begin : gen_port
      localparam int unsigned Port = j == TCDMDMA ? PortTcdmDma : PortBootRom;
      rel_wide_out_req_t rel_req;
      rel_wide_out_rsp_t rel_rsp;

      logic [rel_pkg::cw_width(WideOutLayout.aw)-1:0] aw_cw;
      logic [rel_pkg::cw_width(WideOutLayout.ar)-1:0] ar_cw;
      rel_port_tx #(
        .Layout(WideOutLayout.aw)
      ) i_aw_encode (
        .data_i ({wide_mst_req[j][2].aw, wide_mst_req[j][1].aw, wide_mst_req[j][0].aw}),
        .cw_o   (aw_cw),
        .fault_o(port_tx_fault[Port][0])
      );
      rel_port_tx #(
        .Layout(WideOutLayout.ar)
      ) i_ar_encode (
        .data_i ({wide_mst_req[j][2].ar, wide_mst_req[j][1].ar, wide_mst_req[j][0].ar}),
        .cw_o   (ar_cw),
        .fault_o(port_tx_fault[Port][1])
      );

      rel_sbr_egress #(
        .DataWidth  (WideDataWidth),
        .UserWidth  (UserWidth),
        .aw_chan_t  (p_wide_out_aw_chan_t),
        .w_chan_t   (p_wide_out_w_chan_t),
        .b_chan_t   (p_wide_out_b_chan_t),
        .ar_chan_t  (p_wide_out_ar_chan_t),
        .r_chan_t   (p_wide_out_r_chan_t),
        .req_t      (tr_wide_out_req_t),
        .rsp_t      (tr_wide_out_rsp_t),
        .tr_w_chan_t(tr_wide_w_chan_t),
        .tr_r_chan_t(tr_wide_out_r_chan_t),
        .rel_req_t  (rel_wide_out_req_t),
        .rel_rsp_t  (rel_wide_out_rsp_t)
      ) i_egress (
        .req_i      (wide_mst_req[j]),
        .rsp_o      (wide_mst_rsp[j]),
        .aw_cw_i    (aw_cw),
        .ar_cw_i    (ar_cw),
        .rel_req_o  (rel_req),
        .rel_rsp_i  (rel_rsp),
        .fault_o    (port_fault[Port]),
        .domain_ue_o(port_ue[Port]),
        .hs_mm_o    (port_hs_mm[Port])
      );

      rel_axi_sbr_codec #(
        .aw_chan_t(p_wide_out_aw_chan_t),
        .w_chan_t (p_wide_out_w_chan_t),
        .b_chan_t (p_wide_out_b_chan_t),
        .ar_chan_t(p_wide_out_ar_chan_t),
        .r_chan_t (p_wide_out_r_chan_t),
        .req_t    (p_wide_out_req_t),
        .rsp_t    (p_wide_out_resp_t),
        .rel_req_t(rel_wide_out_req_t),
        .rel_rsp_t(rel_wide_out_rsp_t),
        .Layout   (WideOutLayout)
      ) i_codec (
        .rel_req_i(rel_req),
        .rel_rsp_o(rel_rsp),
        .req_o    (wide_out_req[j]),
        .rsp_i    (wide_out_rsp[j]),
        .ce_o     (codec_ce[Port]),
        .ue_o     (codec_ue[Port])
      );
    end else begin : gen_ext
      assign wide_out_req[j] = '0;
    end
  end

  assign tcdm_dma_req_o        = wide_out_req[TCDMDMA];
  assign wide_out_rsp[TCDMDMA] = tcdm_dma_rsp_i;
  assign bootrom_req_o         = wide_out_req[BootROM];
  assign wide_out_rsp[BootROM] = bootrom_rsp_i;
  assign wide_out_rsp[SoCDMAOut] = '0;

  ////////////////////////////////////////
  // Out: wide crossbar to interconnect //
  ////////////////////////////////////////

  tr_wide_out_req_t [2:0] raw_out_req;
  tr_wide_out_rsp_t [2:0] raw_out_rsp;
  tr_ext_out_req_t  [2:0] raw_ext_out_req;
  tr_ext_out_rsp_t  [2:0] raw_ext_out_rsp;
  logic                   out_cut_mm;

  rel_raw_axi_cut #(
    .Bypass     (!RegisterExt),
    .aw_chan_t  (p_wide_out_aw_chan_t),
    .w_chan_t   (tr_wide_w_chan_t),
    .b_chan_t   (p_wide_out_b_chan_t),
    .ar_chan_t  (p_wide_out_ar_chan_t),
    .r_chan_t   (tr_wide_out_r_chan_t),
    .axi_req_t  (tr_wide_out_req_t),
    .axi_resp_t (tr_wide_out_rsp_t),
    .PayloadCode(1'b1)
  ) i_out_cut (
    .scrub_i   (scrub),
    .clk_i,
    .rst_ni,
    .slv_req_i (wide_mst_req[SoCDMAOut]),
    .slv_resp_o(wide_mst_rsp[SoCDMAOut]),
    .mst_req_o (raw_out_req),
    .mst_resp_i(raw_out_rsp),
    .rel_mm_o  (out_cut_mm)
  );

  // The prepended ID bits are zero, as in the axi_iw_converter it replaces
  logic [2:0][ExtIdWidthOut-WideIdWidthOut-1:0] out_pre_id;
  assign out_pre_id = '0;

  rel_raw_axi_id_prepend #(
    .NoBus            (1),
    .AxiIdWidthSlvPort(WideIdWidthOut),
    .AxiIdWidthMstPort(ExtIdWidthOut),
    .slv_aw_chan_t    (p_wide_out_aw_chan_t),
    .slv_w_chan_t     (tr_wide_w_chan_t),
    .slv_b_chan_t     (p_wide_out_b_chan_t),
    .slv_ar_chan_t    (p_wide_out_ar_chan_t),
    .slv_r_chan_t     (tr_wide_out_r_chan_t),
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
    .fault_o(port_tx_fault[PortExtOut][0])
  );
  rel_port_tx #(
    .Layout(ExtOutLayout.ar)
  ) i_out_ar_encode (
    .data_i ({raw_ext_out_req[2].ar, raw_ext_out_req[1].ar, raw_ext_out_req[0].ar}),
    .cw_o   (out_ar_cw),
    .fault_o(port_tx_fault[PortExtOut][1])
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
    .fault_o    (port_fault[PortExtOut]),
    .domain_ue_o(port_ue[PortExtOut]),
    .hs_mm_o    (port_hs_mm[PortExtOut])
  );
  assign codec_ce[PortExtOut] = 1'b0;
  assign codec_ue[PortExtOut] = 1'b0;

  ////////////
  // Faults //
  ////////////

  // Not reported yet (later through spatz_ras). Without injected faults none may rise.
`ifndef SYNTHESIS
  rel_pkg::fault_t fault, fault_q;
  always_comb begin
    fault = '0;
    for (int unsigned p = 0; p < NumPorts; p++) begin
      fault |= port_fault[p] | port_tx_fault[p][0] | port_tx_fault[p][1];
    end
    for (int unsigned d = 0; d < 3; d++) begin
      fault |= in_serialize_fault[d] | narrow_xbar_fault[d] | wide_xbar_fault[d];
    end
    fault.ecc_ce |= |codec_ce;
    fault.ecc_ue |= (|codec_ue) | (|port_ue);
    fault.tmr_mm |= (|port_hs_mm) | in_serialize_mm | in_cut_mm | narrow_xbar_mm |
                    (|narrow_mux_mm) | soc_remap_mm | soc_upsize_mm | wide_xbar_mm |
                    (|wide_mux_mm) | out_cut_mm;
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
