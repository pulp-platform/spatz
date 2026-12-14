// Passive, cycle-sampled observation; never drives a DUT signal.
module conv3_rtl_activity (
  input logic clk, rst,
  input int unsigned hart, state, busy, row, ipu_busy,
  input int unsigned write_accept, write_addr, write_data,
  input int unsigned add_accept, add_last, add_vd, add_sew,
  input int unsigned ipus, fpus, vlen
);
  import "DPI-C" function void dimc_conv3_observe(
    input int unsigned hart, state, busy, row, ipu_busy,
    input int unsigned write_accept, write_addr, write_data,
    input int unsigned add_accept, add_last, add_vd, add_sew,
    input int unsigned ipus, fpus, vlen);
  always @(posedge clk)
    if (rst) dimc_conv3_observe(hart, state, busy, row, ipu_busy,
      write_accept, write_addr, write_data, add_accept, add_last, add_vd,
      add_sew, ipus, fpus, vlen);
endmodule

`ifdef DIMC_BASELINE
bind spatz_vfu conv3_rtl_activity i_conv3_rtl_activity (
  .clk(clk_i), .rst(rst_ni), .hart(hart_id_i),
  .state(dimc_state_q), .busy(dimc_busy), .row(dimc_row_q),
  .ipu_busy(is_ipu_busy), .write_accept(dimc_wb_accept),
  .write_addr(dimc_write_addr), .write_data(dimc_write_data[31:0]),
  .add_accept(word_issued && spatz_req.op == spatz_pkg::VADD),
  .add_last(last_request), .add_vd(spatz_req.vd), .add_sew(spatz_req.vtype.vsew),
  .ipus(spatz_pkg::N_IPU), .fpus(spatz_pkg::N_FPU), .vlen(spatz_pkg::VLEN)
);
`else
bind spatz_execution conv3_rtl_activity i_conv3_rtl_activity (
  .clk(clk_i), .rst(rst_ni), .hart(hart_id_i),
  .state(i_dimc.dimc_state_q), .busy(i_dimc.dimc_busy), .row(i_dimc.dimc_row_q),
  .ipu_busy(i_vfu.is_ipu_busy), .write_accept(i_dimc.dimc_wb_accept),
  .write_addr(i_dimc.dimc_write_addr), .write_data(i_dimc.dimc_write_data[31:0]),
  .add_accept(i_vfu.word_issued && i_vfu.spatz_req.op == spatz_pkg::VADD),
  .add_last(i_vfu.last_request), .add_vd(i_vfu.spatz_req.vd),
  .add_sew(i_vfu.spatz_req.vtype.vsew),
  .ipus(spatz_pkg::N_IPU), .fpus(spatz_pkg::N_FPU), .vlen(spatz_pkg::VLEN)
);
`endif
