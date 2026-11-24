// =============================================================================
// simd_pkg.sv  -  shared parameters and control-signal encodings
// EN4021 Advanced Digital Systems - SIMD processor
//
// The Control Unit's decoder and every PE must agree on these codes, so they
// live in one package. See docs/ISA_Specification.md and
// diagrams/PE_Internals.drawio.
// =============================================================================
package simd_pkg;

  // ---------------------------------------------------------------- widths
  localparam int W    = 16;   // element width (Q1.15)
  localparam int PW   = 2*W;  // product width (Q2.30)
  localparam int ACCW = 48;   // accumulator width (DSP48E1 P register)
  localparam int SHW  = 5;    // width of the sh field

  // ------------------------------------------------- B mux select (b_sel)
  localparam logic [1:0] B_VB     = 2'd0;  // vb[i]  - normal element-wise
  localparam logic [1:0] B_VBC    = 2'd1;  // vb[c]  - one lane to all (VEMAC)
  localparam logic [1:0] B_SCALAR = 2'd2;  // scalar - VSADD / VSMUL / VSMAC

  // --------------------------------------- Z mux select (z_sel), ALU input 1
  localparam logic [1:0] Z_ZERO = 2'd0;    // 0
  localparam logic [1:0] Z_A    = 2'd1;    // a (sign-extended)
  localparam logic [1:0] Z_P    = 2'd2;    // P feedback (accumulate)

  // --------------------------------------- X mux select (x_sel), ALU input 2
  localparam logic [1:0] X_ZERO = 2'd0;    // 0
  localparam logic [1:0] X_MUL  = 2'd1;    // a*b (sign-extended)
  localparam logic [1:0] X_B    = 2'd2;    // b (sign-extended)

  // ------------------------------------------------ R mux select (res_sel)
  localparam logic RES_ARITH = 1'b0;       // round/shift/saturate path
  localparam logic RES_SHUF  = 1'b1;       // lane shuffle network

  // --------------------------------------------- per-PE control bundle
  // Produced by the decoder in ID and fed to all N PEs at the same time.
  // The PE delays each field internally so it reaches the stage that uses it
  // together with that instruction's data.
  typedef struct packed {
    logic [1:0]     b_sel;    // used in ID
    logic [1:0]     z_sel;    // used in EX2
    logic [1:0]     x_sel;    // used in EX2
    logic           alu_sub;  // used in EX2
    logic           p_we;     // used in EX2 (end): write P / acc
    logic [SHW-1:0] sh;       // used in WB
    logic           res_sel;  // used in WB
    logic           vd_we;    // used in WB: write element i of vd
  } pe_ctrl_t;

  // A bubble: changes nothing. The Control Unit sends this when ID stalls.
  localparam pe_ctrl_t PE_NOP = '0;

endpackage
