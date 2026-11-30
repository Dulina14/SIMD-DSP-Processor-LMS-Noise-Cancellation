// =============================================================================
// simd_vdp.sv  -  Vector datapath: register file + N PEs + shuffle + adder tree
// EN4021 Advanced Digital Systems - SIMD processor
//
// The Control Unit hands this block ONE decoded vector instruction per clock
// (in the ID stage). Everything below happens automatically from then on:
//
//   cycle t     ID   read va, vb from the VRF, pick vb[c], saturate the scalar,
//                    build the shuffle result, B mux (inside each PE)
//   edge  t+1   EX1  multiply                                  (inside the PEs)
//   edge  t+2   EX2  add / accumulate                          (inside the PEs)
//   edge  t+3        P registers hold the result          -> adder tree starts
//   edge  t+4   WB   rounded result (or load data) in the WB registers
//   edge  t+5        written into the VRF (readable in cycle t+4 via bypass)
//   edge  t+7        VDOT / VRSUM scalar result ready (N = 8)
//
// Hazard rule for the Control Unit (no forwarding in version 1):
//   an instruction that READS vector register vX may enter ID no earlier than
//   4 clocks after the instruction that WRITES vX entered ID.
//   MAC chains need no gap: the accumulator feeds back inside each PE.
//
// Loads (VLD): the memory unit must present the loaded row on ld_row during
// cycle t+3; it is written into vd together with the instruction's other
// WB-stage work. Stores (VST): st_row is the register addressed by va_idx,
// valid in cycle t (combinational), for the memory unit to capture.
// =============================================================================
`timescale 1ns/1ps

module simd_vdp
  import simd_pkg::*;
#(
  parameter int N = 8
)(
  input  logic                  clk,
  input  logic                  rstn,
  input  logic                  ce,

  // ------------------------------------------- one instruction, ID stage
  input  pe_ctrl_t              ctrl,        // per-PE control (PE_NOP = bubble)
  input  logic [3:0]            va_idx,
  input  logic [3:0]            vb_idx,
  input  logic [3:0]            vd_idx,
  input  logic [$clog2(N)-1:0]  c_lane,      // VEMAC: which lane of vb
  input  logic [31:0]           scalar,      // from the scalar register file
  input  logic [1:0]            shuf_op,     // SHUF_SLIDE / SHUF_PERM / SHUF_BCAST
  input  logic                  is_load,     // VLD: write ld_row into vd at WB
  input  logic                  red_en,      // VDOT / VRSUM: send P to the tree
  input  logic [3:0]            red_sd,      // VDOT / VRSUM destination scalar

  // ------------------------------------------------------- memory side
  output logic [N*W-1:0]        st_row,      // VST data (register va_idx), cycle t
  input  logic [N*W-1:0]        ld_row,      // VLD data, cycle t+3

  // ------------------------------------------- results (for scalar unit)
  output logic                  red_we,      // write red_data into s[red_sd_o]
  output logic [3:0]            red_sd_o,
  output logic [31:0]           red_data,
  output logic                  sat,         // any clamp this clock (STATUS.SAT)

  // ----------------------------------------- VRF write (for tests/trace)
  output logic                  vrf_we,
  output logic [3:0]            vrf_widx,
  output logic [N*W-1:0]        vrf_wrow
);

  localparam int LB = $clog2(N);

  // ===========================================================================
  // Register file
  // ===========================================================================
  logic [N*W-1:0] ra_row, rb_row;

  simd_vrf #(.N(N), .W(W)) u_vrf (
    .clk(clk),
    .ra_idx(va_idx), .ra_row(ra_row),
    .rb_idx(vb_idx), .rb_row(rb_row),
    .we(vrf_we), .w_idx(vrf_widx), .w_row(vrf_wrow)
  );

  assign st_row = ra_row;

  // ===========================================================================
  // ID stage: lane select, scalar saturation, shuffle network
  // ===========================================================================
  function automatic logic signed [W-1:0] lane(logic [N*W-1:0] row, int i);
    return row[i*W +: W];
  endfunction

  // vb[c]: one lane of vb, sent to every PE (VEMAC)
  wire signed [W-1:0] vbc = lane(rb_row, int'(c_lane));

  // scalar saturated to 16 bits, sent to every PE (VSADD, VSMUL, VSMAC)
  logic signed [W-1:0] s16;
  always_comb begin
    if ($signed(scalar) > 32'sd32767)       s16 = 16'sh7FFF;
    else if ($signed(scalar) < -32'sd32768) s16 = 16'sh8000;
    else                                    s16 = scalar[W-1:0];
  end

  // Lane shuffle network: the only place data moves between lanes
  logic signed [W-1:0] shuf [0:N-1];
  always_comb begin
    for (int i = 0; i < N; i++) begin
      unique case (shuf_op)
        SHUF_SLIDE: shuf[i] = (i == 0) ? s16 : lane(ra_row, i - 1);
        SHUF_PERM:  shuf[i] = lane(ra_row, int'(rb_row[i*W +: LB]));   // va[vb[i] mod N]
        SHUF_BCAST: shuf[i] = s16;
        default:    shuf[i] = lane(ra_row, i);
      endcase
    end
  end

  // ===========================================================================
  // N processing elements, all driven by the same control bundle
  // ===========================================================================
  logic [N*W-1:0]    pe_vd;              // lane i = bits [i*W +: W]
  logic [N-1:0]      pe_we, pe_sat;
  logic [N*ACCW-1:0] p_all;

  for (genvar i = 0; i < N; i++) begin : g_pe
    simd_pe u_pe (
      .clk(clk), .rst_n(rstn), .ce(ce),
      .va_i(ra_row[i*W +: W]), .vb_i(rb_row[i*W +: W]),
      .vbc(vbc), .scalar(s16), .shuf_i(shuf[i]),
      .ctrl(ctrl),
      .vd_o(pe_vd[i*W +: W]), .vd_we_o(pe_we[i]), .sat_o(pe_sat[i]),
      .p_o(p_all[i*ACCW +: ACCW])
    );
  end

  // ===========================================================================
  // Side-band pipeline: the fields the PEs don't carry, kept in step with them
  // ===========================================================================
  typedef struct packed {
    logic [3:0] vd;
    logic       ld;
    logic       red;
    logic [3:0] sd;
    logic [4:0] sh;
  } sb_t;

  sb_t sb0, sb1, sb2, sb3, sb4;
  logic [N*W-1:0] ld4;

  assign sb0 = {vd_idx, is_load, red_en, red_sd, ctrl.sh};   // same order as sb_t

  always_ff @(posedge clk) begin
    if (!rstn) begin
      sb1 <= '0; sb2 <= '0; sb3 <= '0; sb4 <= '0;
    end else if (ce) begin
      sb1 <= sb0; sb2 <= sb1; sb3 <= sb2; sb4 <= sb3;
    end
  end

  always_ff @(posedge clk)
    if (ce) ld4 <= ld_row;          // captured at edge t+4, like the PE WB registers

  // ===========================================================================
  // WB: write the VRF (PE result or load data)
  // ===========================================================================
  always_comb begin
    vrf_we   = ce && (pe_we[0] || sb4.ld);
    vrf_widx = sb4.vd;
    for (int i = 0; i < N; i++)
      vrf_wrow[i*W +: W] = sb4.ld ? ld4[i*W +: W] : pe_vd[i*W +: W];
  end

  // ===========================================================================
  // Reduction tree: starts when the instruction's products / sums are in P
  // ===========================================================================
  logic red_valid, red_sat;

  simd_redtree #(.N(N), .ACCW(ACCW)) u_tree (
    .clk(clk), .rstn(rstn), .ce(ce),
    .in_valid(sb3.red), .in_p(p_all), .in_sh(sb3.sh), .in_sd(sb3.sd),
    .out_valid(red_valid), .out_sd(red_sd_o), .out_data(red_data), .out_sat(red_sat)
  );

  assign red_we = ce && red_valid;

  // ===========================================================================
  // Saturation flag for STATUS.SAT
  // ===========================================================================
  assign sat = (red_we && red_sat) || (ce && |pe_sat);

endmodule
