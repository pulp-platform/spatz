// SPDX-License-Identifier: Apache-2.0
// Real decoder/controller/scoreboard/VRF integration: independent K and SEW,
// captured configuration, legacy fallback, dependencies and compute/add overlap.
module tb_dimc_dispatch;
  import spatz_pkg::*;
  import rvv_pkg::*;
  typedef struct packed {
    logic [5:0] id;
    logic [31:0] data_op;
    elen_t data_arga, data_argb, data_argc;
  } issue_req_t;
  typedef struct packed { logic accept, writeback, loadstore, exception, isfloat; } issue_rsp_t;
  typedef struct packed { logic [5:0] id; logic error; elen_t data; } rsp_t;
  logic clk=0, rst_n=0;
  always #5 clk=~clk;
  issue_req_t issue_req;
  issue_rsp_t issue_rsp;
  rsp_t rsp;
  logic issue_valid=0, issue_ready, rsp_valid;
  spatz_req_t req;
  logic req_valid, req_ready, done, done_ready;
  vfu_rsp_t completion;
  vrf_addr_t [2:0] waddr;
  vrf_data_t [2:0] wdata;
  vrf_be_t [2:0] wbe;
  logic [2:0] we, wvalid;
  vrf_addr_t [5:0] raddr;
  vrf_data_t [5:0] rdata;
  logic [5:0] re, rvalid;
  logic [NrParallelInstructions-1:0] dimc_operands_ready;
  logic [8:0] sb_enable, sb_allow;
  spatz_id_t [8:0] ids;
  logic init_we=0;
  vrf_addr_t init_addr;
  vrf_data_t init_data;
  logic mock_write=0, mock_last=0, mock_done;
  spatz_id_t mock_id;
  vrf_addr_t mock_addr;
  vrf_data_t mock_data;
  int issued=0, completed=0, overlaps=0, checked=0, ticks=0;
  int expected_k=128;
  int expected [NRVREG][16];
  bit check_reg [NRVREG];

  spatz_controller #(.NrVregfilePorts(9), .NrWritePorts(3),
    .spatz_issue_req_t(issue_req_t), .spatz_issue_rsp_t(issue_rsp_t), .spatz_rsp_t(rsp_t)) controller (
    .clk_i(clk), .rst_ni(rst_n), .issue_valid_i(issue_valid), .issue_ready_o(issue_ready),
    .issue_req_i(issue_req), .issue_rsp_o(issue_rsp), .rsp_valid_o(rsp_valid),
    .rsp_ready_i(1'b1), .rsp_o(rsp), .fpu_rnd_mode_i(fpnew_pkg::RNE), .fpu_fmt_mode_i('0),
    .spatz_req_valid_o(req_valid), .spatz_req_o(req), .vfu_req_ready_i(req_ready),
    .vfu_rsp_valid_i(done), .vfu_rsp_ready_o(done_ready), .vfu_rsp_i(completion),
    .vlsu_req_ready_i(1'b1), .vlsu_rsp_valid_i(mock_done),
    .vlsu_rsp_i('{id: mock_id, default: '0}),
    .vsldu_req_ready_i(1'b1), .vsldu_rsp_valid_i(1'b0), .vsldu_rsp_i('0),
    .dimc_operands_ready_o(dimc_operands_ready),
    .sb_enable_i(sb_enable), .sb_wrote_result_i(wvalid), .sb_enable_o(sb_allow), .sb_id_i(ids)
  );
  spatz_execution #(.FPUImplementation(spatz_cluster_pkg::FPUImplementation[0])) execution (
    .clk_i(clk), .rst_ni(rst_n), .hart_id_i('0), .spatz_req_i(req),
    .dimc_operands_ready_i(dimc_operands_ready),
    .spatz_req_valid_i(req_valid), .spatz_req_ready_o(req_ready),
    .vfu_rsp_valid_o(done), .vfu_rsp_ready_i(done_ready), .vfu_rsp_o(completion),
    .vrf_waddr_o(waddr[0]), .vrf_wdata_o(wdata[0]), .vrf_we_o(sb_enable[6]),
    .vrf_wbe_o(wbe[0]), .vrf_wvalid_i(wvalid[0]),
    .vrf_id_o({ids[6],ids[2:0]}), .vrf_raddr_o(raddr[2:0]),
    .vrf_re_o(sb_enable[2:0]), .vrf_rdata_i(rdata[2:0]), .vrf_rvalid_i(rvalid[2:0]), .fpu_status_o()
  );
  assign sb_enable[5:3]='0;
  assign sb_enable[8:7]={1'b0,mock_write};
  assign ids[5:3]='0;
  assign ids[8:7]={spatz_id_t'('0),mock_id};
  assign raddr[5:3]='0;
  assign re=sb_allow[5:0];
  assign we={1'b0,init_we || sb_allow[7],sb_allow[6]};
  assign waddr[1]=init_we ? init_addr : mock_addr;
  assign wdata[1]=init_we ? init_data : mock_data;
  assign mock_done=mock_write && mock_last && wvalid[1];
  assign wbe[1]='1;
  assign waddr[2]='0;
  assign wdata[2]='0;
  assign wbe[2]='0;
  spatz_vrf #(.NrReadPorts(6),.NrWritePorts(3)) vrf (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .waddr_i(waddr), .wdata_i(wdata), .we_i(we), .wbe_i(wbe), .wvalid_o(wvalid),
    .raddr_i(raddr), .re_i(re), .rdata_o(rdata), .rvalid_o(rvalid)
  );

  task automatic send(input logic [31:0] instr, input elen_t arg=0);
    @(negedge clk);
    issue_req='0; issue_req.data_op=instr; issue_req.data_arga=arg; issue_valid=1;
    do @(posedge clk); while (!issue_ready);
    if (!issue_rsp.accept) $fatal(1,"instruction rejected %h",instr);
    @(negedge clk); issue_valid=0;
  endtask
  task automatic csr(input logic [11:0] addr, input elen_t val, input logic [2:0] op=3'b001);
    send({addr,5'd1,op,5'd0,7'h73},val);
  endtask
  task automatic set_vtype(input int sew, input int vl);
    // vsetvli x0,x1,eSEW,m1,ta,ma
    send((32'hc0 | (sew << 3)) << 20 | 32'hf057,elen_t'(vl));
  endtask
  task automatic dimc(input int vd, input int ci=3);
    // Encoding SF_VQMMACC: feature v31, kernel group zero.
    send(32'hb8000077 | (ci << 20) | (31 << 15) | (vd << 7));
  endtask
  task automatic add(input int vd, input int vs1, input int vs2);
    send(32'h02000057 | (vs2 << 20) | (vs1 << 15) | (vd << 7));
  endtask
  task automatic drain;
    repeat(3) @(negedge clk);
    while (completed != issued) @(negedge clk);
  endtask

  initial begin
    issue_req='0; init_addr='0; init_data='0;
    foreach(check_reg[i]) check_reg[i]=0;
    repeat(4) @(negedge clk); rst_n=1;
    // Initialize through the actual VRF write port, without forcing internals.
    for(int r=0;r<NRVREG;r++) begin
      for(int w=0;w<NrWordsPerVector;w++) begin
        @(negedge clk);
        init_we=1; init_addr=vrf_addr_t'(r*NrWordsPerVector+w); init_data='0;
        if(r<8) init_data={VRFWordWidth/8{8'(r+1)}};
        if(r==31) init_data={VRFWordWidth/8{8'd2}};
        if(r==20 || r==21)
          for(int l=0;l<VRFWordWidth/32;l++) init_data[32*l+:32]=100*r+w*8+l;
      end
    end
    @(negedge clk); init_we=0;
    set_vtype(2,16); // Spatz remains e32,vl16 throughout independent DIMC work.
    csr(12'h7d7,128);
    csr(12'h7d3,1);
    for(int r=16;r<20;r++) begin
      check_reg[r]=1;
      for(int l=0;l<16;l++) expected[r][l]=l<8 ? 256*(l+1) : 0;
    end
    check_reg[24]=1;
    for(int l=0;l<16;l++) expected[24][l]=4100+2*l;
    dimc(16); dimc(17); drain();
    // Deliberately dispatch an independent add during the compute phase.
    dimc(18);
    while(!execution.i_dimc.dimc_compute_fire) @(negedge clk);
    add(24,20,21); drain();
    for(int n=0;n<8;n++) begin
      dimc(18); add(24,20,21); dimc(19); add(24,20,21);
    end
    drain();
    // True producer -> VADD dependency; both vectors are partial sums.
    check_reg[25]=1;
    for(int l=0;l<16;l++) expected[25][l]=l<8 ? 512*(l+1) : 0;
    dimc(18); add(25,18,19); drain();
    // A queued DIMC keeps its length even when software writes a new K.
    dimc(18); csr(12'h7d7,64); drain();
    expected_k=64;
    for(int l=0;l<8;l++) expected[19][l]=128*(l+1);
    dimc(19); drain();
    // CSR set/clear and saturation, then zero restores legacy VL behavior.
    csr(12'h7d7,64,3'b011); csr(12'h7d7,128,3'b010);
    expected_k=128; dimc(18); drain();
    csr(12'h7d7,'1); dimc(18); drain();
    // ci[1:0] selects packed precision, independently of e32 in the VAU.
    expected_k=256;
    dimc(18,2); drain();
    expected_k=512;
    for(int l=0;l<8;l++) expected[18][l]=256*((l+1)&3);
    dimc(18,1); drain();
    expected_k=1024;
    for(int l=0;l<8;l++) expected[18][l]=128*(((l+1)>>1)&1);
    dimc(18,0); drain();
    // Preserve the macro's four-bit tail granularity for sub-byte inputs.
    csr(12'h7d7,1); expected_k=1;
    for(int l=0;l<8;l++) expected[18][l]=((l+1)>>1)&1;
    dimc(18,0); drain();
    for(int l=0;l<8;l++) expected[18][l]=256*(l+1);
    expected_k=128;
    csr(12'h7d7,0); set_vtype(0,128); dimc(18); drain();
    // Empty VFU queue: a new add must wait for a preceding delayed load,
    // including its first cycle of fall-through dispatch. Return two distinct
    // beats through the real VRF/scoreboard, as a vector LSU would do.
    set_vtype(2,16);
    for(int l=0;l<16;l++) expected[24][l]=7100+2*l;
    send(32'h02006007 | (20 << 7) | (1 << 15)); // vle32.v v20,(x1)
    fork
      add(24,20,21);
      begin
        repeat(12) @(negedge clk);
        for(int word=0;word<2;word++) begin
          mock_write=1; mock_last=(word==1);
          mock_addr=vrf_addr_t'(20*NrWordsPerVector+word);
          for(int l=0;l<VRFWordWidth/32;l++) mock_data[32*l+:32]=5000+word*8+l;
          do @(posedge clk); while(!wvalid[1]);
          @(negedge clk);
        end
        mock_write=0; mock_last=0;
      end
    join
    drain();
    // Delay the last of four 256-bit feature words. The DIMC queue must
    // leave the ports free until that word commits, then reserve both reads.
    set_vtype(0,128);
    for(int l=0;l<8;l++) expected[18][l]=320*(l+1);
    send(32'h02000007 | (31 << 7) | (1 << 15)); // vle8.v v31,(x1)
    dimc(18);
    for(int word=0;word<4;word++) begin
      repeat(3) begin
        @(negedge clk);
        if(execution.feature_read_reserved)
          $fatal(1,"Reserved an incomplete feature before word %0d",word);
      end
      mock_write=1; mock_last=(word==3);
      mock_addr=vrf_addr_t'(31*NrWordsPerVector+word);
      mock_data={VRFWordWidth/8{8'(word+1)}};
      do @(posedge clk); while(!wvalid[1]);
      @(negedge clk);
      mock_write=0; mock_last=0;
    end
    drain();
    if(overlaps==0 || checked==0) $fatal(1,"no overlap/results issued=%0d completed=%0d checked=%0d overlap=%0d",issued,completed,checked,overlaps);
    $display("DIMC_DISPATCH_PASS issued=%0d completed=%0d checked=%0d overlap=%0d",issued,completed,checked,overlaps);
    $finish;
  end
  always @(posedge clk) if(rst_n) begin
    ticks++;
    if(ticks>20000) $fatal(1,"timeout issued=%0d completed=%0d",issued,completed);
    if(req_valid && req.ex_unit!=CON) begin
      issued++;
      if(req.ex_unit==LSU) mock_id=req.id;
      if(req.op==DIMC_OP && (req.ex_unit!=DIMC || req.vl!=expected_k))
        $fatal(1,"DIMC dispatch length/unit wrong: %0d expected %0d",req.vl,expected_k);
    end
    if (execution.i_dimc.dimc_state_q == execution.i_dimc.DimcLoadFeature &&
        (!execution.feature_read_reserved || execution.rvalid[1][2:1] != 2'b11))
      $fatal(1,"Feature read did not complete its reserved section");
    if(done) completed++;
    if(mock_done) completed++;
    if(execution.i_dimc.dimc_compute_fire && execution.i_vfu.word_issued) overlaps++;
    if(we[0] && wvalid[0]) begin
      automatic int r=int'(waddr[0])/NrWordsPerVector;
      automatic int offset=(int'(waddr[0])%NrWordsPerVector)*(VRFWordWidth/32);
      if(!check_reg[r]) $fatal(1,"unexpected output register %0d",r);
      for(int l=0;l<VRFWordWidth/32;l++) if(&wbe[0][4*l+:4]) begin
        if(wdata[0][32*l+:32] != expected[r][offset+l])
          $fatal(1,"r%0d lane%0d got%0d expected%0d",r,offset+l,wdata[0][32*l+:32],expected[r][offset+l]);
        checked++;
      end
    end
  end
endmodule
