// =============================================================================
// tb_simd_vdp.sv  -  self-checking testbench for the vector datapath
//
// Plays the Control Unit: issues vector instructions one per clock, and obeys
// the hazard rule (a reader enters ID >= 4 clocks after the writer of the
// same register). A reference model executes each instruction at issue time.
// Checked:
//   * every VRF write (register number + all N lanes), in order
//   * every VDOT / VRSUM result (destination + value), in order
//   * STATUS.SAT pulses
//   * VST data (st_row) in the issue cycle
//   * the whole register file at the end
//
// Run:  iverilog -g2012 -o vdp.vvp ../src/simd_pkg.sv ../src/simd_pe.sv
//         ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv tb_simd_vdp.sv
//       vvp vdp.vvp
// =============================================================================
`timescale 1ns/1ps

module tb_simd_vdp;
  import simd_pkg::*;

  localparam int N  = 8;
  localparam int LB = $clog2(N);

  // ------------------------------------------------------------------ DUT
  logic clk = 0, rstn = 0, ce = 0;
  always #5 clk = ~clk;

  pe_ctrl_t        ctrl;
  logic [3:0]      va_idx, vb_idx, vd_idx, red_sd;
  logic [LB-1:0]   c_lane;
  logic [31:0]     scalar;
  logic [1:0]      shuf_op;
  logic            is_load, red_en;
  logic [N*W-1:0]  ld_row;
  wire  [N*W-1:0]  st_row, vrf_wrow;
  wire             red_we, sat, vrf_we;
  wire  [3:0]      red_sd_o, vrf_widx;
  wire  [31:0]     red_data;

  simd_vdp #(.N(N)) dut (.*);

  // ---------------------------------------------------------- instructions
  typedef enum int { I_VADD, I_VSUB, I_VSADD, I_VMUL, I_VSMUL, I_VMAC, I_VMSU,
                     I_VSMAC, I_VEMAC, I_VACLR, I_VRDACC, I_VDOT, I_VRSUM,
                     I_VSLIDE, I_VPERM, I_VBCAST, I_VLD, I_VST, I_COUNT } ins_t;

  // ------------------------------------------------------- reference model
  int     mv  [0:15][0:N-1];     // vector registers
  longint acc [0:N-1];           // lane accumulators

  function automatic int sat16(longint v);
    return (v > 32767) ? 32767 : (v < -32768) ? -32768 : int'(v);
  endfunction
  function automatic longint rnd(longint v, int sh);
    return (sh == 0) ? v : ((v + (64'sd1 <<< (sh - 1))) >>> sh);
  endfunction
  function automatic longint wrap48(longint v);
    return (v <<< 16) >>> 16;
  endfunction

  // expected-event queues (head/tail indices)
  localparam int QN = 40000;
  int  qv_idx [QN]; int qv_row [QN][0:N-1]; bit qv_sat [QN]; int qv_h = 0, qv_t = 0;
  int  qr_sd  [QN]; longint qr_val [QN];   bit qr_sat [QN]; int qr_h = 0, qr_t = 0;

  // hazard tracking: enabled clock edge at which each register is readable
  int ready_at [0:15];
  int edge_no = 0;               // number of enabled (ce = 1) clock edges so far
  int ld_at   [0:QN-1];          // loads: edge whose cycle must carry ld_row
  logic [N*W-1:0] ld_val [0:QN-1];
  int ld_h = 0, ld_t = 0;

  int errors = 0, checks = 0, issued = 0;

  // ----------------------------------------------------- drive helpers
  task automatic idle_inputs();
    ctrl = PE_NOP; is_load = 0; red_en = 0; shuf_op = SHUF_NONE;
    va_idx = 0; vb_idx = 0; vd_idx = 0; red_sd = 0; c_lane = 0; scalar = 0;
  endtask

  // Called at every falling edge, after the inputs for the next edge are set:
  // provides ld_row for the coming enabled edge.
  task automatic drive_ld();
    ld_row = {N{16'hDEAD}};                       // garbage unless a load is due
    if (ce && ld_h != ld_t && ld_at[ld_h] == edge_no) begin
      ld_row = ld_val[ld_h];
      ld_h++;
    end
  endtask

  task automatic tick();                           // one enabled edge
    @(posedge clk); edge_no++;
  endtask

  task automatic bubble();
    @(negedge clk); ce = 1; idle_inputs(); drive_ld(); tick();
  endtask

  task automatic stall();
    @(negedge clk); ce = 0; drive_ld(); @(posedge clk);
  endtask

  // Issue one instruction. a, b: source vector registers, d: destination,
  // s: scalar value, c: lane, sh: shift, z: .Z bit, sd: scalar destination.
  task automatic issue(ins_t op, int d, int a, int b, int s, int c, int sh, bit z, int sd);
    bit rd_a, rd_b, wr_v;
    logic [N*W-1:0] lrow;
    int s16v; longint sum;
    int row [0:N-1];
    bit hit;

    // which registers does it read / write?
    rd_a = !(op == I_VACLR || op == I_VRDACC || op == I_VRSUM || op == I_VBCAST || op == I_VLD);
    rd_b = (op == I_VADD || op == I_VSUB || op == I_VMUL || op == I_VMAC || op == I_VMSU ||
            op == I_VEMAC || op == I_VDOT || op == I_VPERM);
    wr_v = (op == I_VADD || op == I_VSUB || op == I_VSADD || op == I_VMUL || op == I_VSMUL ||
            op == I_VRDACC || op == I_VSLIDE || op == I_VPERM || op == I_VBCAST || op == I_VLD);

    // hazard: wait (with bubbles) until the sources are readable
    while ((rd_a && ready_at[a] > edge_no) || (rd_b && ready_at[b] > edge_no)) bubble();

    // ---------------- reference model
    s16v = sat16($signed(s));
    hit  = 0;
    for (int i = 0; i < N; i++) row[i] = mv[d][i];
    case (op)
      I_VADD, I_VSUB, I_VSADD, I_VMUL, I_VSMUL: begin
        for (int i = 0; i < N; i++) begin
          longint x = (op == I_VADD)  ? longint'(mv[a][i]) + mv[b][i] :
                      (op == I_VSUB)  ? longint'(mv[a][i]) - mv[b][i] :
                      (op == I_VSADD) ? longint'(mv[a][i]) + s16v :
                      (op == I_VMUL)  ? longint'(mv[a][i]) * mv[b][i] :
                                        longint'(mv[a][i]) * s16v;
          longint r;
          acc[i] = wrap48(x);
          r = rnd(acc[i], (op == I_VMUL || op == I_VSMUL) ? sh : 0);
          row[i] = sat16(r);
          if (r != row[i]) hit = 1;
        end
      end
      I_VMAC, I_VMSU, I_VSMAC, I_VEMAC:
        for (int i = 0; i < N; i++) begin
          longint p = (op == I_VSMAC) ? longint'(mv[a][i]) * s16v :
                      (op == I_VEMAC) ? longint'(mv[a][i]) * mv[b][c] :
                                        longint'(mv[a][i]) * mv[b][i];
          longint base = z ? 0 : acc[i];
          acc[i] = wrap48((op == I_VMSU) ? base - p : base + p);
        end
      I_VACLR:  for (int i = 0; i < N; i++) acc[i] = 0;
      I_VRDACC: for (int i = 0; i < N; i++) begin
                  longint r = rnd(acc[i], sh);
                  row[i] = sat16(r);
                  if (r != row[i]) hit = 1;
                end
      I_VDOT, I_VRSUM: begin
        sum = 0;
        for (int i = 0; i < N; i++) begin
          if (op == I_VDOT) acc[i] = longint'(mv[a][i]) * mv[b][i];
          sum += acc[i];
        end
        sum = rnd(sum, sh);
        qr_sd[qr_t]  = sd;
        qr_val[qr_t] = (sum > 2147483647) ? 2147483647 : (sum < -2147483648) ? -2147483648 : sum;
        qr_sat[qr_t] = (qr_val[qr_t] != sum);
        qr_t++;
      end
      I_VSLIDE: begin row[0] = s16v; for (int i = 1; i < N; i++) row[i] = mv[a][i-1]; end
      I_VPERM:  for (int i = 0; i < N; i++) row[i] = mv[a][mv[b][i] & (N-1)];
      I_VBCAST: for (int i = 0; i < N; i++) row[i] = s16v;
      I_VLD: begin
        for (int i = 0; i < N; i++) begin
          row[i] = $signed($urandom_range(0, 65535)) - 32768;
          lrow[i*W +: W] = row[i];
        end
        ld_at[ld_t] = edge_no + 3; ld_val[ld_t] = lrow; ld_t++;
      end
      default: ;
    endcase

    if (wr_v) begin
      qv_idx[qv_t] = d; qv_sat[qv_t] = hit;
      for (int i = 0; i < N; i++) begin qv_row[qv_t][i] = row[i]; mv[d][i] = row[i]; end
      qv_t++;
      ready_at[d] = edge_no + 4;
    end

    // ---------------- drive the DUT for the coming edge
    @(negedge clk);
    ce = 1; idle_inputs();
    va_idx = a; vb_idx = b; vd_idx = d; c_lane = c; scalar = s; red_sd = sd;
    case (op)
      I_VADD:   ctrl = vop_ctrl(VOP_ADD,   0, 0);
      I_VSUB:   ctrl = vop_ctrl(VOP_SUB,   0, 0);
      I_VSADD:  ctrl = vop_ctrl(VOP_SADD,  0, 0);
      I_VMUL:   ctrl = vop_ctrl(VOP_MUL,   sh, 0);
      I_VSMUL:  ctrl = vop_ctrl(VOP_SMUL,  sh, 0);
      I_VMAC:   ctrl = vop_ctrl(VOP_MAC,   0, z);
      I_VMSU:   ctrl = vop_ctrl(VOP_MSU,   0, z);
      I_VSMAC:  ctrl = vop_ctrl(VOP_SMAC,  0, z);
      I_VEMAC:  ctrl = vop_ctrl(VOP_EMAC,  0, z);
      I_VACLR:  ctrl = vop_ctrl(VOP_ACLR,  0, 0);
      I_VRDACC: ctrl = vop_ctrl(VOP_RDACC, sh, 0);
      I_VDOT:   begin ctrl = vop_ctrl(VOP_DOT,  sh, 0); red_en = 1; end
      I_VRSUM:  begin ctrl = vop_ctrl(VOP_RSUM, sh, 0); red_en = 1; end
      I_VSLIDE: begin ctrl = vop_ctrl(VOP_SHUF, 0, 0); shuf_op = SHUF_SLIDE; end
      I_VPERM:  begin ctrl = vop_ctrl(VOP_SHUF, 0, 0); shuf_op = SHUF_PERM;  end
      I_VBCAST: begin ctrl = vop_ctrl(VOP_SHUF, 0, 0); shuf_op = SHUF_BCAST; end
      I_VLD:    is_load = 1;
      I_VST:    ;
      default:  ;
    endcase
    drive_ld();
    #1;
    if (op == I_VST) begin                       // store data visible in ID
      checks++;
      hit = 0;
      for (int i = 0; i < N; i++)
        if ($signed(st_row[i*W +: W]) !== mv[a][i]) hit = 1;
      if (hit) begin
        errors++; $display("ERROR [%0t] VST v%0d: lane0 %0d, model %0d",
                           $time, a, $signed(st_row[0 +: W]), mv[a][0]);
      end
    end
    tick();
    issued++;
  endtask

  // ----------------------------------------------------------- monitors
  bit exp_sat, bad;
  always @(posedge clk) if (rstn) begin
    exp_sat = 0;
    if (vrf_we) begin
      checks++;
      if (qv_h == qv_t) begin errors++; $display("ERROR [%0t] unexpected VRF write v%0d", $time, vrf_widx); end
      else begin
        bad = (vrf_widx !== qv_idx[qv_h]);
        for (int i = 0; i < N; i++) if ($signed(vrf_wrow[i*W +: W]) !== qv_row[qv_h][i]) bad = 1;
        if (bad) begin
          errors++;
          $display("ERROR [%0t] VRF write #%0d: v%0d lane0 %0d lane7 %0d, model v%0d lane0 %0d lane7 %0d",
                   $time, qv_h, vrf_widx, $signed(vrf_wrow[0 +: W]), $signed(vrf_wrow[(N-1)*W +: W]),
                   qv_idx[qv_h], qv_row[qv_h][0], qv_row[qv_h][N-1]);
        end
        exp_sat |= qv_sat[qv_h];
        qv_h++;
      end
    end
    if (red_we) begin
      checks++;
      if (qr_h == qr_t) begin errors++; $display("ERROR [%0t] unexpected reduction result", $time); end
      else begin
        if (red_sd_o !== qr_sd[qr_h] || $signed(red_data) !== qr_val[qr_h]) begin
          errors++;
          $display("ERROR [%0t] reduction #%0d: s%0d = %0d, model s%0d = %0d",
                   $time, qr_h, red_sd_o, $signed(red_data), qr_sd[qr_h], qr_val[qr_h]);
        end
        exp_sat |= qr_sat[qr_h];
        qr_h++;
      end
    end
    checks++;
    if (sat !== exp_sat) begin
      errors++; $display("ERROR [%0t] sat = %b, expected %b", $time, sat, exp_sat);
    end
  end

  // ================================================================ tests
  int t, rsh, r;
  ins_t rop;

  initial begin
    $display("simd_vdp testbench (N = %0d)", N);
    idle_inputs(); ld_row = '0;
    for (int r = 0; r < 16; r++) begin
      ready_at[r] = 0;
      for (int i = 0; i < N; i++) mv[r][i] = 0;
    end
    for (int i = 0; i < N; i++) acc[i] = 0;
    repeat (3) @(negedge clk);
    rstn = 1;

    // ------------------------------- directed: the VDOT 0.375 example
    // w = [0.5, 0.25, 0 ...], x = [0.5, 0.5, 0 ...]  ->  0.375 = 12288 in Q1.15
    issue(I_VBCAST, 1, 0, 0, 0, 0, 0, 0, 0);              // v1 = 0
    issue(I_VBCAST, 2, 0, 0, 0, 0, 0, 0, 0);              // v2 = 0
    issue(I_VSLIDE, 1, 1, 0, 8192,  0, 0, 0, 0);          // v1 = [0.25, 0 ...]
    issue(I_VSLIDE, 1, 1, 0, 16384, 0, 0, 0, 0);          // v1 = [0.5, 0.25, 0 ...]
    issue(I_VSLIDE, 2, 2, 0, 16384, 0, 0, 0, 0);
    issue(I_VSLIDE, 2, 2, 0, 16384, 0, 0, 0, 0);          // v2 = [0.5, 0.5, 0 ...]
    issue(I_VDOT,   0, 1, 2, 0, 0, 15, 0, 11);            // s11 = w . x
    if (qr_val[qr_t-1] != 12288) begin errors++; $display("ERROR model VDOT != 12288"); end

    // ------------------------------- directed: one LMS weight update
    issue(I_VSMUL, 3, 2, 0, 4096, 0, 15, 0, 0);           // v3 = g * x   (g = 0.125)
    issue(I_VADD,  1, 1, 3, 0, 0, 0, 0, 0);               // w = w + v3
    issue(I_VDOT,  0, 1, 2, 0, 0, 15, 0, 11);
    repeat (12) bubble();

    // ------------------------------- random program
    for (int k = 0; k < 20000; k++) begin
      r = $urandom_range(0, 99);
      if (r < 6)       bubble();
      else if (r < 10) stall();
      else begin
        rop = ins_t'($urandom_range(0, I_COUNT - 1));
        rsh = $urandom_range(0, 3) == 0 ? $urandom_range(0, 31) : 15;
        issue(rop, $urandom_range(0, 15), $urandom_range(0, 15), $urandom_range(0, 15),
              $urandom_range(0, 3) == 0 ? $urandom : ($signed($urandom_range(0, 65535)) - 32768),
              $urandom_range(0, N - 1), rsh, $urandom_range(0, 1), $urandom_range(0, 15));
      end
    end
    repeat (12) bubble();

    // ------------------------------- final check: whole register file via VST
    for (int r = 0; r < 16; r++) issue(I_VST, 0, r, 0, 0, 0, 0, 0, 0);
    repeat (4) bubble();

    checks++;
    if (qv_h != qv_t || qr_h != qr_t) begin
      errors++; $display("ERROR: %0d VRF writes and %0d reductions never happened", qv_t - qv_h, qr_t - qr_h);
    end

    $display("--------------------------------------------");
    $display("%0d instructions, %0d VRF writes, %0d reductions, %0d checks, %0d errors",
             issued, qv_t, qr_t, checks, errors);
    if (errors == 0) $display("PASS"); else $display("FAIL");
    $finish;
  end

endmodule
