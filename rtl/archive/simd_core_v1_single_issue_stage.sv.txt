// =============================================================================
// simd_core.sv  -  the processor core: Control Unit + scalar unit + memories
//                  + vector datapath
// EN4021 Advanced Digital Systems - SIMD processor
//
//   simd_core
//   ├── simd_imem      Instruction Memory (written by the ARM)
//   ├── Control Unit   fetch, decode, scoreboard, LOOP stack, branches, FSM
//   ├── scalar unit    s0-s15 + scalar ALU, 4-stage pipeline to write-back
//   ├── simd_vdp       vector registers, N PEs, shuffle, adder tree
//   └── simd_lsu       Local Data Memory (N banks) + load/store pipeline
//
// FSM (diagrams/Control_Unit_FSM.drawio):
//   IDLE -START-> INIT -> RUN -HALT-> DRAIN -> DONE -> IDLE
//                          └-exception / DMA error-> ERROR -> IDLE
//   STALL and DMA_WAIT are RUN cycles in which the instruction in ID waits:
//   nothing issues, a bubble goes down the pipeline, the PC holds.
//
// Pipeline: IF -> ID -> EX1 -> EX2 -> WB. The instruction in ID either issues
// (all its operands are ready) or waits. One instruction issues per clock.
// The next PC is chosen in ID, so a taken branch or a LOOP jump-back costs
// no extra cycle.
//
// Scoreboard (no forwarding in version 1): each register has a small counter
// = clocks until a reader may issue. Issue sets it, it counts down to 0.
//   vector result, scalar ALU result, SLD          : reader 4 clocks later
//   VDOT / VRSUM result (through the adder tree)    : reader 7 clocks later
// An instruction waits while any register it reads OR writes is still busy.
//
// Not in version 1: VLDS / VSTS (raise ILLEGAL_OP).
// =============================================================================
`timescale 1ns/1ps

module simd_core
  import simd_pkg::*;
#(
  parameter int N       = 8,
  parameter int DMEM_AW = 14,
  parameter int IMEM_AW = 10,
  localparam int LB     = $clog2(N),
  localparam int RW     = DMEM_AW - LB          // DMEM row address width
)(
  input  logic               clk,
  input  logic               rstn,

  // ------------------------------------------------ from simd_csr (ARM)
  input  logic               start,
  input  logic               soft_reset,
  input  logic [IMEM_AW-1:0] pc_start,
  input  logic [15*32-1:0]   args,             // ARG1 in [31:0]
  input  logic               imem_we,
  input  logic [IMEM_AW-1:0] imem_waddr,
  input  logic [31:0]        imem_wdata,

  // -------------------------------------------------- to simd_csr (ARM)
  output logic               busy,
  output logic               done,             // 1-clock pulse
  output logic               err,              // 1-clock pulse
  output logic [3:0]         err_code,
  output logic [IMEM_AW-1:0] err_pc,
  output logic               sat,
  output logic               retire,
  output logic               res_we,           // SOUT
  output logic [2:0]         res_idx,
  output logic [31:0]        res_data,

  // ------------------------------------------------ DMA engine commands
  output logic               dma_cmd_valid,
  input  logic               dma_cmd_ready,
  output logic               dma_cmd_wr,       // 0: DDR -> DMEM, 1: DMEM -> DDR
  output logic [31:0]        dma_cmd_ddr,      // byte address
  output logic [RW-1:0]      dma_cmd_row,      // first DMEM row
  output logic [RW:0]        dma_cmd_rows,     // number of rows
  input  logic               dma_done_rd,      // one DMARD finished
  input  logic               dma_done_wr,      // one DMAWR finished
  input  logic               dma_err,          // AXI error response

  // ----------------------------------------------- DMEM port B (for DMA)
  input  logic               dmem_b_en,
  input  logic               dmem_b_we,
  input  logic [RW-1:0]      dmem_b_row,
  input  logic [N*W-1:0]     dmem_b_wdata,
  output logic [N*W-1:0]     dmem_b_rdata
);

  // ===========================================================================
  // Opcodes (docs/ISA_Specification.md section 5)
  // ===========================================================================
  localparam logic [5:0]
    OP_NOP  = 6'h00, OP_HALT = 6'h01, OP_SOUT = 6'h02, OP_SLI  = 6'h04,
    OP_SLUI = 6'h05, OP_SADD = 6'h06, OP_SSUB = 6'h07, OP_SMUL = 6'h08,
    OP_SADDI= 6'h09, OP_SSRA = 6'h0A, OP_SSLL = 6'h0B, OP_SLD  = 6'h0C,
    OP_SST  = 6'h0D, OP_BEQ  = 6'h10, OP_BNE  = 6'h11, OP_BLT  = 6'h12,
    OP_JMP  = 6'h13, OP_LOOP = 6'h14, OP_VLD  = 6'h18, OP_VST  = 6'h19,
    OP_VADD = 6'h20, OP_VSUB = 6'h21, OP_VMUL = 6'h22, OP_VSADD= 6'h23,
    OP_VSMUL= 6'h24, OP_VBCAST=6'h25, OP_VSLIDE=6'h26, OP_VPERM= 6'h27,
    OP_VACLR= 6'h28, OP_VMAC = 6'h29, OP_VMSU = 6'h2A, OP_VSMAC= 6'h2B,
    OP_VEMAC= 6'h2C, OP_VRDACC=6'h2D, OP_VDOT = 6'h30, OP_VRSUM= 6'h31,
    OP_DMARD= 6'h38, OP_DMAWR= 6'h39, OP_DMAWAIT=6'h3A;

  localparam logic [3:0] E_ILLEGAL = 4'd1, E_MISALIGNED = 4'd2, E_DMEM_RANGE = 4'd3,
                         E_IMEM_RANGE = 4'd4, E_DMA = 4'd5, E_LOOP_DEPTH = 4'd6;

  localparam int DEPTH = 1 << DMEM_AW;

  // Core-wide synchronous reset: power-on reset or SOFT_RESET
  wire rst_n = rstn && !soft_reset;

  // ===========================================================================
  // FSM
  // ===========================================================================
  typedef enum logic [2:0] { S_IDLE, S_INIT, S_RUN, S_DRAIN, S_DONE, S_ERROR } state_t;
  state_t state, state_n;

  logic [3:0] drain_cnt;

  // ===========================================================================
  // Instruction Memory + fetch
  // ===========================================================================
  logic               imem_rd_en;
  logic [IMEM_AW-1:0] imem_raddr;
  logic [31:0]        ir;              // instruction in ID
  logic [IMEM_AW-1:0] pc_d;            // its address

  simd_imem #(.AW(IMEM_AW)) u_imem (
    .clk(clk),
    .we(imem_we), .waddr(imem_waddr), .wdata(imem_wdata),
    .rd_en(imem_rd_en), .raddr(imem_raddr), .rdata(ir)
  );

  // ===========================================================================
  // Decode (ID)
  // ===========================================================================
  wire [5:0]  op   = ir[31:26];
  wire [3:0]  fd   = ir[25:22];
  wire [3:0]  fa   = ir[21:18];
  wire [3:0]  fb   = ir[17:14];
  wire [3:0]  fc   = ir[13:10];
  wire [4:0]  fsh  = ir[9:5];
  wire        fz   = ir[0];
  wire        fp   = ir[17];
  wire [31:0] imm18 = {{14{ir[17]}}, ir[17:0]};
  wire [31:0] off17 = {{15{ir[16]}}, ir[16:0]};

  // ---- operand / result usage per instruction
  logic need_va, need_vb, need_vd;          // vector registers read (vd: VST data)
  logic need_sa, need_sb, need_sc, need_sd; // scalar registers read
  logic wr_v, wr_s, wr_sred;                // writes: vector vd, scalar sd (WB), sd (tree)
  logic legal, is_vec, is_mem, is_branch;
  vop_t vop;
  logic [1:0] shuf;
  mem_op_t mop;

  always_comb begin
    {need_va, need_vb, need_vd, need_sa, need_sb, need_sc, need_sd} = '0;
    {wr_v, wr_s, wr_sred, is_vec, is_mem, is_branch} = '0;
    legal = 1'b1;
    vop   = VOP_NONE;
    shuf  = SHUF_NONE;
    mop   = MEM_NONE;
    unique case (op)
      OP_NOP, OP_HALT, OP_DMAWAIT: ;
      OP_SOUT:  need_sa = 1;
      OP_SLI:   wr_s = 1;
      OP_SLUI:  begin need_sd = 1; wr_s = 1; end
      OP_SADD, OP_SSUB, OP_SMUL: begin need_sa = 1; need_sb = 1; wr_s = 1; end
      OP_SADDI, OP_SSRA, OP_SSLL: begin need_sa = 1; wr_s = 1; end
      OP_SLD:   begin need_sa = 1; wr_s = 1; is_mem = 1; mop = MEM_SLD; end
      OP_SST:   begin need_sa = 1; need_sd = 1; is_mem = 1; mop = MEM_SST; end
      OP_BEQ, OP_BNE, OP_BLT: begin need_sd = 1; need_sa = 1; is_branch = 1; end   // B format: regs in d, a
      OP_JMP:   is_branch = 1;
      OP_LOOP:  need_sa = 1;
      OP_VLD:   begin need_sa = 1; wr_v = 1; is_mem = 1; mop = MEM_VLD; end
      OP_VST:   begin need_sa = 1; need_vd = 1; is_mem = 1; mop = MEM_VST; end
      OP_VADD:  begin need_va = 1; need_vb = 1; wr_v = 1; is_vec = 1; vop = VOP_ADD;  end
      OP_VSUB:  begin need_va = 1; need_vb = 1; wr_v = 1; is_vec = 1; vop = VOP_SUB;  end
      OP_VMUL:  begin need_va = 1; need_vb = 1; wr_v = 1; is_vec = 1; vop = VOP_MUL;  end
      OP_VSADD: begin need_va = 1; need_sb = 1; wr_v = 1; is_vec = 1; vop = VOP_SADD; end
      OP_VSMUL: begin need_va = 1; need_sb = 1; wr_v = 1; is_vec = 1; vop = VOP_SMUL; end
      OP_VBCAST:begin need_sa = 1; wr_v = 1; is_vec = 1; vop = VOP_SHUF; shuf = SHUF_BCAST; end
      OP_VSLIDE:begin need_va = 1; need_sb = 1; wr_v = 1; is_vec = 1; vop = VOP_SHUF; shuf = SHUF_SLIDE; end
      OP_VPERM: begin need_va = 1; need_vb = 1; wr_v = 1; is_vec = 1; vop = VOP_SHUF; shuf = SHUF_PERM; end
      OP_VACLR: begin is_vec = 1; vop = VOP_ACLR; end
      OP_VMAC:  begin need_va = 1; need_vb = 1; is_vec = 1; vop = VOP_MAC;  end
      OP_VMSU:  begin need_va = 1; need_vb = 1; is_vec = 1; vop = VOP_MSU;  end
      OP_VSMAC: begin need_va = 1; need_sb = 1; is_vec = 1; vop = VOP_SMAC; end
      OP_VEMAC: begin need_va = 1; need_vb = 1; is_vec = 1; vop = VOP_EMAC; end
      OP_VRDACC:begin wr_v = 1; is_vec = 1; vop = VOP_RDACC; end
      OP_VDOT:  begin need_va = 1; need_vb = 1; wr_sred = 1; is_vec = 1; vop = VOP_DOT;  end
      OP_VRSUM: begin wr_sred = 1; is_vec = 1; vop = VOP_RSUM; end
      OP_DMARD, OP_DMAWR: begin need_sa = 1; need_sb = 1; need_sc = 1; end
      default:  legal = 1'b0;                    // includes VLDS / VSTS in version 1
    endcase
  end

  // ===========================================================================
  // Scalar register file s0-s15 (s0 is always 0)
  //   write port 1: post-increment of a base register, at issue
  //   write port 2: scalar pipeline write-back (ALU, SMUL, SLD)
  //   write port 3: VDOT / VRSUM result from the adder tree
  //   Ports 2 and 3 bypass into the read ports (write-through).
  // ===========================================================================
  logic [31:0] sreg [0:15];

  logic        wb_we;   logic [3:0] wb_rd;   logic [31:0] wb_res;
  logic        red_we;  logic [3:0] red_sd;  logic [31:0] red_data;
  logic        pi_we;   logic [3:0] pi_rd;   logic [31:0] pi_val;

  // Read ports with write-through bypass. Written as plain logic (not a
  // function) so simulation re-evaluates them whenever any input changes.
  logic [31:0] rs_a, rs_b, rs_c, rs_d;
  logic [3:0]  rsel [0:3];
  logic [31:0] rval [0:3];
  assign rsel[0] = fa;  assign rsel[1] = fb;  assign rsel[2] = fc;  assign rsel[3] = fd;
  always_comb begin
    for (int p = 0; p < 4; p++) begin
      if (rsel[p] == 4'd0)                    rval[p] = 32'd0;
      else if (wb_we  && wb_rd  == rsel[p])   rval[p] = wb_res;
      else if (red_we && red_sd == rsel[p])   rval[p] = red_data;
      else                                    rval[p] = sreg[rsel[p]];
    end
  end
  assign rs_a = rval[0];  assign rs_b = rval[1];  assign rs_c = rval[2];  assign rs_d = rval[3];

  // ===========================================================================
  // Scoreboard
  // ===========================================================================
  logic [2:0] vcnt [0:15];
  logic [2:0] scnt [0:15];

  wire src_busy =
      (need_va && vcnt[fa] != 0) || (need_vb && vcnt[fb] != 0) || (need_vd && vcnt[fd] != 0) ||
      (need_sa && scnt[fa] != 0) || (need_sb && scnt[fb] != 0) ||
      (need_sc && scnt[fc] != 0) || (need_sd && scnt[fd] != 0);
  wire dst_busy = (wr_v && vcnt[fd] != 0) || ((wr_s || wr_sred) && scnt[fd] != 0);

  // ===========================================================================
  // DMA bookkeeping: commands issued but not finished, per direction
  // ===========================================================================
  logic [3:0] rd_out, wr_out;
  wire  dma_rd_busy = (rd_out != 0);
  wire  dma_wr_busy = (wr_out != 0);

  // ===========================================================================
  // Address calculation and checks (ID)
  // ===========================================================================
  wire [31:0] ea      = rs_a + off17;                       // element address
  wire        ea_oob  = (ea >= DEPTH);                       // also catches negative
  wire        ea_mis  = (mop == MEM_VLD || mop == MEM_VST) && (ea[LB-1:0] != '0);
  wire [31:0] pi_next = rs_a + ((mop == MEM_VLD || mop == MEM_VST) ? N : 1);

  // DMA: DDR address 16-byte aligned, length a multiple of one row (2N bytes),
  // DMEM address a multiple of N, and the block must fit in DMEM.
  wire [31:0] dma_elems = rs_c >> 1;
  wire        dma_mis   = (rs_a[3:0] != 4'd0) || (rs_c[LB:0] != '0) || (rs_b[LB-1:0] != '0);
  wire        dma_oob   = (rs_b >= DEPTH) || (rs_c[31]) || ((rs_b + dma_elems) > DEPTH);

  // ===========================================================================
  // Branches and the LOOP stack (2 levels)
  // ===========================================================================
  logic [1:0]         ldepth;
  logic [IMEM_AW-1:0] lstart [0:1];
  logic [IMEM_AW-1:0] lend   [0:1];
  logic [31:0]        lcnt   [0:1];

  wire [IMEM_AW:0] pc_inc   = {1'b0, pc_d} + 1'b1;
  wire [IMEM_AW:0] br_tgt   = {1'b0, pc_d} + 1'b1 + imm18[IMEM_AW:0];
  wire             br_taken = (op == OP_JMP) ||
                              (op == OP_BEQ && rs_d == rs_a) ||
                              (op == OP_BNE && rs_d != rs_a) ||
                              (op == OP_BLT && $signed(rs_d) < $signed(rs_a));

  logic [IMEM_AW:0]   npc;              // next PC (one extra bit: overflow check)
  logic [1:0]         ldepth_n;
  logic [IMEM_AW-1:0] lstart_n [0:1];
  logic [IMEM_AW-1:0] lend_n   [0:1];
  logic [31:0]        lcnt_n   [0:1];
  logic               loop_ovf;

  always_comb begin
    npc      = pc_inc;
    ldepth_n = ldepth;
    for (int k = 0; k < 2; k++) begin
      lstart_n[k] = lstart[k];  lend_n[k] = lend[k];  lcnt_n[k] = lcnt[k];
    end
    loop_ovf = 1'b0;

    if (is_branch && br_taken) begin
      npc = br_tgt;
    end else if (op == OP_LOOP) begin
      if ($signed(rs_a) <= 0) begin
        npc = pc_inc + ir[IMEM_AW-1:0];                  // count 0: skip the body
      end else if (ldepth == 2'd2) begin
        loop_ovf = 1'b1;
      end else begin
        lstart_n[ldepth[0]] = pc_inc[IMEM_AW-1:0];      // ldepth is 0 or 1 here
        lend_n[ldepth[0]]   = pc_d + ir[IMEM_AW-1:0];
        lcnt_n[ldepth[0]]   = rs_a;
        ldepth_n         = ldepth + 1'b1;
      end
    end else begin
      // end of the innermost loop body?
      if (ldepth != 0 && pc_d == lend[ldepth - 1]) begin
        if (lcnt[ldepth - 1] > 1) begin
          npc = {1'b0, lstart[ldepth - 1]};
          lcnt_n[ldepth - 1] = lcnt[ldepth - 1] - 1;
        end else begin
          ldepth_n = ldepth - 1'b1;                      // inner loop finished
          // the outer loop may end on the same instruction
          if (ldepth == 2'd2 && pc_d == lend[0]) begin
            if (lcnt[0] > 1) begin
              npc = {1'b0, lstart[0]};
              lcnt_n[0] = lcnt[0] - 1;
            end else begin
              ldepth_n = 2'd0;
            end
          end
        end
      end
    end
  end

  // ===========================================================================
  // Issue decision
  // ===========================================================================
  wire dma_wait_blk = (op == OP_DMAWAIT) &&
                      ((ir[0] && dma_rd_busy) || (ir[1] && dma_wr_busy));
  wire dma_q_blk    = (op == OP_DMARD || op == OP_DMAWR) && !dma_cmd_ready;

  wire hazard   = src_busy || dst_busy;
  wire waiting  = hazard || dma_wait_blk || dma_q_blk;

  // exceptions are only judged once the operands are ready
  logic [3:0] exc;
  always_comb begin
    exc = 4'd0;
    if (!legal)                                     exc = E_ILLEGAL;
    else if (is_mem && ea_mis)                      exc = E_MISALIGNED;
    else if (is_mem && ea_oob)                      exc = E_DMEM_RANGE;
    else if ((op == OP_DMARD || op == OP_DMAWR) && dma_mis) exc = E_MISALIGNED;
    else if ((op == OP_DMARD || op == OP_DMAWR) && dma_oob) exc = E_DMEM_RANGE;
    else if (loop_ovf)                              exc = E_LOOP_DEPTH;
    else if (op != OP_HALT && npc[IMEM_AW])         exc = E_IMEM_RANGE;
  end

  wire in_run   = (state == S_RUN);
  wire raise    = in_run && !hazard && (exc != 0);
  wire issue    = in_run && !waiting && (exc == 0);

  // ===========================================================================
  // FSM and fetch control
  // ===========================================================================
  always_comb begin
    state_n    = state;
    imem_rd_en = 1'b0;
    imem_raddr = pc_d;
    unique case (state)
      S_IDLE:  if (start) state_n = S_INIT;
      S_INIT:  begin imem_rd_en = 1'b1; imem_raddr = pc_start; state_n = S_RUN; end
      S_RUN: begin
        if (dma_err)                 state_n = S_ERROR;
        else if (raise)              state_n = S_ERROR;
        else if (issue) begin
          if (op == OP_HALT)         state_n = S_DRAIN;
          else begin imem_rd_en = 1'b1; imem_raddr = npc[IMEM_AW-1:0]; end
        end
      end
      S_DRAIN: if (dma_err) state_n = S_ERROR; else if (drain_cnt == 0) state_n = S_DONE;
      S_DONE:  state_n = S_IDLE;
      S_ERROR: state_n = S_IDLE;
      default: state_n = S_IDLE;
    endcase
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state     <= S_IDLE;
      drain_cnt <= '0;
      err_code  <= '0;
      err_pc    <= '0;
    end else begin
      state <= state_n;
      if (state == S_INIT)                        pc_d <= pc_start;
      else if (issue && op != OP_HALT)            pc_d <= npc[IMEM_AW-1:0];
      // DRAIN: 8 clocks covers the longest result (VDOT/VRSUM, 7 clocks)
      if (issue && op == OP_HALT)                 drain_cnt <= 4'd8;
      else if (drain_cnt != 0)                    drain_cnt <= drain_cnt - 1'b1;
      if (raise) begin err_code <= exc;   err_pc <= pc_d; end
      else if (in_run && dma_err) begin err_code <= E_DMA; err_pc <= pc_d; end
      else if (state == S_DRAIN && dma_err) begin err_code <= E_DMA; err_pc <= pc_d; end
    end
  end

  assign busy = (state != S_IDLE);
  assign done = (state == S_DONE);
  assign err  = (state == S_ERROR);
  assign retire = issue;

  // ===========================================================================
  // Loop stack, scoreboard, DMA counters, scalar registers
  // ===========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n || state == S_INIT) begin
      ldepth <= '0;
    end else if (issue) begin
      ldepth <= ldepth_n;
      for (int k = 0; k < 2; k++) begin
        lstart[k] <= lstart_n[k];
        lend[k]   <= lend_n[k];
        lcnt[k]   <= lcnt_n[k];
      end
    end
  end

  always_ff @(posedge clk) begin
    for (int r = 0; r < 16; r++) begin
      if (!rst_n || state == S_INIT) begin
        vcnt[r] <= '0;
        scnt[r] <= '0;
      end else begin
        if (issue && wr_v && fd == r)                   vcnt[r] <= 3'd3;
        else if (vcnt[r] != 0)                          vcnt[r] <= vcnt[r] - 1'b1;
        if (issue && wr_s && fd == r && r != 0)         scnt[r] <= 3'd3;
        else if (issue && wr_sred && fd == r && r != 0) scnt[r] <= 3'd6;
        else if (scnt[r] != 0)                          scnt[r] <= scnt[r] - 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rstn) begin                      // DMA keeps running through SOFT_RESET
      rd_out <= '0;
      wr_out <= '0;
    end else begin
      rd_out <= rd_out + 4'(issue && op == OP_DMARD) - 4'(dma_done_rd);
      wr_out <= wr_out + 4'(issue && op == OP_DMAWR) - 4'(dma_done_wr);
    end
  end

  // post-increment (write port 1)
  assign pi_we  = issue && is_mem && fp && (fa != 4'd0);
  assign pi_rd  = fa;
  assign pi_val = pi_next;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int r = 0; r < 16; r++) sreg[r] <= '0;
    end else if (state == S_INIT) begin
      sreg[0] <= '0;
      for (int k = 1; k <= 15; k++) sreg[k] <= args[(k-1)*32 +: 32];   // ARGk -> sk
    end else begin
      for (int r = 1; r < 16; r++) begin
        // later in program order wins: post-increment > write-back > tree
        if (pi_we && pi_rd == r)          sreg[r] <= pi_val;
        else if (wb_we && wb_rd == r)     sreg[r] <= wb_res;
        else if (red_we && red_sd == r)   sreg[r] <= red_data;
      end
    end
  end

  // ===========================================================================
  // Scalar pipeline: s1 (EX1) -> s2 (EX2) -> s3 -> s4 (WB) -> register file
  // ===========================================================================
  function automatic logic signed [15:0] sat16(logic [31:0] v);
    if ($signed(v) > 32'sd32767)       return 16'sh7FFF;
    else if ($signed(v) < -32'sd32768) return 16'sh8000;
    else                               return v[15:0];
  endfunction

  logic [31:0] alu;
  always_comb begin
    unique case (op)
      OP_SLI:   alu = imm18;
      OP_SLUI:  alu = {ir[15:0], rs_d[15:0]};
      OP_SADD:  alu = rs_a + rs_b;
      OP_SSUB:  alu = rs_a - rs_b;
      OP_SADDI: alu = rs_a + imm18;
      OP_SSRA:  alu = $signed(rs_a) >>> fsh;
      OP_SSLL:  alu = rs_a << fsh;
      default:  alu = '0;
    endcase
  end

  logic        s1_we, s2_we, s3_we, s4_we;
  logic [3:0]  s1_rd, s2_rd, s3_rd, s4_rd;
  logic [31:0] s1_res, s2_res, s3_res, s4_res;
  logic        s1_mul, s2_mul, s1_ld, s2_ld, s3_ld;
  logic [4:0]  s1_sh, s2_sh;
  logic signed [15:0] s1_ma, s1_mb;
  logic signed [31:0] s2_prod;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      s1_we <= 0; s2_we <= 0; s3_we <= 0; s4_we <= 0;
    end else begin
      s1_we <= issue && wr_s && (fd != 4'd0);
      s2_we <= s1_we;  s3_we <= s2_we;  s4_we <= s3_we;
    end
  end

  always_ff @(posedge clk) begin
    // EX1
    s1_rd  <= fd;
    s1_res <= alu;
    s1_mul <= (op == OP_SMUL);
    s1_ld  <= (op == OP_SLD);
    s1_sh  <= fsh;
    s1_ma  <= sat16(rs_a);
    s1_mb  <= sat16(rs_b);
    // EX2: multiply
    s2_rd  <= s1_rd;  s2_res <= s1_res;  s2_mul <= s1_mul;  s2_ld <= s1_ld;  s2_sh <= s1_sh;
    s2_prod <= s1_ma * s1_mb;
    // round and shift the product
    s3_rd  <= s2_rd;  s3_ld <= s2_ld;
    s3_res <= s2_mul ? ((s2_sh == 0) ? s2_prod
                                     : 32'((64'(s2_prod) + (64'sd1 <<< (s2_sh - 1))) >>> s2_sh))
                     : s2_res;
    // WB: a load result joins here
    s4_rd  <= s3_rd;
    s4_res <= s3_ld ? ld_scalar : s3_res;
  end

  assign wb_we  = s4_we;
  assign wb_rd  = s4_rd;
  assign wb_res = s4_res;

  // ===========================================================================
  // Vector datapath and load/store unit
  // ===========================================================================
  logic [N*W-1:0] st_row, ld_row;
  logic [31:0]    ld_scalar;
  logic           vdp_sat;
  logic           vrf_we;   logic [3:0] vrf_widx;  logic [N*W-1:0] vrf_wrow;

  wire      v_issue = issue && is_vec;
  pe_ctrl_t v_ctrl;
  assign v_ctrl = v_issue ? vop_ctrl(vop, fsh, fz) : PE_NOP;
  wire [W-1:0] st_elem = sat16(rs_d);
  mem_op_t     lsu_op;
  always_comb begin
    if (issue) lsu_op = mop;
    else       lsu_op = MEM_NONE;
  end

  simd_vdp #(.N(N)) u_vdp (
    .clk(clk), .rstn(rst_n), .ce(1'b1),
    .ctrl    (v_ctrl),
    .va_idx  ((op == OP_VST) ? fd : fa),
    .vb_idx  (fb),
    .vd_idx  (fd),
    .c_lane  (fc[LB-1:0]),
    .scalar  ((op == OP_VBCAST) ? rs_a : rs_b),
    .shuf_op (shuf),
    .is_load (issue && op == OP_VLD),
    .red_en  (v_issue && (op == OP_VDOT || op == OP_VRSUM)),
    .red_sd  (fd),
    .st_row  (st_row),
    .ld_row  (ld_row),
    .red_we  (red_we), .red_sd_o(red_sd), .red_data(red_data),
    .sat     (vdp_sat),
    .vrf_we  (vrf_we), .vrf_widx(vrf_widx), .vrf_wrow(vrf_wrow)
  );

  simd_lsu #(.N(N), .DMEM_AW(DMEM_AW)) u_lsu (
    .clk(clk), .rstn(rst_n), .ce(1'b1),
    .op        (lsu_op),
    .addr      (ea[DMEM_AW-1:0]),
    .st_row    (st_row),
    .st_elem   (st_elem),
    .ld_row    (ld_row),
    .ld_scalar (ld_scalar),
    .dma_en    (dmem_b_en),
    .dma_we    (dmem_b_we),
    .dma_row   (dmem_b_row),
    .dma_wdata (dmem_b_wdata),
    .dma_rdata (dmem_b_rdata)
  );

  // ===========================================================================
  // Outputs: SOUT, saturation, DMA commands
  // ===========================================================================
  assign res_we   = issue && op == OP_SOUT;
  assign res_idx  = ir[2:0];
  assign res_data = rs_a;

  wire sst_sat = issue && op == OP_SST && ($signed(rs_d) > 32'sd32767 || $signed(rs_d) < -32'sd32768);
  assign sat = vdp_sat || sst_sat;

  assign dma_cmd_valid = issue && (op == OP_DMARD || op == OP_DMAWR);
  assign dma_cmd_wr    = (op == OP_DMAWR);
  assign dma_cmd_ddr   = rs_a;
  assign dma_cmd_row   = rs_b[DMEM_AW-1:LB];
  assign dma_cmd_rows  = rs_c[LB+1 +: RW+1];          // bytes / (2N)

endmodule
