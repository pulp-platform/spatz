// Copyright 2026 ETH Zurich and University of Bologna.
// Solderpad Hardware License, Version 0.51, see LICENSE for details.
// SPDX-License-Identifier: SHL-0.51

// TMR building blocks for the cluster peripheral.

/// Triplicated register with a bitwise majority voter on the output.
///
/// The three replicas all load the same `d_i`. To get self-correction
/// (scrubbing on every cycle), the caller must derive `d_i` from the *voted*
/// `q_o` when the register holds its value (i.e. `d_i = update ? new : q_o`).
/// A single upset replica is then overwritten with the majority value on the
/// next clock edge, and `fault_o` pulses for exactly that one cycle.
module spatz_tmr_reg #(
  parameter int unsigned      Width      = 1,
  parameter logic [Width-1:0] ResetValue = '0
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic [Width-1:0] d_i,
  output logic [Width-1:0] q_o,
  output logic             fault_o
);

  logic [2:0][Width-1:0] q_rep;

  for (genvar r = 0; r < 3; r++) begin : gen_rep
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) q_rep[r] <= ResetValue;
      else         q_rep[r] <= d_i;
    end
  end

  bitwise_TMR_voter_fail #(
    .DataWidth (Width),
    .VoterType (1    )
  ) i_voter (
    .a_i              (q_rep[0]),
    .b_i              (q_rep[1]),
    .c_i              (q_rep[2]),
    .majority_o       (q_o     ),
    .fault_detected_o (fault_o )
  );

endmodule

/// Drop-in replacement for lowRISC `prim_subreg` with triplicated storage.
///
/// Same ports and parameters as `prim_subreg`, plus `tmr_fault_o`. Both `q`
/// and `qe` are triplicated. The write arbitration works on the voted `q`, and
/// the voted value is fed back when no write occurs, so a single upset is
/// corrected on the next cycle.
///
/// Instantiated by `spatz_cluster_peripheral_reg_top.sv`; the regtool output
/// is post-processed by `tmr_regtop.py` (see the Makefile in this directory).
module spatz_prim_subreg_tmr #(
  parameter int            DW       = 32  ,
  parameter                SWACCESS = "RW",  // {RW, RO, WO, W1C, W1S, W0C, RC}
  parameter logic [DW-1:0] RESVAL   = '0     // Reset value
) (
  input clk_i,
  input rst_ni,

  // From SW: valid for RW, WO, W1C, W1S, W0C, RC
  input          we,
  input [DW-1:0] wd,

  // From HW: valid for HRW, HWO
  input          de,
  input [DW-1:0] d,

  // output to HW and Reg Read
  output logic          qe,
  output logic [DW-1:0] q,
  output logic [DW-1:0] qs,

  // Any replica mismatch on q or qe (one-cycle pulse per corrected upset)
  output logic          tmr_fault_o
);

  logic          wr_en;
  logic [DW-1:0] wr_data;
  logic          q_fault, qe_fault;

  prim_subreg_arb #(
    .DW       ( DW       ),
    .SWACCESS ( SWACCESS )
  ) wr_en_data_arb (
    .we,
    .wd,
    .de,
    .d,
    .q,
    .wr_en,
    .wr_data
  );

  spatz_tmr_reg #(
    .Width      (1   ),
    .ResetValue (1'b0)
  ) i_qe_tmr (
    .clk_i,
    .rst_ni,
    .d_i     (we      ),
    .q_o     (qe      ),
    .fault_o (qe_fault)
  );

  spatz_tmr_reg #(
    .Width      (DW    ),
    .ResetValue (RESVAL)
  ) i_q_tmr (
    .clk_i,
    .rst_ni,
    .d_i     (wr_en ? wr_data : q),
    .q_o     (q                  ),
    .fault_o (q_fault            )
  );

  assign qs          = q;
  assign tmr_fault_o = q_fault | qe_fault;

endmodule
