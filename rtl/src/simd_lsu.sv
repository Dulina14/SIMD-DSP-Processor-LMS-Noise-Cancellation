// =============================================================================
// simd_lsu.sv  -  Load/Store Unit + Local Data Memory (N banks)
// EN4021 Advanced Digital Systems - SIMD processor
//
// Local Data Memory: 16,384 elements of 16 bits, split into N banks.
//   element e lives in bank (e mod N), row (e / N)
//   so one ROW = N consecutive elements = one vector register.
//   A vector load reads the same row of every bank in ONE clock.
//
// Each bank is a true dual-port block RAM:
//   port A : the processor (VLD, VST, SLD, SST), through the pipeline below
//   port B : the DMA, one whole row per access (DMA moves rows, not elements)
//
// Pipeline (the Control Unit gives op + element address in ID, cycle t):
//   edge t+1   request registered (address, store data, bank write-enables)
//   edge t+2   block RAM: store written / load row read
//   edge t+3   load data registered  ->  ld_row / ld_scalar valid in cycle t+3
//              (this is exactly when simd_vdp and the scalar unit need it)
//
// A store writes at edge t+2 and a later load reads at edge >= t+3, so a load
// always sees every earlier store (program order). The DMA and the processor
// are NOT checked against each other: the program must use DMAWAIT.
//
// Address checks (misaligned VLD/VST, out of range) are done by the Control
// Unit in ID, before the request gets here.
// =============================================================================
`timescale 1ns/1ps

module simd_lsu
  import simd_pkg::*;
#(
  parameter int N       = 8,
  parameter int DMEM_AW = 14                    // 2^14 = 16,384 elements
)(
  input  logic                 clk,
  input  logic                 rstn,
  input  logic                 ce,

  // ----------------------------------------------- request (ID, cycle t)
  input  mem_op_t              op,
  input  logic [DMEM_AW-1:0]   addr,           // element address
  input  logic [N*W-1:0]       st_row,         // VST data
  input  logic [W-1:0]         st_elem,        // SST data (already saturated)

  // ------------------------------------------- load results (cycle t+3)
  output logic [N*W-1:0]       ld_row,         // VLD
  output logic [31:0]          ld_scalar,      // SLD, sign-extended

  // -------------------------------------------- DMA port (row access)
  input  logic                 dma_en,
  input  logic                 dma_we,
  input  logic [DMEM_AW-$clog2(N)-1:0] dma_row,
  input  logic [N*W-1:0]       dma_wdata,
  output logic [N*W-1:0]       dma_rdata       // one clock after dma_en
);

  localparam int LB = $clog2(N);
  localparam int RW = DMEM_AW - LB;            // row address width

  // ===========================================================================
  // Stage 1 (edge t+1): register the request
  // ===========================================================================
  logic [RW-1:0]   row1;
  logic [LB-1:0]   bank1;
  logic [N-1:0]    we1;
  logic [N*W-1:0]  wd1;
  logic            en1;

  wire [RW-1:0] row0  = addr[DMEM_AW-1:LB];
  wire [LB-1:0] bank0 = addr[LB-1:0];

  always_ff @(posedge clk) begin
    if (!rstn) begin
      we1 <= '0; en1 <= 1'b0;
    end else if (ce) begin
      en1  <= (op != MEM_NONE);
      for (int i = 0; i < N; i++)
        we1[i] <= (op == MEM_VST) || (op == MEM_SST && bank0 == LB'(i));
    end
  end

  always_ff @(posedge clk) begin
    if (ce) begin
      row1  <= row0;
      bank1 <= bank0;
      for (int i = 0; i < N; i++)
        wd1[i*W +: W] <= (op == MEM_SST) ? st_elem : st_row[i*W +: W];
    end
  end

  // ===========================================================================
  // Stage 2 (edge t+2): the banks
  // ===========================================================================
  logic [N*W-1:0] rd2;

  for (genvar i = 0; i < N; i++) begin : g_bank
    simd_dmem_bank #(.W(W), .AW(RW)) u_bank (
      .clk     (clk),
      .a_en    (ce && en1),
      .a_we    (we1[i]),
      .a_addr  (row1),
      .a_wdata (wd1[i*W +: W]),
      .a_rdata (rd2[i*W +: W]),
      .b_en    (dma_en),
      .b_we    (dma_we),
      .b_addr  (dma_row),
      .b_wdata (dma_wdata[i*W +: W]),
      .b_rdata (dma_rdata[i*W +: W])
    );
  end

  logic [LB-1:0] bank2;
  always_ff @(posedge clk)
    if (ce) bank2 <= bank1;

  // ===========================================================================
  // Stage 3 (edge t+3): register the load result
  // ===========================================================================
  always_ff @(posedge clk) begin
    if (ce) begin
      ld_row    <= rd2;
      ld_scalar <= 32'($signed(rd2[int'(bank2)*W +: W]));   // pick the bank, sign-extend
    end
  end

endmodule


// =============================================================================
// One bank: true dual-port block RAM, W bits x 2^AW rows.
// Written in Vivado's standard template so it maps onto a RAMB36/RAMB18.
// Read-first: a read in the same clock as a write returns the OLD data.
// =============================================================================
module simd_dmem_bank #(
  parameter int W  = 16,
  parameter int AW = 11
)(
  input  logic          clk,
  input  logic          a_en, a_we,
  input  logic [AW-1:0] a_addr,
  input  logic [W-1:0]  a_wdata,
  output logic [W-1:0]  a_rdata,
  input  logic          b_en, b_we,
  input  logic [AW-1:0] b_addr,
  input  logic [W-1:0]  b_wdata,
  output logic [W-1:0]  b_rdata
);

  (* ram_style = "block" *)
  logic [W-1:0] mem [0:(1<<AW)-1];

  always_ff @(posedge clk)
    if (a_en) begin
      a_rdata <= mem[a_addr];
      if (a_we) mem[a_addr] <= a_wdata;
    end

  always_ff @(posedge clk)
    if (b_en) begin
      b_rdata <= mem[b_addr];
      if (b_we) mem[b_addr] <= b_wdata;
    end

  initial for (int i = 0; i < (1<<AW); i++) mem[i] = '0;   // simulation only

endmodule
