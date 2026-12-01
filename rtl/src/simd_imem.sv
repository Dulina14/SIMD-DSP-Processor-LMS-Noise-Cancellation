// =============================================================================
// simd_imem.sv  -  Instruction Memory: 1,024 x 32 bits (one block RAM)
// EN4021 Advanced Digital Systems - SIMD processor
//
//   write port : the ARM, through simd_csr (address window 0x1000-0x1FFF)
//   read port  : the Control Unit's fetch stage
//
// The read is synchronous: give the address in cycle t, the instruction is on
// rdata in cycle t+1 (that is how a block RAM works). rd_en = 0 holds rdata,
// which the fetch stage uses to stall.
// =============================================================================
`timescale 1ns/1ps

module simd_imem #(
  parameter int AW = 10                 // 2^10 = 1,024 instructions
)(
  input  logic          clk,

  input  logic          we,
  input  logic [AW-1:0] waddr,
  input  logic [31:0]   wdata,

  input  logic          rd_en,
  input  logic [AW-1:0] raddr,
  output logic [31:0]   rdata
);

  (* ram_style = "block" *)
  logic [31:0] mem [0:(1<<AW)-1];

  always_ff @(posedge clk)
    if (we) mem[waddr] <= wdata;

  always_ff @(posedge clk)
    if (rd_en) rdata <= mem[raddr];

  // Simulation only: start as NOPs (opcode 0)
  initial for (int i = 0; i < (1<<AW); i++) mem[i] = '0;

endmodule
