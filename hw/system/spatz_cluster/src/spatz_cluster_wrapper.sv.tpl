// Copyright 2021 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

${disclaimer}

<%def name="core_cfg(prop)">\
  % for c in cfg['cores']:
${c[prop]}${', ' if not loop.last else ''}\
  % endfor
</%def>\

<%def name="core_cfg_flat(prop)">\
${cfg['nr_cores']}'b\
  % for c in cfg['cores'][::-1]:
${int(c[prop])}\
  % endfor
</%def>\

<%def name="core_isa(isa)">\
${cfg['nr_cores']}'b\
  % for c in cfg['cores'][::-1]:
${int(getattr(c['isa_parsed'], isa))}\
  % endfor
</%def>\

`include "axi/typedef.svh"
`include "rel_axi/typedef.svh"

// verilog_lint: waive-start package-filename
package ${cfg['pkg_name']};

  ///////////
  //  AXI  //
  ///////////

  // AXI Data Width
  localparam int unsigned SpatzAxiDataWidth = ${cfg['dma_data_width']};
  localparam int unsigned SpatzAxiStrbWidth = SpatzAxiDataWidth / 8;
  // AXI Address Width
  localparam int unsigned SpatzAxiAddrWidth = ${cfg['addr_width']};
  // AXI ID Width
  localparam int unsigned SpatzAxiIdInWidth = ${cfg['id_width_in']};
  localparam int unsigned SpatzAxiIdOutWidth = ${cfg['id_width_out']};
  // relaxi input port: ID width before the serializer and its outstanding transactions
  localparam int unsigned SpatzAxiIdExtInWidth = ${cfg['ext_id_width_in']};
  localparam int unsigned SpatzExtMaxTrans = ${cfg['ext_max_trans']};

  // AXI User Width
  localparam int unsigned SpatzAxiUserWidth = ${cfg['user_width']};

  // Narrow AXI Data width
  localparam int unsigned SpatzNarrowAxiDataWidth = ${cfg['data_width']};

  typedef logic [SpatzAxiDataWidth-1:0] axi_data_t;
  typedef logic [SpatzAxiStrbWidth-1:0] axi_strb_t;
  typedef logic [SpatzAxiAddrWidth-1:0] axi_addr_t;
  typedef logic [SpatzAxiIdInWidth-1:0] axi_id_in_t;
  typedef logic [SpatzAxiIdOutWidth-1:0] axi_id_out_t;
  typedef logic [SpatzAxiIdExtInWidth-1:0] axi_id_ext_in_t;
  typedef logic [SpatzAxiUserWidth-1:0] axi_user_t;

  typedef logic [SpatzNarrowAxiDataWidth-1:0] narrow_axi_data_t;
  typedef logic [SpatzNarrowAxiDataWidth/8-1:0] narrow_axi_strb_t;

% if cfg['axi_cdc_enable']:
  localparam int unsigned SpatzLogDepth = 3;
  localparam int unsigned SpatzCdcSyncStages = 2;
  % if cfg['sw_rst_enable']:
  localparam int unsigned SpatzSyncStages = 3;
  % endif
% endif

  `AXI_TYPEDEF_ALL(spatz_axi_in, axi_addr_t, axi_id_in_t, narrow_axi_data_t, narrow_axi_strb_t, axi_user_t)
  `AXI_TYPEDEF_ALL(spatz_axi_out, axi_addr_t, axi_id_out_t, axi_data_t, axi_strb_t, axi_user_t)

  // The relaxi (rel_dora_interco) ports of the cluster
  `REL_AXI_TYPEDEF_ALL(spatz_rel_axi_in, axi_addr_t, axi_id_ext_in_t, narrow_axi_data_t, narrow_axi_strb_t, axi_user_t)
  `REL_AXI_TYPEDEF_ALL(spatz_rel_axi_out, axi_addr_t, axi_id_out_t, axi_data_t, axi_strb_t, axi_user_t)

  ////////////////////
  //  Spatz Cluster //
  ////////////////////

  localparam int unsigned NumCores = ${cfg['nr_cores']};

  localparam int unsigned ICacheLineWidth = ${cfg['icache']['cacheline']};
  localparam int unsigned ICacheLineCount = ${cfg['icache']['depth']};
  localparam int unsigned ICacheWays = ${cfg['icache']['ways']};

  localparam int unsigned TCDMStartAddr = ${to_sv_hex(cfg['cluster_base_addr'], cfg['addr_width'])};
  localparam int unsigned TCDMSize      = ${to_sv_hex(cfg['tcdm']['size'] * 1024, cfg['addr_width'])};
