// =============================================================================
// simd_pe.sv  -  one Processing Element (lane i)
// EN4021 Advanced Digital Systems - SIMD processor
//
// Matches diagrams/PE_Internals.drawio (pipelined version).
//
//   ID   : B mux picks the second operand              -> A1, B1
//   EX1  : 16x16 signed multiply                       -> M, A2, B2
//   EX2  : sign-extend, Z/X mux, 48-bit add/sub        -> P (= acc[i])
//   WB   : round & shift, saturate, R mux              -> WB register
//
// Timing: control + operands presented in cycle t are captured at edge t+1.
// P holds the new value after edge t+3, vd_o / vd_we_o after edge t+4.
// One instruction can enter every clock; back-to-back MACs never stall
// because P feeds straight back into the Z mux.
//
// The PE has no FSM. It does what the control bundle says. All control fields
// enter in ID and are delayed inside the PE so that each one reaches its stage
// together with its own instruction's data.
//
// Written behaviourally (plain *, +, muxes) so Vivado can infer one DSP48E1:
// A1/B1 -> AREG/BREG, M -> MREG, P -> PREG.
// =============================================================================
`timescale 1ns/1ps

module simd_pe
  import simd_pkg::*;
(
  input  logic                clk,
  input  logic                rst_n,     // synchronous, active-low
  input  logic                ce,        // 1 = advance, 0 = freeze every stage

  // ---------------------------------------------------------- data in (ID)
  input  logic signed [W-1:0] va_i,      // element i of va
  input  logic signed [W-1:0] vb_i,      // element i of vb
  input  logic signed [W-1:0] vbc,       // vb[c], same for all lanes (VEMAC)
  input  logic signed [W-1:0] scalar,    // scalar, already saturated to 16 bits
  input  logic signed [W-1:0] shuf_i,    // lane shuffle network output for lane i

  // ------------------------------------------------------- control in (ID)
  input  pe_ctrl_t            ctrl,

  // --------------------------------------------------------------- outputs
  output logic signed [W-1:0]    vd_o,     // element i of vd
  output logic                   vd_we_o,  // write vd_o into the Vector RF
  output logic                   sat_o,    // this lane clamped (-> STATUS.SAT)
  output logic signed [ACCW-1:0] p_o       // P register -> reduction tree
);

  // ===========================================================================
  // ID: B mux
  // ===========================================================================
  logic signed [W-1:0] b_id;

  always_comb begin
    unique case (ctrl.b_sel)
      B_VBC:    b_id = vbc;
      B_SCALAR: b_id = scalar;
      default:  b_id = vb_i;
    endcase
  end

  // ===========================================================================
  // Pipeline registers
  // ===========================================================================
  // Data (no reset: lets Vivado pack them into the DSP48E1)
  logic signed [W-1:0]    a1, b1;          // end of ID
  logic signed [W-1:0]    a2, b2;          // end of EX1
  logic signed [PW-1:0]   m;               // end of EX1
  logic signed [ACCW-1:0] p;               // end of EX2 (accumulator)
  logic signed [W-1:0]    shuf1, shuf2, shuf3;

  // Control (reset to a bubble so nothing is written after reset)
  pe_ctrl_t ctrl1, ctrl2, ctrl3;

  // ---------------------------------------------------------- ID -> EX1
  always_ff @(posedge clk) begin
    if (!rst_n)      ctrl1 <= PE_NOP;
    else if (ce)     ctrl1 <= ctrl;
  end

  always_ff @(posedge clk) begin
    if (ce) begin
      a1    <= va_i;
      b1    <= b_id;
      shuf1 <= shuf_i;
    end
  end

  // ---------------------------------------------------------- EX1 -> EX2
  always_ff @(posedge clk) begin
    if (!rst_n)      ctrl2 <= PE_NOP;
    else if (ce)     ctrl2 <= ctrl1;
  end

  always_ff @(posedge clk) begin
    if (ce) begin
      m     <= a1 * b1;          // 16 x 16 signed -> 32
      a2    <= a1;               // keep a and b in step with the product
      b2    <= b1;
      shuf2 <= shuf1;
    end
  end

  // ===========================================================================
  // EX2: sign extension, Z mux, X mux, ALU, P register
  // ===========================================================================
  // Sign extension is just wiring: copy the sign bit into the new upper bits.
  wire signed [ACCW-1:0] a_ext = {{(ACCW-W){a2[W-1]}},  a2};
  wire signed [ACCW-1:0] b_ext = {{(ACCW-W){b2[W-1]}},  b2};
  wire signed [ACCW-1:0] m_ext = {{(ACCW-PW){m[PW-1]}}, m};

  logic signed [ACCW-1:0] z, x, alu;

  always_comb begin
    unique case (ctrl2.z_sel)
      Z_A:     z = a_ext;
      Z_P:     z = p;
      default: z = '0;
    endcase

    unique case (ctrl2.x_sel)
      X_MUL:   x = m_ext;
      X_B:     x = b_ext;
      default: x = '0;
    endcase

    alu = ctrl2.alu_sub ? (z - x) : (z + x);
  end

  always_ff @(posedge clk) begin
    if (!rst_n)      ctrl3 <= PE_NOP;
    else if (ce)     ctrl3 <= ctrl2;
  end

  // P = accumulator. Reset puts it in the CLEAR state.
  always_ff @(posedge clk) begin
    if (!rst_n)                  p <= '0;
    else if (ce && ctrl2.p_we)   p <= alu;
  end

  always_ff @(posedge clk) begin
    if (ce) shuf3 <= shuf2;
  end

  assign p_o = p;

  // ===========================================================================
  // WB: round & shift -> saturate -> R mux -> WB register
  // ===========================================================================
  // Round half up: (P + 2^(sh-1)) >>> sh. One extra bit so the add can't wrap.
  logic signed [ACCW:0] p_ext, rnd_add, shifted;

  always_comb begin
    p_ext   = {p[ACCW-1], p};
    rnd_add = (ctrl3.sh == '0) ? '0 : ({{ACCW{1'b0}}, 1'b1} << (ctrl3.sh - 1'b1));
    shifted = (p_ext + rnd_add) >>> ctrl3.sh;
  end

  // Saturate to W bits.
  localparam logic signed [ACCW:0] MAXV =  (1 <<< (W-1)) - 1;   //  32767
  localparam logic signed [ACCW:0] MINV = -(1 <<< (W-1));       // -32768

  logic signed [W-1:0] sat_val;
  logic                sat_hit;

  always_comb begin
    if (shifted > MAXV) begin
      sat_val = MAXV[W-1:0];
      sat_hit = 1'b1;
    end else if (shifted < MINV) begin
      sat_val = MINV[W-1:0];
      sat_hit = 1'b1;
    end else begin
      sat_val = shifted[W-1:0];
      sat_hit = 1'b0;
    end
  end

  // R mux
  wire signed [W-1:0] r = (ctrl3.res_sel == RES_SHUF) ? shuf3 : sat_val;

  // WB register
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      vd_we_o <= 1'b0;
      sat_o   <= 1'b0;
    end else if (ce) begin
      vd_we_o <= ctrl3.vd_we;
      // only a real arithmetic write can clamp
      sat_o   <= ctrl3.vd_we && (ctrl3.res_sel == RES_ARITH) && sat_hit;
    end
  end

  always_ff @(posedge clk) begin
    if (ce) vd_o <= r;
  end

endmodule
