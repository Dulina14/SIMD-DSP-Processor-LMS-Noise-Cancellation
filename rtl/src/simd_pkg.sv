// =============================================================================
// simd_pkg.sv  -  shared parameters and control-signal encodings
// EN4021 Advanced Digital Systems - SIMD processor
//
// The Control Unit's decoder and every PE must agree on these codes, so they
// live in one package. See docs/ISA_Specification.md and
// diagrams/PE_Internals.drawio.
// =============================================================================
`timescale 1ns/1ps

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

  // ------------------------------------------ load/store unit operations
  typedef enum logic [2:0] {
    MEM_NONE, MEM_VLD, MEM_VST, MEM_SLD, MEM_SST
  } mem_op_t;

  // --------------------------------------- lane shuffle network (shuf_op)
  localparam logic [1:0] SHUF_NONE  = 2'd0;
  localparam logic [1:0] SHUF_SLIDE = 2'd1;  // vd = [s, va0 .. va(N-2)]
  localparam logic [1:0] SHUF_PERM  = 2'd2;  // vd[i] = va[vb[i] mod N]
  localparam logic [1:0] SHUF_BCAST = 2'd3;  // vd[i] = s

  // ------------------------------------------------ vector PE operations
  // What the PEs do for each vector instruction. Loads, stores and
  // shuffles use VOP_NONE / VOP_SHUF; the rest of their work is elsewhere.
  typedef enum logic [3:0] {
    VOP_NONE, VOP_ADD, VOP_SUB, VOP_SADD, VOP_MUL, VOP_SMUL,
    VOP_MAC, VOP_MSU, VOP_SMAC, VOP_EMAC, VOP_ACLR, VOP_RDACC,
    VOP_DOT, VOP_RSUM, VOP_SHUF
  } vop_t;

  // The PE control table (diagrams/PE_Internals.drawio). The decoder in the
  // Control Unit calls this, so the table exists in exactly one place.
  //   sh : shift from the instruction (multiplies, VRDACC, VDOT, VRSUM)
  //   z  : the .Z bit: a MAC starts a new sum instead of adding to acc
  function automatic pe_ctrl_t vop_ctrl(vop_t op, logic [SHW-1:0] sh, logic z);
    pe_ctrl_t c;
    c = PE_NOP;
    unique case (op)
      VOP_ADD:   begin c.b_sel = B_VB;     c.z_sel = Z_A;    c.x_sel = X_B;   c.p_we = 1'b1; c.vd_we = 1'b1; end
      VOP_SUB:   begin c.b_sel = B_VB;     c.z_sel = Z_A;    c.x_sel = X_B;   c.alu_sub = 1'b1; c.p_we = 1'b1; c.vd_we = 1'b1; end
      VOP_SADD:  begin c.b_sel = B_SCALAR; c.z_sel = Z_A;    c.x_sel = X_B;   c.p_we = 1'b1; c.vd_we = 1'b1; end
      VOP_MUL:   begin c.b_sel = B_VB;     c.z_sel = Z_ZERO; c.x_sel = X_MUL; c.p_we = 1'b1; c.vd_we = 1'b1; c.sh = sh; end
      VOP_SMUL:  begin c.b_sel = B_SCALAR; c.z_sel = Z_ZERO; c.x_sel = X_MUL; c.p_we = 1'b1; c.vd_we = 1'b1; c.sh = sh; end
      VOP_MAC:   begin c.b_sel = B_VB;     c.z_sel = z ? Z_ZERO : Z_P; c.x_sel = X_MUL; c.p_we = 1'b1; end
      VOP_MSU:   begin c.b_sel = B_VB;     c.z_sel = z ? Z_ZERO : Z_P; c.x_sel = X_MUL; c.alu_sub = 1'b1; c.p_we = 1'b1; end
      VOP_SMAC:  begin c.b_sel = B_SCALAR; c.z_sel = z ? Z_ZERO : Z_P; c.x_sel = X_MUL; c.p_we = 1'b1; end
      VOP_EMAC:  begin c.b_sel = B_VBC;    c.z_sel = z ? Z_ZERO : Z_P; c.x_sel = X_MUL; c.p_we = 1'b1; end
      VOP_ACLR:  begin c.z_sel = Z_ZERO;   c.x_sel = X_ZERO; c.p_we = 1'b1; end
      VOP_RDACC: begin c.vd_we = 1'b1; c.sh = sh; end
      VOP_DOT:   begin c.b_sel = B_VB;     c.z_sel = Z_ZERO; c.x_sel = X_MUL; c.p_we = 1'b1; c.sh = sh; end
      VOP_RSUM:  begin c.sh = sh; end
      VOP_SHUF:  begin c.res_sel = RES_SHUF; c.vd_we = 1'b1; end
      default:   c = PE_NOP;
    endcase
    return c;
  endfunction

endpackage
