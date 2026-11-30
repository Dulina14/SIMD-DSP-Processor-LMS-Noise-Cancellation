// =============================================================================
// simd_redtree.sv  -  pipelined reduction adder tree (VDOT / VRSUM)
// EN4021 Advanced Digital Systems - SIMD processor
//
// Adds the N lane accumulators into one number, then rounds, shifts and
// saturates it to 32 bits for a scalar register:
//
//     sd = sat32( (sum + 2^(sh-1)) >>> sh )        (no rounding when sh = 0)
//
//   level 1:  N/2 adders   (P0+P1, P2+P3, ...)        -> register
//   level 2:  N/4 adders                              -> register
//   ...       log2(N) levels in total
//   last:     round, shift, saturate                  -> register
//
// Latency = log2(N) + 1 clocks (4 for N = 8). One new sum can start every
// clock. Each level is one adder deep, so the tree never limits the clock.
// The sum grows by one bit per level, so it can never overflow.
// =============================================================================
`timescale 1ns/1ps

module simd_redtree #(
  parameter int N    = 8,
  parameter int ACCW = 48
)(
  input  logic                clk,
  input  logic                rstn,
  input  logic                ce,

  input  logic                in_valid,     // P values below belong to a VDOT/VRSUM
  input  logic [N*ACCW-1:0]   in_p,         // lane i = bits [i*ACCW +: ACCW]
  input  logic [4:0]          in_sh,
  input  logic [3:0]          in_sd,        // destination scalar register

  output logic                out_valid,
  output logic [3:0]          out_sd,
  output logic [31:0]         out_data,
  output logic                out_sat       // result was clamped to 32 bits
);

  localparam int L  = $clog2(N);            // number of adder levels
  localparam int SW = ACCW + L;             // width of the final sum

  // ---------------------------------------------------------------- levels
  // lvl[k] holds the N >> k partial sums after level k (lvl[0] = inputs).
  logic signed [SW-1:0] lvl  [0:L][0:N-1];
  logic                 vld  [0:L];
  logic [4:0]           shs  [0:L];
  logic [3:0]           sds  [0:L];

  always_comb begin
    for (int i = 0; i < N; i++)
      lvl[0][i] = SW'($signed(in_p[i*ACCW +: ACCW]));   // sign-extend to SW bits
    vld[0] = in_valid;
    shs[0] = in_sh;
    sds[0] = in_sd;
  end

  for (genvar k = 1; k <= L; k++) begin : g_level
    always_ff @(posedge clk) begin
      if (!rstn)    vld[k] <= 1'b0;
      else if (ce)  vld[k] <= vld[k-1];
    end
    always_ff @(posedge clk) begin
      if (ce) begin
        shs[k] <= shs[k-1];
        sds[k] <= sds[k-1];
        for (int i = 0; i < (N >> k); i++)
          lvl[k][i] <= lvl[k-1][2*i] + lvl[k-1][2*i+1];
      end
    end
  end

  // ---------------------------------------------- round, shift, saturate
  logic signed [SW:0]  sum, rnd, shifted;
  localparam logic signed [SW:0] MAX32 = (SW+1)'( 64'sd2147483647);
  localparam logic signed [SW:0] MIN32 = (SW+1)'(-64'sd2147483648);

  always_comb begin
    sum     = {lvl[L][0][SW-1], lvl[L][0]};
    rnd     = (shs[L] == 5'd0) ? '0 : ((SW+1)'(1) << (shs[L] - 5'd1));
    shifted = (sum + rnd) >>> shs[L];
  end

  always_ff @(posedge clk) begin
    if (!rstn)    out_valid <= 1'b0;
    else if (ce)  out_valid <= vld[L];
  end

  always_ff @(posedge clk) begin
    if (ce) begin
      out_sd <= sds[L];
      if (shifted > MAX32)      begin out_data <= 32'h7FFF_FFFF; out_sat <= vld[L]; end
      else if (shifted < MIN32) begin out_data <= 32'h8000_0000; out_sat <= vld[L]; end
      else                      begin out_data <= shifted[31:0];  out_sat <= 1'b0;  end
    end
  end

endmodule
