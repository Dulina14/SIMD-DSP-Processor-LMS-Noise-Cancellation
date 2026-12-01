// =============================================================================
// tb_simd_core.sv  -  runs real assembly programs on simd_core
//
//   vvp core.vvp +TEST=../tests/lms_anc
//
// The testbench plays the ARM and the DMA:
//   * writes prog.hex into the Instruction Memory through the IMEM write port
//   * sets ARG1-15 from args.hex and pulses START
//   * behaves as a simple DMA engine + DDR memory (ddr_in.hex), with a fixed
//     start-up latency per transfer and one row per clock after that
//   * waits for DONE or ERROR, then compares DDR (ddr_exp.hex), RESULT0-7
//     (res_exp.hex), ERR_CODE / ERR_PC and STATUS.SAT with meta.hex
// Test files are made by tools/gen_core_tests.py.
// =============================================================================
`timescale 1ns/1ps

module tb_simd_core;
  import simd_pkg::*;

  localparam int N = 8, DMEM_AW = 14, IMEM_AW = 10, LB = 3, RW = DMEM_AW - LB;
  localparam int DDR_WORDS = 1 << 15;
  localparam logic [31:0] DDR_BASE = 32'h1000_0000;
  localparam int DMA_LATENCY = 20;          // clocks before the first row moves

  logic clk = 0, rstn = 0;
  always #5 clk = ~clk;

  // --------------------------------------------------------------- DUT
  logic               start = 0, soft_reset = 0;
  logic [IMEM_AW-1:0] pc_start = 0;
  logic [15*32-1:0]   args = '0;
  logic               imem_we = 0;
  logic [IMEM_AW-1:0] imem_waddr = 0;
  logic [31:0]        imem_wdata = 0;
  wire                busy, done, err, sat, retire, res_we;
  wire  [3:0]         err_code;
  wire  [IMEM_AW-1:0] err_pc;
  wire  [2:0]         res_idx;
  wire  [31:0]        res_data;
  wire                dma_cmd_valid, dma_cmd_wr;
  logic               dma_cmd_ready;
  wire  [31:0]        dma_cmd_ddr;
  wire  [RW-1:0]      dma_cmd_row;
  wire  [RW:0]        dma_cmd_rows;
  logic               dma_done_rd = 0, dma_done_wr = 0, dma_err = 0;
  logic               dmem_b_en = 0, dmem_b_we = 0;
  logic [RW-1:0]      dmem_b_row = 0;
  logic [N*W-1:0]     dmem_b_wdata = 0;
  wire  [N*W-1:0]     dmem_b_rdata;

  simd_core #(.N(N), .DMEM_AW(DMEM_AW), .IMEM_AW(IMEM_AW)) dut (.*);

  // ------------------------------------------------------- DDR + DMA model
  logic [15:0] ddr [0:DDR_WORDS-1];

  bit          q_wr   [0:4];
  logic [31:0] q_ddr  [0:4];
  int          q_row  [0:4];
  int          q_rows [0:4];
  int          q_n = 0;

  assign dma_cmd_ready = (q_n < 4);

  always @(posedge clk)
    if (dma_cmd_valid && dma_cmd_ready) begin
      q_wr[q_n] = dma_cmd_wr;  q_ddr[q_n] = dma_cmd_ddr;
      q_row[q_n] = dma_cmd_row; q_rows[q_n] = dma_cmd_rows;
      q_n = q_n + 1;
    end

  // one command at a time, in order
  bit   c_wr;  logic [31:0] c_ddr;  int c_row, c_rows, w;
  initial begin
    forever begin
      @(posedge clk);
      if (q_n > 0) begin
        c_wr = q_wr[0]; c_ddr = q_ddr[0]; c_row = q_row[0]; c_rows = q_rows[0];
        repeat (DMA_LATENCY) @(posedge clk);
        w = (c_ddr - DDR_BASE) / 2;                 // DDR word index
        for (int r = 0; r < c_rows; r++) begin
          @(negedge clk);
          dmem_b_en = 1; dmem_b_row = c_row + r;
          if (!c_wr) begin                          // DDR -> DMEM
            dmem_b_we = 1;
            for (int i = 0; i < N; i++) dmem_b_wdata[i*W +: W] = ddr[w + r*N + i];
          end else begin                            // DMEM -> DDR (1-clock read)
            dmem_b_we = 0;
            @(negedge clk);
            dmem_b_en = 0;
            for (int i = 0; i < N; i++) ddr[w + r*N + i] = dmem_b_rdata[i*W +: W];
          end
        end
        @(negedge clk);
        dmem_b_en = 0; dmem_b_we = 0;
        if (c_wr) dma_done_wr = 1; else dma_done_rd = 1;
        @(negedge clk);
        dma_done_wr = 0; dma_done_rd = 0;
        for (int k = 0; k < 4; k++) begin
          q_wr[k] = q_wr[k+1]; q_ddr[k] = q_ddr[k+1]; q_row[k] = q_row[k+1]; q_rows[k] = q_rows[k+1];
        end
        q_n = q_n - 1;
      end
    end
  end

  // ------------------------------------------------- RESULT, SAT, counters
  logic [31:0] results [0:7];
  bit          sat_seen = 0;
  int          cycles = 0, instrs = 0;

  always @(posedge clk) begin
    if (res_we) results[res_idx] <= res_data;
    if (sat)    sat_seen <= 1;
    if (busy)   cycles <= cycles + 1;
    if (retire) instrs <= instrs + 1;
  end

  // sampled in the clock where DONE is high
  bit pending_at_done = 0;
  always @(posedge clk) if (done) begin
    for (int r = 0; r < 16; r++) if (dut.scnt[r] != 0 || dut.vcnt[r] != 0) pending_at_done = 1;
    if (dut.s1_we || dut.s2_we || dut.s3_we || dut.s4_we || dut.red_we || dut.vrf_we) pending_at_done = 1;
  end

  // ================================================================ test
  string       dir;
  logic [31:0] prog    [0:(1<<IMEM_AW)-1];
  logic [31:0] argv    [0:14];
  logic [31:0] res_exp [0:7];
  logic [31:0] meta    [0:5];
  logic [15:0] ddr_exp [0:DDR_WORDS-1];
  int errors = 0, bad;

  initial begin
    if (!$value$plusargs("TEST=%s", dir)) dir = "../tests/isa_test";
    $readmemh({dir, "/prog.hex"},    prog);
    $readmemh({dir, "/args.hex"},    argv);
    $readmemh({dir, "/res_exp.hex"}, res_exp);
    $readmemh({dir, "/meta.hex"},    meta);
    for (int i = 0; i < DDR_WORDS; i++) ddr[i] = 16'h0000;
    $readmemh({dir, "/ddr_in.hex"},  ddr);
    $readmemh({dir, "/ddr_exp.hex"}, ddr_exp);
    for (int k = 0; k < 8; k++) results[k] = 0;

    repeat (3) @(negedge clk);
    rstn = 1;

    // the "ARM": program into IMEM, ARGs, START
    for (int k = 0; k < meta[5]; k++) begin
      @(negedge clk); imem_we = 1; imem_waddr = k; imem_wdata = prog[k];
    end
    @(negedge clk); imem_we = 0;
    for (int k = 0; k < 15; k++) args[k*32 +: 32] = argv[k];
    @(negedge clk); start = 1;
    @(negedge clk); start = 0;

    fork
      begin wait (done || err); #1; end
      begin repeat (2_000_000) @(posedge clk); $display("ERROR: timeout"); errors++; end
    join_any
    disable fork;
    repeat (2) @(negedge clk);

    // ------------------------------------------------ compare
    if (err) begin end
    if (meta[0] != 0) begin
      if (!(dut.state == dut.S_IDLE && err_code == meta[0][3:0] && err_pc == meta[1][IMEM_AW-1:0])) begin
        errors++;
        $display("ERROR: expected exception %0d at PC %0d, got code %0d at PC %0d",
                 meta[0], meta[1], err_code, err_pc);
      end
    end else if (err_code != 0) begin
      errors++;
      $display("ERROR: unexpected exception %0d at PC %0d", err_code, err_pc);
    end
    for (int k = 0; k < 8; k++)
      if (meta[2][k] && results[k] !== res_exp[k]) begin
        errors++;
        $display("ERROR: RESULT%0d = %0d (0x%08h), expected %0d (0x%08h)",
                 k, $signed(results[k]), results[k], $signed(res_exp[k]), res_exp[k]);
      end
    begin
      bad = 0;
      for (int i = 0; i < meta[3]; i++)
        if (ddr[i] !== ddr_exp[i]) begin
          if (bad < 5) $display("ERROR: DDR word %0d = %0d, expected %0d",
                                i, $signed(ddr[i]), $signed(ddr_exp[i]));
          bad++;
        end
      if (bad) begin errors++; $display("       %0d DDR words differ", bad); end
    end
    // an exception must leave no trace: the faulting instruction did nothing
    if (meta[0] != 0 && dut.u_lsu.g_bank[0].u_bank.mem[0] !== 16'd0) begin
      errors++; $display("ERROR: the faulting instruction still wrote DMEM[0]");
    end
    // at DONE every result must already be written back (DRAIN long enough)
    if (meta[0] == 0 && pending_at_done) begin
      errors++; $display("ERROR: results still in the pipeline when DONE was raised");
    end
    if (meta[4] != 2 && sat_seen != meta[4][0]) begin
      errors++; $display("ERROR: STATUS.SAT = %0d, expected %0d", sat_seen, meta[4]);
    end

    $display("");
    $display("==================================================");
    $display(" TEST    : %s", dir);
    $display(" CYCLES  : %0d   INSTRUCTIONS: %0d", cycles, instrs);
    $display(" ERRORS  : %0d", errors);
    $display(" RESULT  : %s", errors == 0 ? "PASS" : "FAIL");
    $display("==================================================");
    $finish;
  end

endmodule