% if cfg['tcdm']['misalign']:
  localparam logic AddrMisalign =  1'b1; // 0-aligned, 1-misalign
%else:
  localparam logic AddrMisalign =  1'b0; // 0-aligned, 1-misalign
%endif
  localparam int unsigned PeriStartAddr = TCDMStartAddr + TCDMSize;

  localparam int unsigned BootAddr      = ${to_sv_hex(cfg['boot_addr'], cfg['addr_width'])};

  function automatic snitch_pma_pkg::rule_t [snitch_pma_pkg::NrMaxRules-1:0] get_cached_regions();
    automatic snitch_pma_pkg::rule_t [snitch_pma_pkg::NrMaxRules-1:0] cached_regions;
    cached_regions = '{default: '0};
% for i, cp in enumerate(cfg['pmas']['cached']):
    cached_regions[${i}] = '{base: ${to_sv_hex(cp[0], cfg['addr_width'])}, mask: ${to_sv_hex(cp[1], cfg['addr_width'])}};
% endfor
    return cached_regions;
  endfunction

  localparam snitch_pma_pkg::snitch_pma_t SnitchPMACfg = '{
      NrCachedRegionRules: ${len(cfg['pmas']['cached'])},
      CachedRegion: get_cached_regions(),
      default: 0
  };

  localparam fpnew_pkg::fpu_implementation_t FPUImplementation [NumCores] = '{
  % for c in cfg['cores']:
    '{
        PipeRegs: // FMA Block
                  '{
                    '{  ${cfg['timing']['lat_comp_fp32']}, // FP32
                        ${cfg['timing']['lat_comp_fp64']}, // FP64
                        ${cfg['timing']['lat_comp_fp16']}, // FP16
                        ${cfg['timing']['lat_comp_fp8']}, // FP8
                        ${cfg['timing']['lat_comp_fp16_alt']}, // FP16alt
                        ${cfg['timing']['lat_comp_fp8_alt']}  // FP8alt
                      },
                    '{1, 1, 1, 1, 1, 1},   // DIVSQRT
                    '{${cfg['timing']['lat_noncomp']},
                      ${cfg['timing']['lat_noncomp']},
                      ${cfg['timing']['lat_noncomp']},
                      ${cfg['timing']['lat_noncomp']},
                      ${cfg['timing']['lat_noncomp']},
                      ${cfg['timing']['lat_noncomp']}},   // NONCOMP
                    '{${cfg['timing']['lat_conv']},
                      ${cfg['timing']['lat_conv']},
                      ${cfg['timing']['lat_conv']},
                      ${cfg['timing']['lat_conv']},
                      ${cfg['timing']['lat_conv']},
                      ${cfg['timing']['lat_conv']}},   // CONV
                    '{${cfg['timing']['lat_sdotp']},
                      ${cfg['timing']['lat_sdotp']},
                      ${cfg['timing']['lat_sdotp']},
                      ${cfg['timing']['lat_sdotp']},
                      ${cfg['timing']['lat_sdotp']},
                      ${cfg['timing']['lat_sdotp']}}    // DOTP
                    },
        UnitTypes: '{'{fpnew_pkg::MERGED,
                       fpnew_pkg::MERGED,
                       fpnew_pkg::MERGED,
                       fpnew_pkg::MERGED,
                       fpnew_pkg::MERGED,
                       fpnew_pkg::MERGED},  // FMA
                    '{fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED}, // DIVSQRT
                    '{fpnew_pkg::PARALLEL,
                        fpnew_pkg::PARALLEL,
                        fpnew_pkg::PARALLEL,
                        fpnew_pkg::PARALLEL,
                        fpnew_pkg::PARALLEL,
                        fpnew_pkg::PARALLEL}, // NONCOMP
                    '{fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED},   // CONV
