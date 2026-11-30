// =============================================================================
// simd_vrf.sv  -  Vector Register File: 16 registers x N lanes x W bits
// EN4021 Advanced Digital Systems - SIMD processor
//
//   2 read ports (A, B), combinational: the data appears in the same clock as
//   the address (the ID stage reads both source registers at once).
//   1 write port, written on the clock edge.
//
//   Write-through bypass: if a read asks for the register being written in this
//   same clock, it gets the NEW value. This saves one stall cycle on every
//   back-to-back dependency.
//
// 16 x 8 x 16 = 2,048 bits: small enough for flip-flops (no BRAM needed).
// =============================================================================
`timescale 1ns/1ps

module simd_vrf #(
  parameter int N = 8,
  parameter int W = 16
)(
  input  logic             clk,

  input  logic [3:0]       ra_idx,
  output logic [N*W-1:0]   ra_row,     // lane i = bits [i*W +: W]
  input  logic [3:0]       rb_idx,
  output logic [N*W-1:0]   rb_row,

  input  logic             we,
  input  logic [3:0]       w_idx,
  input  logic [N*W-1:0]   w_row
);

  logic [N*W-1:0] regs [0:15];

  always_ff @(posedge clk)
    if (we) regs[w_idx] <= w_row;

  assign ra_row = (we && w_idx == ra_idx) ? w_row : regs[ra_idx];
  assign rb_row = (we && w_idx == rb_idx) ? w_row : regs[rb_idx];

  // Registers start at 0 in simulation, like a cleared FPGA flip-flop.
  initial for (int r = 0; r < 16; r++) regs[r] = '0;

endmodule
