// =============================================================================
// tb_simd_lsu.sv  -  self-checking testbench for the load/store unit + DMEM
//
// A model memory (16,384 elements) is updated in program order. Checked:
//   * every VLD row and SLD element arrives in cycle t+3 with the right value
//   * stores are visible to every later load (program order)
//   * the DMA port reads and writes whole rows, with one clock of latency
//   * data written by the DMA is seen by the processor and vice versa
//   * random freezes (ce = 0) do not lose or repeat anything
//
// Run:  iverilog -g2012 -o lsu.vvp ../src/simd_pkg.sv ../src/simd_lsu.sv tb_simd_lsu.sv
//       vvp lsu.vvp
// =============================================================================
`timescale 1ns/1ps

module tb_simd_lsu;
  import simd_pkg::*;

  localparam int N = 8, DMEM_AW = 14, LB = $clog2(N), RW = DMEM_AW - LB;
  localparam int DEPTH = 1 << DMEM_AW;

  logic clk = 0, rstn = 0, ce = 0;
  always #5 clk = ~clk;

  mem_op_t              op;
  logic [DMEM_AW-1:0]   addr;
  logic [N*W-1:0]       st_row;
  logic [W-1:0]         st_elem;
  wire  [N*W-1:0]       ld_row;
  wire  [31:0]          ld_scalar;
  logic                 dma_en = 0, dma_we = 0;
  logic [RW-1:0]        dma_row = 0;
  logic [N*W-1:0]       dma_wdata = 0;
  wire  [N*W-1:0]       dma_rdata;

  simd_lsu #(.N(N), .DMEM_AW(DMEM_AW)) dut (.*);

  // ------------------------------------------------------------ model
  int mem [0:DEPTH-1];
  int errors = 0, checks = 0, n_ld = 0, n_st = 0;

  // expected load results, indexed by the enabled edge they must be seen at
  localparam int MAXE = 200000;
  bit   exp_v   [MAXE];
  bit   exp_vec [MAXE];
  int   exp_val [MAXE][0:N-1];
  int   edge_no = 0;

  function automatic int rnd16();
    return $signed($urandom_range(0, 65535)) - 32768;
  endfunction

  task automatic idle();
    op = MEM_NONE; addr = '0; st_row = '0; st_elem = '0;
  endtask

  // One processor request. lo/hi: element range to use (vector ops aligned).
  task automatic issue(mem_op_t o, int a);
    int e;
    @(negedge clk);
    e = edge_no + 4;                  // captured at edge_no+1; result checked 3 edges later
    ce = 1; idle(); op = o; addr = a;
    case (o)
      MEM_VLD: begin
        exp_v[e] = 1; exp_vec[e] = 1;
        for (int i = 0; i < N; i++) exp_val[e][i] = mem[a + i];
        n_ld++;
      end
      MEM_SLD: begin
        exp_v[e] = 1; exp_vec[e] = 0; exp_val[e][0] = mem[a];
        n_ld++;
      end
      MEM_VST: begin
        for (int i = 0; i < N; i++) begin
          int v = rnd16();
          st_row[i*W +: W] = v; mem[a + i] = v;
        end
        n_st++;
      end
      MEM_SST: begin
        int v = rnd16();
        st_elem = v; mem[a] = v;
        n_st++;
      end
      default: ;
    endcase
    @(posedge clk);
  endtask

  task automatic bubble();
    @(negedge clk); ce = 1; idle(); @(posedge clk);
  endtask

  task automatic stall();
    @(negedge clk); ce = 0; @(posedge clk);
  endtask

  // Enabled-edge counter. Updated with <= so every process that wakes on
  // this edge still sees the OLD count (no race between processes).
  always @(posedge clk) if (rstn && ce) edge_no <= edge_no + 1;

  // checker: at each enabled edge, the result due at this edge
  int  ce_e;
  bit  ce_bad;
  always @(posedge clk) if (rstn && ce) begin
    ce_e = edge_no + 1;               // this edge's number (edge_no updates after)
    if (ce_e < MAXE && exp_v[ce_e]) begin
      ce_bad = 0;
      checks++;
      if (exp_vec[ce_e]) begin
        for (int i = 0; i < N; i++) if ($signed(ld_row[i*W +: W]) !== exp_val[ce_e][i]) ce_bad = 1;
      end else if ($signed(ld_scalar) !== exp_val[ce_e][0]) ce_bad = 1;
      if (ce_bad) begin
        errors++;
        $display("ERROR [%0t] %s: got %0d, model %0d", $time, exp_vec[ce_e] ? "VLD lane0" : "SLD",
                 exp_vec[ce_e] ? $signed(ld_row[0 +: W]) : $signed(ld_scalar), exp_val[ce_e][0]);
      end
    end
  end

  // DMA helpers (run in parallel with the processor; touch rows lo..hi only)
  task automatic dma_write(int r);
    @(negedge clk);
    dma_en = 1; dma_we = 1; dma_row = r;
    for (int i = 0; i < N; i++) begin
      int v = rnd16();
      dma_wdata[i*W +: W] = v; mem[r*N + i] = v;
    end
    @(negedge clk); dma_en = 0; dma_we = 0;
  endtask

  task automatic dma_read_check(int r);
    bit bad = 0;
    @(negedge clk); dma_en = 1; dma_we = 0; dma_row = r;
    @(negedge clk); dma_en = 0;
    checks++;
    for (int i = 0; i < N; i++) if ($signed(dma_rdata[i*W +: W]) !== mem[r*N + i]) bad = 1;
    if (bad) begin
      errors++;
      $display("ERROR [%0t] DMA read row %0d lane0: %0d, model %0d",
               $time, r, $signed(dma_rdata[0 +: W]), mem[r*N]);
    end
  endtask

  // random processor traffic in element range [lo, hi)
  task automatic cpu_random(int count, int lo, int hi);
    for (int k = 0; k < count; k++) begin
      int r = $urandom_range(0, 99);
      int a = $urandom_range(lo, hi - 1);
      if (r < 5)       bubble();
      else if (r < 10) stall();
      else case ($urandom_range(0, 3))
        0: issue(MEM_VLD, a - (a % N));
        1: issue(MEM_VST, a - (a % N));
        2: issue(MEM_SLD, a);
        3: issue(MEM_SST, a);
      endcase
    end
    repeat (4) bubble();
  endtask

  initial begin
    $display("simd_lsu testbench");
    idle();
    for (int i = 0; i < DEPTH; i++) mem[i] = 0;
    repeat (3) @(negedge clk);
    rstn = 1;

    // 1. processor only, a small area (lots of store -> load reuse)
    cpu_random(20000, 0, 256);
    // 2. processor only, the whole memory
    cpu_random(20000, 0, DEPTH);
    // 3. DMA writes rows, the processor reads them back
    for (int r = 0; r < 64; r++) dma_write(r);
    for (int r = 0; r < 64; r++) issue(MEM_VLD, r * N);
    for (int e = 0; e < 64 * N; e += 7) issue(MEM_SLD, e);
    repeat (4) bubble();
    // 4. the processor writes rows, the DMA reads them back
    for (int r = 100; r < 164; r++) issue(MEM_VST, r * N);
    repeat (4) bubble();
    for (int r = 100; r < 164; r++) dma_read_check(r);
    // 5. both at once, on different halves of the memory
    fork
      cpu_random(20000, 0, DEPTH / 2);
      for (int k = 0; k < 4000; k++) begin
        int r = $urandom_range(DEPTH / N / 2, DEPTH / N - 1);
        if ($urandom_range(0, 1)) dma_write(r); else dma_read_check(r);
      end
    join

    $display("--------------------------------------------");
    $display("%0d loads, %0d stores, %0d checks, %0d errors", n_ld, n_st, checks, errors);
    if (errors == 0) $display("PASS"); else $display("FAIL");
    $finish;
  end

endmodule