% if c["xfdotp"]:
                    '{fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED,
                        fpnew_pkg::MERGED}},  // DOTP
% else:
                    '{fpnew_pkg::DISABLED,
                        fpnew_pkg::DISABLED,
                        fpnew_pkg::DISABLED,
                        fpnew_pkg::DISABLED,
                        fpnew_pkg::DISABLED,
                        fpnew_pkg::DISABLED}}, // DOTP
% endif
        PipeConfig: fpnew_pkg::${cfg['timing']['fpu_pipe_config']}
    }${',\n' if not loop.last else '\n'}\
  % endfor
  };

endpackage
// verilog_lint: waive-stop package-filename

<%
  # The cluster ports are relaxi (rel_dora_interco) for the dora interconnect only: the plain AXI
  # isolation and clock domain crossing of the wrapper do not apply to them
  assert not cfg['axi_cdc_enable'] and not cfg['axi_isolate_enable'], \
      'axi_cdc_enable and axi_isolate_enable are not supported with the relaxi cluster ports'
%>\
module ${cfg['name']}_wrapper
 import ${cfg['pkg_name']}::*;
 import fpnew_pkg::fpu_implementation_t;
 import snitch_pma_pkg::snitch_pma_t;
 #(
  parameter int unsigned AxiAddrWidth  = ${cfg['pkg_name']}::SpatzAxiAddrWidth,
  parameter int unsigned AxiDataWidth  = ${cfg['pkg_name']}::SpatzAxiDataWidth,
  parameter int unsigned AxiUserWidth  = ${cfg['pkg_name']}::SpatzAxiUserWidth,
  parameter int unsigned AxiInIdWidth  = ${cfg['pkg_name']}::SpatzAxiIdInWidth,
  parameter int unsigned AxiOutIdWidth = ${cfg['pkg_name']}::SpatzAxiIdOutWidth,
  parameter int unsigned IwcAxiIdOutWidth = 3,
  parameter int unsigned AxiExtInIdWidth = ${cfg['pkg_name']}::SpatzAxiIdExtInWidth,
  parameter int unsigned ExtMaxTrans   = ${cfg['pkg_name']}::SpatzExtMaxTrans,

  parameter type axi_in_resp_t  = spatz_rel_axi_in_resp_t,
  parameter type axi_in_req_t   = spatz_rel_axi_in_req_t,
  parameter type axi_out_resp_t = spatz_rel_axi_out_resp_t,
  parameter type axi_out_req_t  = spatz_rel_axi_out_req_t
)(
  input  logic                clk_i,
  input  logic                rst_ni,
% if cfg['enable_debug']:
  input  logic [NumCores-1:0] debug_req_i,
% endif

  input  logic [NumCores-1:0] meip_i,
  input  logic [NumCores-1:0] mtip_i,
  input  logic [NumCores-1:0] msip_i,
% if not cfg['tie_ports']:
  input  logic [9:0]                    hart_base_id_i,
  input  logic [AxiAddrWidth-1:0]       cluster_base_addr_i,
  input  logic [AxiUserWidth-1:0]       axi_core_default_user_i,
% endif
  output logic                          cluster_probe_o,
  input  axi_in_req_t   axi_in_req_i,
  output axi_in_resp_t  axi_in_resp_o,
  output axi_out_req_t  axi_out_req_o,
  input  axi_out_resp_t axi_out_resp_i
);

  localparam int unsigned NumIntOutstandingLoads   [NumCores] = '{${core_cfg('num_int_outstanding_loads')}};
  localparam int unsigned NumIntOutstandingMem     [NumCores] = '{${core_cfg('num_int_outstanding_mem')}};
  localparam int unsigned NumSpatzOutstandingLoads [NumCores] = '{${core_cfg('num_spatz_outstanding_loads')}};
  localparam int unsigned NumSpatzFPUs             [NumCores] = '{default: ${cfg['n_fpu']}};
  localparam int unsigned NumSpatzIPUs             [NumCores] = '{default: ${cfg['n_ipu']}};
  localparam int unsigned NumSpatzTCDMPorts        [NumCores] = '{default: ${cfg['spatz_nports']}};

  // Spatz cluster under test.
  spatz_cluster #(
    .AxiAddrWidth (AxiAddrWidth),
    .AxiDataWidth (AxiDataWidth),
    .AxiIdWidthIn (AxiInIdWidth),
    .AxiIdWidthOut (IwcAxiIdOutWidth),
    .RelAxiIdWidthIn (AxiExtInIdWidth),
    .RelAxiMaxTrans (ExtMaxTrans),
    .RelAxiIdWidthOut (AxiOutIdWidth),
    .AxiUserWidth (AxiUserWidth),
    .NarrowAXIDataWidth (SpatzNarrowAxiDataWidth),
    .BootAddr (${to_sv_hex(cfg['boot_addr'], 32)}),
    .ClusterPeriphSize (${cfg['cluster_periph_size']}),
    .NrCores (${cfg['nr_cores']}),
    .TCDMDepth (${cfg['tcdm']['depth']}),
    .TCDMSize (TCDMSize),
    .NrBanks (${cfg['tcdm']['banks']}),
    .NumHyperBanks (${cfg['tcdm']['hyperbanks']}),
    .ICacheLineWidth (${cfg['pkg_name']}::ICacheLineWidth),
    .ICacheLineCount (${cfg['pkg_name']}::ICacheLineCount),
    .ICacheWays (${cfg['pkg_name']}::ICacheWays),
    .FPUImplementation (${cfg['pkg_name']}::FPUImplementation),
    .SnitchPMACfg (${cfg['pkg_name']}::SnitchPMACfg),
    .NumIntOutstandingLoads (NumIntOutstandingLoads),
    .NumIntOutstandingMem (NumIntOutstandingMem),
    .NumSpatzOutstandingLoads (NumSpatzOutstandingLoads),
    .NumSpatzFPUs (NumSpatzFPUs),
    .NumSpatzIPUs (NumSpatzIPUs),
    .NumSpatzTCDMPorts (NumSpatzTCDMPorts),
    .AddrMisalign (AddrMisalign),
    .axi_in_req_t (axi_in_req_t),
    .axi_in_resp_t (axi_in_resp_t),
    .axi_out_req_t (axi_out_req_t),
    .axi_out_resp_t (axi_out_resp_t),
    .Xdma (${core_cfg_flat('xdma')}),
    .DMAAxiReqFifoDepth (${cfg['dma_axi_req_fifo_depth']}),
    .DMAReqFifoDepth (${cfg['dma_req_fifo_depth']}),
    .RegisterOffloadRsp (${int(cfg['timing']['register_offload_rsp'])}),
    .RegisterCoreReq (${int(cfg['timing']['register_core_req'])}),
    .RegisterCoreRsp (${int(cfg['timing']['register_core_rsp'])}),
    .RegisterTCDMCuts (${int(cfg['timing']['register_tcdm_cuts'])}),
    .RegisterExt (${int(cfg['timing']['register_ext'])}),
    .XbarLatency (axi_pkg::${cfg['timing']['xbar_latency']}),
    .MaxMstTrans (${cfg['trans']}),
    .MaxSlvTrans (${cfg['trans']})
  ) i_cluster (
    .clk_i,
    .rst_ni,
% if cfg['enable_debug']:
    .debug_req_i,
% else:
    .debug_req_i ('0),
% endif
    .meip_i,
    .mtip_i,
    .msip_i,
% if cfg['tie_ports']:
    .hart_base_id_i (${to_sv_hex(cfg['cluster_base_hartid'], 10)}),
    .cluster_base_addr_i (${to_sv_hex(cfg['cluster_base_addr'], cfg['addr_width'])}),
    .axi_core_default_user_i (${to_sv_hex(cfg['cluster_default_axi_user'], cfg['user_width'])}),
% else:
    .hart_base_id_i,
    .cluster_base_addr_i,
    .axi_core_default_user_i,
% endif
    .cluster_probe_o,
    .ras_lo_o       ( /* Unused */ ),
    .ras_hi_o       ( /* Unused */ ),
    .ras_plat_o     ( /* Unused */ ),
    // relaxi ports
    .axi_in_req_i,
    .axi_in_resp_o,
    .axi_out_req_o,
    .axi_out_resp_i
  );

endmodule
