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
//   STALL and DMA_WAIT are RUN cycles in which the instruction in ID waits.
//
// Pipeline (version 2, for timing):
//
//   IF  -> ID -> RR -> EX1 -> EX2 -> WB
//
//   ID  decode + scoreboard + issue decision + next PC (incl. LOOP jump-back)
//   RR  read registers, compute addresses, check exceptions, resolve
//       branches, then drive the datapath / load-store unit / scalar pipeline
//
//   Version 1 did ID and RR in one clock: the path from the Instruction Memory
//   output through decode, register read, the 32-bit address adders and the
//   exception checks to every issue-controlled flip-flop was 15.2 ns (about
//   65 MHz). Splitting it keeps the block-RAM output delay and the adders in
//   different clocks.
//
//   Costs: a taken branch (and a LOOP whose count is 0) squashes the one
//   instruction behind it in ID: 1 bubble. LOOP jump-back stays free: the
//   loop stack sits in ID, with a bypass for a LOOP that is still in RR.
//   Rule: a branch must not be the last instruction of a LOOP body.
//
// Scoreboard (no forwarding): each register has a counter = clocks until a
// reader may issue. Issue sets it, it counts down to 0.
//   vector result, scalar ALU result, SLD          : reader 4 clocks later
//   VDOT / VRSUM result (through the adder tree)    : reader 7 clocks later
// An instruction waits in ID while any register it reads OR writes is busy.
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

  wire rst_n = rstn && !soft_reset;      // power-on reset or SOFT_RESET

  // ===========================================================================
  // Decoder: a pure function of the instruction bits, used in ID and in RR
  // ===========================================================================
  typedef struct packed {
    logic       need_va, need_vb, need_vd;            // vector regs read
    logic       need_sa, need_sb, need_sc, need_sd;   // scalar regs read
    logic       wr_v, wr_s, wr_sred;                  // results written
    logic       legal, is_vec, is_mem, is_branch, is_loop, is_dma, is_halt;
    logic [3:0] vop;                                  // vop_t
    logic [1:0] shuf;
    logic [2:0] mop;                                  // mem_op_t
  } dec_t;

  function automatic dec_t decode(logic [31:0] i);
    dec_t d;
    d = '0;
    d.legal = 1'b1;
    d.vop   = VOP_NONE;
    d.shuf  = SHUF_NONE;
    d.mop   = MEM_NONE;
    case (i[31:26])
      OP_NOP, OP_DMAWAIT: ;
      OP_HALT:  d.is_halt = 1;
      OP_SOUT:  d.need_sa = 1;
      OP_SLI:   d.wr_s = 1;
      OP_SLUI:  begin d.need_sd = 1; d.wr_s = 1; end
      OP_SADD, OP_SSUB, OP_SMUL: begin d.need_sa = 1; d.need_sb = 1; d.wr_s = 1; end
      OP_SADDI, OP_SSRA, OP_SSLL: begin d.need_sa = 1; d.wr_s = 1; end
      OP_SLD:   begin d.need_sa = 1; d.wr_s = 1; d.is_mem = 1; d.mop = MEM_SLD; end
      OP_SST:   begin d.need_sa = 1; d.need_sd = 1; d.is_mem = 1; d.mop = MEM_SST; end
      OP_BEQ, OP_BNE, OP_BLT: begin d.need_sd = 1; d.need_sa = 1; d.is_branch = 1; end
      OP_JMP:   d.is_branch = 1;
      OP_LOOP:  begin d.need_sa = 1; d.is_loop = 1; end
      OP_VLD:   begin d.need_sa = 1; d.wr_v = 1; d.is_mem = 1; d.mop = MEM_VLD; end
      OP_VST:   begin d.need_sa = 1; d.need_vd = 1; d.is_mem = 1; d.mop = MEM_VST; end
      OP_VADD:  begin d.need_va = 1; d.need_vb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_ADD;  end
      OP_VSUB:  begin d.need_va = 1; d.need_vb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_SUB;  end
      OP_VMUL:  begin d.need_va = 1; d.need_vb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_MUL;  end
      OP_VSADD: begin d.need_va = 1; d.need_sb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_SADD; end
      OP_VSMUL: begin d.need_va = 1; d.need_sb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_SMUL; end
      OP_VBCAST:begin d.need_sa = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_SHUF; d.shuf = SHUF_BCAST; end
      OP_VSLIDE:begin d.need_va = 1; d.need_sb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_SHUF; d.shuf = SHUF_SLIDE; end
      OP_VPERM: begin d.need_va = 1; d.need_vb = 1; d.wr_v = 1; d.is_vec = 1; d.vop = VOP_SHUF; d.shuf = SHUF_PERM; end
      OP_VACLR: begin d.is_vec = 1; d.vop = VOP_ACLR; end
      OP_VMAC:  begin d.need_va = 1; d.need_vb = 1; d.is_vec = 1; d.vop = VOP_MAC;  end
      OP_VMSU:  begin d.need_va = 1; d.need_vb = 1; d.is_vec = 1; d.vop = VOP_MSU;  end
      OP_VSMAC: begin d.need_va = 1; d.need_sb = 1; d.is_vec = 1; d.vop = VOP_SMAC; end
      OP_VEMAC: begin d.need_va = 1; d.need_vb = 1; d.is_vec = 1; d.vop = VOP_EMAC; end
      OP_VRDACC:begin d.wr_v = 1; d.is_vec = 1; d.vop = VOP_RDACC; end
      OP_VDOT:  begin d.need_va = 1; d.need_vb = 1; d.wr_sred = 1; d.is_vec = 1; d.vop = VOP_DOT; end
      OP_VRSUM: begin d.wr_sred = 1; d.is_vec = 1; d.vop = VOP_RSUM; end
      OP_DMARD, OP_DMAWR: begin d.need_sa = 1; d.need_sb = 1; d.need_sc = 1; d.is_dma = 1; end
      default:  d.legal = 1'b0;                   // includes VLDS / VSTS in version 1
    endcase
    return d;
  endfunction

  // ===========================================================================
  // FSM state
  // ===========================================================================
  typedef enum logic [2:0] { S_IDLE, S_INIT, S_RUN, S_DRAIN, S_DONE, S_ERROR } state_t;
  state_t state, state_n;
  logic [3:0] drain_cnt;

  // ===========================================================================
  // Instruction Memory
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
  //                                  ID STAGE
  // ===========================================================================
  dec_t       di;
  assign di = decode(ir);
  wire [3:0]  di_d = ir[25:22], di_a = ir[21:18], di_b = ir[17:14], di_c = ir[13:10];

  // RR stage registers (declared here; filled at the end of ID)
  logic               rr_valid;
  logic [31:0]        rr_ir;
  logic [IMEM_AW-1:0] rr_pc;
  logic               rr_npc_ovf;
  dec_t               dr;
  assign dr = decode(rr_ir);

  // ---------------------------------------------------------- scoreboard
  logic [2:0] vcnt [0:15];
  logic [2:0] scnt [0:15];

  wire src_busy =
      (di.need_va && vcnt[di_a] != 0) || (di.need_vb && vcnt[di_b] != 0) ||
      (di.need_vd && vcnt[di_d] != 0) ||
      (di.need_sa && scnt[di_a] != 0) || (di.need_sb && scnt[di_b] != 0) ||
      (di.need_sc && scnt[di_c] != 0) || (di.need_sd && scnt[di_d] != 0);
  wire dst_busy = (di.wr_v && vcnt[di_d] != 0) || ((di.wr_s || di.wr_sred) && scnt[di_d] != 0);

  // ------------------------------------------------------------- DMA
  logic [3:0] rd_out, wr_out;                       // commands sent, not finished
  wire rr_dmard = rr_valid && rr_ir[31:26] == OP_DMARD;
  wire rr_dmawr = rr_valid && rr_ir[31:26] == OP_DMAWR;
  wire dma_rd_busy = (rd_out != 0) || rr_dmard;
  wire dma_wr_busy = (wr_out != 0) || rr_dmawr;

  wire dma_wait_blk = (ir[31:26] == OP_DMAWAIT) &&
                      ((ir[0] && dma_rd_busy) || (ir[1] && dma_wr_busy));
  wire dma_q_blk    = di.is_dma && (!dma_cmd_ready || (rr_valid && dr.is_dma));

  wire waiting = src_busy || dst_busy || dma_wait_blk || dma_q_blk;
  wire in_run  = (state == S_RUN);
  wire issue   = in_run && !waiting;               // fast: drives the fetch

  // ===========================================================================
  //                                  RR STAGE
  // ===========================================================================
  wire [3:0]  fd   = rr_ir[25:22];
  wire [3:0]  fa   = rr_ir[21:18];
  wire [3:0]  fb   = rr_ir[17:14];
  wire [3:0]  fc   = rr_ir[13:10];
  wire [4:0]  fsh  = rr_ir[9:5];
  wire        fz   = rr_ir[0];
  wire        fp   = rr_ir[17];
  wire [5:0]  rop  = rr_ir[31:26];
  wire [31:0] imm18 = {{14{rr_ir[17]}}, rr_ir[17:0]};
  wire [31:0] off17 = {{15{rr_ir[16]}}, rr_ir[16:0]};

  // ---------------------------------------- scalar register file s0-s15
  //   write port 1: post-increment of a base register (end of RR)
  //   write port 2: scalar pipeline write-back (ALU, SMUL, SLD)
  //   write port 3: VDOT / VRSUM result from the adder tree
  //   Ports 2 and 3 bypass into the read ports (write-through).
  logic [31:0] sreg [0:15];
  logic        wb_we;   logic [3:0] wb_rd;   logic [31:0] wb_res;
  logic        red_we;  logic [3:0] red_sd;  logic [31:0] red_data;
  logic        pi_we;   logic [3:0] pi_rd;   logic [31:0] pi_val;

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

  // ------------------------------------------ addresses and checks
  mem_op_t rmop;
  always_comb rmop = mem_op_t'(dr.mop);

  wire        rvec    = (rmop == MEM_VLD || rmop == MEM_VST);
  wire [31:0] ea      = rs_a + off17;                       // element address
  wire        ea_oob  = (ea >= DEPTH);                       // also catches negative
  wire        ea_mis  = rvec && (ea[LB-1:0] != '0);
  wire [31:0] pi_next = rs_a + (rvec ? N : 1);

  // DMA: DDR address 16-byte aligned, length a whole number of rows (2N
  // bytes), DMEM address a multiple of N, and the block must fit in DMEM.
  wire        dma_mis = (rs_a[3:0] != 4'd0) || (rs_c[LB:0] != '0) || (rs_b[LB-1:0] != '0);
  //   (narrow adders on purpose: this sits in the RR critical path)
  //   bytes up to 2*DEPTH are legal (the whole memory in one transfer)
  wire        dma_oob = (rs_b[31:DMEM_AW] != '0) || (rs_c[31:DMEM_AW+2] != '0) ||
                        ({2'b00, rs_b[DMEM_AW-1:0]} + {1'b0, rs_c[DMEM_AW+1:1]} > (DMEM_AW+2)'(DEPTH));

  // ------------------------------------------ branches and LOOP count
  wire br_taken = (rop == OP_JMP) ||
                  (rop == OP_BEQ && rs_d == rs_a) ||
                  (rop == OP_BNE && rs_d != rs_a) ||
                  (rop == OP_BLT && $signed(rs_d) < $signed(rs_a));
  wire [IMEM_AW:0] br_tgt   = {1'b0, rr_pc} + 1'b1 + imm18[IMEM_AW:0];
  wire             cnt_pos  = !rs_a[31] && (rs_a != 0);       // LOOP count > 0
  wire [IMEM_AW:0] skip_tgt = {1'b0, rr_pc} + 1'b1 + rr_ir[IMEM_AW-1:0];

  logic [1:0] ldepth;                                         // loop stack depth

  wire redirect_br   = rr_valid && dr.is_branch && br_taken;
  wire redirect_skip = rr_valid && dr.is_loop && !cnt_pos;
  wire redirect      = redirect_br || redirect_skip;
  wire [IMEM_AW:0] redirect_tgt = redirect_br ? br_tgt : skip_tgt;

  // ------------------------------------------------------- exceptions
  logic [3:0] exc;
  always_comb begin
    exc = 4'd0;
    if (!dr.legal)                              exc = E_ILLEGAL;
    else if (dr.is_mem && ea_mis)               exc = E_MISALIGNED;
    else if (dr.is_mem && ea_oob)               exc = E_DMEM_RANGE;
    else if (dr.is_dma && dma_mis)              exc = E_MISALIGNED;
    else if (dr.is_dma && dma_oob)              exc = E_DMEM_RANGE;
    else if (dr.is_loop && cnt_pos && ldepth == 2'd2) exc = E_LOOP_DEPTH;
    else if (redirect && redirect_tgt[IMEM_AW]) exc = E_IMEM_RANGE;
    else if (!redirect && rr_npc_ovf)           exc = E_IMEM_RANGE;
  end

  wire raise = rr_valid && (exc != 0);
  wire go    = rr_valid && !raise;                 // the RR instruction executes

  // ===========================================================================
  //                 ID: next PC, with the LOOP stack (2 levels)
  // ===========================================================================
  logic [IMEM_AW-1:0] lstart [0:1];
  logic [IMEM_AW-1:0] lend   [0:1];
  logic [31:0]        lcnt   [0:1];

  // A LOOP in RR is pushed at the end of this clock. Its body may already be
  // in ID (a 1-instruction body), so ID looks at the stack WITH that entry:
  // the "view". (Only loop-related conditions here: keeps this path short.)
  wire push_now = rr_valid && dr.is_loop && cnt_pos && (ldepth != 2'd2);

  logic [1:0]         v_depth;
  logic [IMEM_AW-1:0] v_start [0:1];
  logic [IMEM_AW-1:0] v_end   [0:1];
  logic [31:0]        v_cnt   [0:1];

  always_comb begin
    v_depth = ldepth;
    for (int k = 0; k < 2; k++) begin
      v_start[k] = lstart[k];  v_end[k] = lend[k];  v_cnt[k] = lcnt[k];
    end
    if (push_now) begin
      v_start[ldepth[0]] = rr_pc + 1'b1;
      v_end[ldepth[0]]   = rr_pc + rr_ir[IMEM_AW-1:0];
      v_cnt[ldepth[0]]   = rs_a;
      v_depth            = ldepth + 1'b1;
    end
  end

  wire [IMEM_AW:0] pc_inc = {1'b0, pc_d} + 1'b1;

  logic [IMEM_AW:0]   npc;
  logic [1:0]         n_depth;                    // loop stack after this clock
  logic [IMEM_AW-1:0] n_start [0:1];
  logic [IMEM_AW-1:0] n_end   [0:1];
  logic [31:0]        n_cnt   [0:1];
  logic               id_loop_end;

  always_comb begin
    npc     = pc_inc;
    n_depth = v_depth;
    for (int k = 0; k < 2; k++) begin
      n_start[k] = v_start[k];  n_end[k] = v_end[k];  n_cnt[k] = v_cnt[k];
    end
    id_loop_end = 1'b0;
    // end of the innermost loop body? (not for LOOP / branches themselves)
    if (!di.is_loop && !di.is_branch && v_depth != 0 && pc_d == v_end[v_depth - 1]) begin
      id_loop_end = 1'b1;
      if (v_cnt[v_depth - 1] > 1) begin
        npc = {1'b0, v_start[v_depth - 1]};
        n_cnt[v_depth - 1] = v_cnt[v_depth - 1] - 1;
      end else begin
        n_depth = v_depth - 1'b1;                       // inner loop finished
        if (v_depth == 2'd2 && pc_d == v_end[0]) begin  // outer ends here too
          if (v_cnt[0] > 1) begin
            npc = {1'b0, v_start[0]};
            n_cnt[0] = v_cnt[0] - 1;
          end else begin
            n_depth = 2'd0;
          end
        end
      end
    end
  end

  // The ID instruction is accepted into RR ("commit") unless the RR
  // instruction redirects the program or raises an exception.
  wire commit = issue && !redirect && !raise;

  // ===========================================================================
  // FSM and fetch
  // ===========================================================================
  always_comb begin
    state_n    = state;
    imem_rd_en = 1'b0;
    imem_raddr = npc[IMEM_AW-1:0];
    unique case (state)
      S_IDLE:  if (start) state_n = S_INIT;
      S_INIT:  begin imem_rd_en = 1'b1; imem_raddr = pc_start; state_n = S_RUN; end
      S_RUN: begin
        if (dma_err || raise)            state_n = S_ERROR;
        else if (commit && di.is_halt)   state_n = S_DRAIN;
        if (redirect) begin
          imem_rd_en = 1'b1;
          imem_raddr = redirect_tgt[IMEM_AW-1:0];
        end else if (issue) begin
          imem_rd_en = 1'b1;
        end
      end
      S_DRAIN: if (dma_err || raise) state_n = S_ERROR; else if (drain_cnt == 0) state_n = S_DONE;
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
      rr_valid  <= 1'b0;
    end else begin
      state <= state_n;

      // PC of the instruction that will be in ID next clock
      if (state == S_INIT)        pc_d <= pc_start;
      else if (in_run && redirect) pc_d <= redirect_tgt[IMEM_AW-1:0];
      else if (issue)             pc_d <= npc[IMEM_AW-1:0];

      // ID -> RR
      rr_valid <= (state == S_INIT) ? 1'b0 : (commit && !di.is_halt);
      if (issue) begin
        rr_ir      <= ir;
        rr_pc      <= pc_d;
        rr_npc_ovf <= npc[IMEM_AW] && !di.is_halt && !di.is_branch && !di.is_loop;
      end

      // DRAIN: 9 clocks covers the longest result (VDOT/VRSUM) after RR
      if (commit && di.is_halt)   drain_cnt <= 4'd9;
      else if (drain_cnt != 0)    drain_cnt <= drain_cnt - 1'b1;

      if (raise) begin
        err_code <= exc;    err_pc <= rr_pc;
      end else if ((in_run || state == S_DRAIN) && dma_err) begin
        err_code <= E_DMA;  err_pc <= rr_pc;
      end
    end
  end

  assign busy   = (state != S_IDLE);
  assign done   = (state == S_DONE);
  assign err    = (state == S_ERROR);
  assign retire = go;

  // ===========================================================================
  // Loop stack, scoreboard, DMA counters
  // ===========================================================================
  always_ff @(posedge clk) begin
    if (!rst_n || state == S_INIT) begin
      ldepth <= '0;
    end else if (in_run || state == S_DRAIN) begin
      // the RR push (if any) always happens; ID's loop-end update only if
      // the ID instruction is accepted
      ldepth <= commit ? n_depth : (raise ? ldepth : v_depth);
      for (int k = 0; k < 2; k++) begin
        lstart[k] <= commit ? n_start[k] : v_start[k];
        lend[k]   <= commit ? n_end[k]   : v_end[k];
        lcnt[k]   <= commit ? n_cnt[k]   : v_cnt[k];
      end
    end
  end

  always_ff @(posedge clk) begin
    for (int r = 0; r < 16; r++) begin
      if (!rst_n || state == S_INIT) begin
        vcnt[r] <= '0;
        scnt[r] <= '0;
      end else begin
        if (commit && di.wr_v && di_d == r)                      vcnt[r] <= 3'd3;
        else if (vcnt[r] != 0)                                   vcnt[r] <= vcnt[r] - 1'b1;
        if (commit && di.wr_s && di_d == r && r != 0)            scnt[r] <= 3'd3;
        else if (commit && di.wr_sred && di_d == r && r != 0)    scnt[r] <= 3'd6;
        else if (scnt[r] != 0)                                   scnt[r] <= scnt[r] - 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rstn) begin                      // DMA keeps running through SOFT_RESET
      rd_out <= '0;
      wr_out <= '0;
    end else begin
      rd_out <= rd_out + 4'(go && rop == OP_DMARD) - 4'(dma_done_rd);
      wr_out <= wr_out + 4'(go && rop == OP_DMAWR) - 4'(dma_done_wr);
    end
  end

  // ===========================================================================
  // Scalar register file writes
  // ===========================================================================
  assign pi_we  = go && dr.is_mem && fp && (fa != 4'd0);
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
    unique case (rop)
      OP_SLI:   alu = imm18;
      OP_SLUI:  alu = {rr_ir[15:0], rs_d[15:0]};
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
      s1_we <= go && dr.wr_s && (fd != 4'd0);
      s2_we <= s1_we;  s3_we <= s2_we;  s4_we <= s3_we;
    end
  end

  always_ff @(posedge clk) begin
    // EX1
    s1_rd  <= fd;
    s1_res <= alu;
    s1_mul <= (rop == OP_SMUL);
    s1_ld  <= (rop == OP_SLD);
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
  // Vector datapath and load/store unit (driven from RR)
  // ===========================================================================
  logic [N*W-1:0] st_row, ld_row;
  logic [31:0]    ld_scalar;
  logic           vdp_sat;
  logic           vrf_we;   logic [3:0] vrf_widx;  logic [N*W-1:0] vrf_wrow;

  wire      v_go = go && dr.is_vec;
  pe_ctrl_t v_ctrl;
  always_comb begin
    // operand selects come straight from the decoder; only the write
    // enables depend on whether the instruction really executes
    v_ctrl       = vop_ctrl(vop_t'(dr.vop), fsh, fz);
    v_ctrl.p_we  = v_ctrl.p_we  && v_go;
    v_ctrl.vd_we = v_ctrl.vd_we && v_go;
  end

  wire [W-1:0] st_elem = sat16(rs_d);
  mem_op_t     lsu_op;
  always_comb begin
    if (go) lsu_op = rmop;
    else    lsu_op = MEM_NONE;
  end

  simd_vdp #(.N(N)) u_vdp (
    .clk(clk), .rstn(rst_n), .ce(1'b1),
    .ctrl    (v_ctrl),
    .va_idx  ((rop == OP_VST) ? fd : fa),
    .vb_idx  (fb),
    .vd_idx  (fd),
    .c_lane  (fc[LB-1:0]),
    .scalar  ((rop == OP_VBCAST) ? rs_a : rs_b),
    .shuf_op (dr.shuf),
    .is_load (go && rop == OP_VLD),
    .red_en  (v_go && (rop == OP_VDOT || rop == OP_VRSUM)),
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
  assign res_we   = go && rop == OP_SOUT;
  assign res_idx  = rr_ir[2:0];
  assign res_data = rs_a;

  wire sst_sat = go && rop == OP_SST && ($signed(rs_d) > 32'sd32767 || $signed(rs_d) < -32'sd32768);
  assign sat = vdp_sat || sst_sat;

  assign dma_cmd_valid = go && dr.is_dma;
  assign dma_cmd_wr    = (rop == OP_DMAWR);
  assign dma_cmd_ddr   = rs_a;
  assign dma_cmd_row   = rs_b[DMEM_AW-1:LB];
  assign dma_cmd_rows  = rs_c[LB+1 +: RW+1];          // bytes / (2N)

endmodule
