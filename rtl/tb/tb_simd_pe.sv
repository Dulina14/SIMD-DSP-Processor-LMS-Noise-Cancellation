// =============================================================================
// tb_simd_pe.sv  -  self-checking testbench for simd_pe
//
// 1. Directed tests: hand-calculated values (the Q1.15 examples from the
//    docs: VDOT 0.375, saturation 0.8 + 0.6, rounding 1.5 -> 2, ...).
// 2. Random test: thousands of random instructions, random bubbles and random
//    stalls (ce = 0), checked against a simple reference model.
//
// The reference model runs one instruction at a time (no pipeline). This works
// because the PE is in-order: the WB stage of instruction k always sees P
// exactly as instruction k left it.
//
// Run:  iverilog -g2012 -o pe.vvp ../src/simd_pkg.sv ../src/simd_pe.sv tb_simd_pe.sv && vvp pe.vvp
// =============================================================================
`timescale 1ns/1ps

module tb_simd_pe;
  import simd_pkg::*;

  // ------------------------------------------------------------------ DUT
  logic clk = 0, rst_n = 0, ce = 0;
  logic signed [W-1:0] va_i, vb_i, vbc, scalar, shuf_i;
  pe_ctrl_t ctrl;
  logic signed [W-1:0]    vd_o;
  logic                   vd_we_o, sat_o;
  logic signed [ACCW-1:0] p_o;

  simd_pe dut (.*);

  always #5 clk = ~clk;   // 100 MHz

  // ------------------------------------------------------- instruction list
  typedef enum int {
    VADD, VSUB, VSADD, VMUL, VSMUL,
    VMAC, VMSU, VSMAC, VEMAC, VACLR, VRDACC,
    VDOT, VRSUM, VSHUF          // VSHUF = VSLIDE / VPERM / VBCAST
  } op_t;

  // Control settings per instruction (the table in PE_Signals_and_Control).
  // The Control Unit decoder must produce exactly these.
  function automatic pe_ctrl_t ctrl_for(op_t op, int sh, bit zfirst);
    pe_ctrl_t c = PE_NOP;
    case (op)
      VADD:   begin c.b_sel=B_VB;     c.z_sel=Z_A;    c.x_sel=X_B;   c.p_we=1; c.vd_we=1; end
      VSUB:   begin c.b_sel=B_VB;     c.z_sel=Z_A;    c.x_sel=X_B;   c.alu_sub=1; c.p_we=1; c.vd_we=1; end
      VSADD:  begin c.b_sel=B_SCALAR; c.z_sel=Z_A;    c.x_sel=X_B;   c.p_we=1; c.vd_we=1; end
      VMUL:   begin c.b_sel=B_VB;     c.z_sel=Z_ZERO; c.x_sel=X_MUL; c.p_we=1; c.vd_we=1; c.sh=sh; end
      VSMUL:  begin c.b_sel=B_SCALAR; c.z_sel=Z_ZERO; c.x_sel=X_MUL; c.p_we=1; c.vd_we=1; c.sh=sh; end
      VMAC:   begin c.b_sel=B_VB;     c.z_sel=zfirst?Z_ZERO:Z_P; c.x_sel=X_MUL; c.p_we=1; end
      VMSU:   begin c.b_sel=B_VB;     c.z_sel=zfirst?Z_ZERO:Z_P; c.x_sel=X_MUL; c.alu_sub=1; c.p_we=1; end
      VSMAC:  begin c.b_sel=B_SCALAR; c.z_sel=zfirst?Z_ZERO:Z_P; c.x_sel=X_MUL; c.p_we=1; end
      VEMAC:  begin c.b_sel=B_VBC;    c.z_sel=zfirst?Z_ZERO:Z_P; c.x_sel=X_MUL; c.p_we=1; end
      VACLR:  begin c.z_sel=Z_ZERO;   c.x_sel=X_ZERO; c.p_we=1; end
      VRDACC: begin c.p_we=0; c.vd_we=1; c.sh=sh; end
      VDOT:   begin c.b_sel=B_VB;     c.z_sel=Z_ZERO; c.x_sel=X_MUL; c.p_we=1; end
      VRSUM:  begin c.p_we=0; end
      VSHUF:  begin c.res_sel=RES_SHUF; c.vd_we=1; end
    endcase
    return c;
  endfunction

  // -------------------------------------------------------- reference model
  longint model_acc;

  localparam int MAXT = 20000;
  longint exp_p   [MAXT];
  int     exp_vd  [MAXT];
  bit     exp_we  [MAXT];
  bit     exp_sat [MAXT];
  bit     has_lit_vd[MAXT];  int     lit_vd[MAXT];
  bit     has_lit_p [MAXT];  longint lit_p [MAXT];
  string  tag_name[MAXT];

  function automatic longint wrap48(longint v);
    return (v <<< 16) >>> 16;   // keep 48 bits, sign-extended
  endfunction

  task automatic model_step(int tag, pe_ctrl_t c, int a, int vb, int vc, int sc, int sh_in);
    longint b, z, x, alu, v;
    int sat_val; bit hit;
    b = (c.b_sel == B_VBC) ? vc : (c.b_sel == B_SCALAR) ? sc : vb;
    z = (c.z_sel == Z_A) ? a : (c.z_sel == Z_P) ? model_acc : 0;
    x = (c.x_sel == X_MUL) ? a * b : (c.x_sel == X_B) ? b : 0;
    alu = c.alu_sub ? z - x : z + x;
    if (c.p_we) model_acc = wrap48(alu);
    // round half up, then saturate
    v = (c.sh == 0) ? model_acc : ((model_acc + (64'sd1 <<< (c.sh - 1))) >>> c.sh);
    if (v > 32767)       begin sat_val = 32767;  hit = 1; end
    else if (v < -32768) begin sat_val = -32768; hit = 1; end
    else                 begin sat_val = int'(v); hit = 0; end
    exp_p[tag]   = model_acc;
    exp_we[tag]  = c.vd_we;
    exp_vd[tag]  = c.res_sel ? sh_in : sat_val;
    exp_sat[tag] = c.vd_we && !c.res_sel && hit;
  endtask

  // ----------------------------------------------------- driving the PE
  int next_tag = 0;
  int cur_tag  = -1;
  int errors   = 0;
  int checks   = 0;

  task automatic bubble();
    @(negedge clk);
    ce = 1; ctrl = PE_NOP; cur_tag = -1;
  endtask

  task automatic stall();
    @(negedge clk);
    ce = 0;  // inputs are ignored while ce = 0
  endtask

  // Issue one instruction. Returns its tag.
  task automatic issue(input string name, input op_t op,
                       input int a, input int b, input int vc, input int sc,
                       input int sh_in, input int sh, input bit zfirst,
                       output int tag);
    pe_ctrl_t c;
    c = ctrl_for(op, sh, zfirst);
    tag = next_tag++;
    tag_name[tag] = name;
    has_lit_vd[tag] = 0; has_lit_p[tag] = 0;
    model_step(tag, c, a, b, vc, sc, sh_in);
    @(negedge clk);
    ce = 1; ctrl = c; cur_tag = tag;
    va_i = a; vb_i = b; vbc = vc; scalar = sc; shuf_i = sh_in;
  endtask

  // Shorthands with hand-calculated expectations
  task automatic expect_vd(int tag, int v);      has_lit_vd[tag] = 1; lit_vd[tag] = v; endtask
  task automatic expect_p (int tag, longint v);  has_lit_p[tag]  = 1; lit_p[tag]  = v; endtask

  // ------------------------------------------- tag pipeline + checker
  // Mirrors the PE: tag1 = ctrl1 (EX1), tag2 = ctrl2 (EX2), tag3 = P, tag4 = WB.
  int tag1 = -1, tag2 = -1, tag3 = -1, tag4 = -1;

  always @(posedge clk) begin
    if (!rst_n) begin
      tag1 <= -1; tag2 <= -1; tag3 <= -1; tag4 <= -1;
    end else if (ce) begin
      tag1 <= cur_tag; tag2 <= tag1; tag3 <= tag2; tag4 <= tag3;
    end
  end

  always @(posedge clk) begin
    #1;
    if (rst_n) begin
      // P register: holds the result of the instruction now at tag3
      if (tag3 >= 0) begin
        checks++;
        if (p_o !== exp_p[tag3]) begin
          errors++;
          $display("ERROR [%0t] %s: P = %0d, model %0d", $time, tag_name[tag3], p_o, exp_p[tag3]);
        end
        if (has_lit_p[tag3] && p_o !== lit_p[tag3]) begin
          errors++;
          $display("ERROR [%0t] %s: P = %0d, hand value %0d", $time, tag_name[tag3], p_o, lit_p[tag3]);
        end
      end
      // WB outputs
      if (tag4 >= 0) begin
        checks++;
        if (vd_we_o !== exp_we[tag4]) begin
          errors++;
          $display("ERROR [%0t] %s: vd_we = %b, expected %b", $time, tag_name[tag4], vd_we_o, exp_we[tag4]);
        end
        if (exp_we[tag4]) begin
          if (vd_o !== exp_vd[tag4] || sat_o !== exp_sat[tag4]) begin
            errors++;
            $display("ERROR [%0t] %s: vd = %0d sat = %b, model %0d sat = %b",
                     $time, tag_name[tag4], vd_o, sat_o, exp_vd[tag4], exp_sat[tag4]);
          end
          if (has_lit_vd[tag4] && vd_o !== lit_vd[tag4]) begin
            errors++;
            $display("ERROR [%0t] %s: vd = %0d, hand value %0d", $time, tag_name[tag4], vd_o, lit_vd[tag4]);
          end
        end
      end else if (vd_we_o !== 1'b0 || sat_o !== 1'b0) begin
        errors++;
        $display("ERROR [%0t] bubble wrote vd (vd_we = %b, sat = %b)", $time, vd_we_o, sat_o);
      end
    end
  end

  task automatic drain(); repeat (5) bubble(); endtask

  // ================================================================ tests
  int t;
  int n_rand;
  int r, ra, rb, rc, rs, rf, rsh;
  op_t rop;

  initial begin
    $display("simd_pe testbench");
    ctrl = PE_NOP; va_i = 0; vb_i = 0; vbc = 0; scalar = 0; shuf_i = 0;
    model_acc = 0;
    repeat (3) @(negedge clk);
    rst_n = 1; ce = 1;
    @(negedge clk);
    if (p_o !== 0) begin errors++; $display("ERROR: P not 0 after reset"); end

    // ---------------------------------------- 1. element-wise add / sub
    issue("VADD 1000+2000", VADD, 1000, 2000, 0, 0, 0, 0, 0, t);  expect_vd(t, 3000);
    issue("VADD 0.8+0.6 sat", VADD, 26214, 19661, 0, 0, 0, 0, 0, t);  expect_vd(t, 32767);
    issue("VSUB sat neg", VSUB, -30000, 10000, 0, 0, 0, 0, 0, t);  expect_vd(t, -32768);
    issue("VSUB 5-7", VSUB, 5, 7, 0, 0, 0, 0, 0, t);  expect_vd(t, -2);
    issue("VSADD 100+(-50)", VSADD, 100, 999, 0, -50, 0, 0, 0, t);  expect_vd(t, 50);
    drain();

    // ---------------------------------------- 2. multiply, Q1.15 rounding
    issue("VMUL 0.5*0.5", VMUL, 16384, 16384, 0, 0, 0, 15, 0, t);  expect_vd(t, 8192);
    issue("VMUL -0.5*0.5", VMUL, -16384, 16384, 0, 0, 0, 15, 0, t);expect_vd(t, -8192);
    issue("VMUL 1.5 -> 2", VMUL, 3, 16384, 0, 0, 0, 15, 0, t);  expect_vd(t, 2);
    issue("VMUL 1.25 -> 1", VMUL, 5, 8192, 0, 0, 0, 15, 0, t);  expect_vd(t, 1);
    issue("VMUL int 7*-6", VMUL, 7, -6, 0, 0, 0, 0, 0, t);  expect_vd(t, -42);
    issue("VMUL -1*-1 sat", VMUL, -32768, -32768, 0, 0, 0, 15, 0, t);  expect_vd(t, 32767);
    issue("VSMUL 0.5*0.25", VSMUL, 16384, 0, 0, 8192, 0, 15, 0, t);  expect_vd(t, 4096);
    drain();

    // ---------------------------------------- 3. back-to-back MACs (VEMAC example)
    // acc = 2*1 + 3*10 = 32, with no gap between the MACs and the read-out
    issue("VEMAC.Z 1*2", VEMAC, 1, 0, 2, 0, 0, 0, 1, t);  expect_p(t, 2);
    issue("VEMAC 10*3", VEMAC, 10, 0, 3, 0, 0, 0, 0, t);  expect_p(t, 32);
    issue("VRDACC 0", VRDACC, 0, 0, 0, 0, 0, 0, 0, t);  expect_vd(t, 32);
    issue("VMSU 4*5", VMSU, 4, 5, 0, 0, 0, 0, 0, t);  expect_p(t, 12);
    issue("VRDACC 0", VRDACC, 0, 0, 0, 0, 0, 0, 0, t);  expect_vd(t, 12);
    issue("VSMAC 3*s(-4)", VSMAC, 3, 0, 0, -4, 0, 0, 0, t);  expect_p(t, 0);
    issue("VMAC 6*7", VMAC, 6, 7, 0, 0, 0, 0, 0, t);  expect_p(t, 42);
    issue("VACLR", VACLR, 0, 0, 0, 0, 0, 0, 0, t);  expect_p(t, 0);
    issue("VRDACC after clr", VRDACC, 0, 0, 0, 0, 0, 15, 0, t);  expect_vd(t, 0);
    drain();

    // ---------------------------------------- 4. accumulator growth past 32 bits
    issue("VMAC.Z (-1)*(-1)", VMAC, -32768, -32768, 0, 0, 0, 0, 1, t);  expect_p(t, 64'sd1 <<< 30);
    repeat (7) issue("VMAC (-1)*(-1)", VMAC, -32768, -32768, 0, 0, 0, 0, 0, t);
    expect_p(t, 64'sd1 <<< 33);
    issue("VRDACC 15 sat", VRDACC, 0, 0, 0, 0, 0, 15, 0, t);  expect_vd(t, 32767);
    drain();

    // ---------------------------------------- 5. VDOT / VRSUM / shuffle
    issue("VDOT lane 0.5*0.5", VDOT, 16384, 16384, 0, 0, 0, 0, 0, t);  expect_p(t, 268435456);
    issue("VRSUM keeps P", VRSUM, 0, 0, 0, 0, 0, 0, 0, t);  expect_p(t, 268435456);
    issue("VSLIDE pass", VSHUF, 1, 2, 3, 4, 1234, 0, 0, t);  expect_vd(t, 1234);
    expect_p(t, 268435456);   // shuffles never touch P
    drain();

    // ---------------------------------------- 6. stalls in the middle of a MAC chain
    issue("VMAC.Z 100*100", VMAC, 100, 100, 0, 0, 0, 0, 1, t);
    stall(); stall();
    issue("VMAC 200*3", VMAC, 200, 3, 0, 0, 0, 0, 0, t);
    stall();
    issue("VRDACC 0", VRDACC, 0, 0, 0, 0, 0, 0, 0, t);  expect_vd(t, 10600);
    stall(); stall(); stall();
    drain();

    // ---------------------------------------- 7. random
    n_rand = 15000;
    for (int k = 0; k < n_rand; k++) begin
      r = $urandom_range(0, 99);
      if (r < 8)       bubble();
      else if (r < 14) stall();
      else begin
        rop = op_t'($urandom_range(0, 13));
        ra = $signed($urandom_range(0, 65535)) - 32768;
        rb = $signed($urandom_range(0, 65535)) - 32768;
        rc = $signed($urandom_range(0, 65535)) - 32768;
        rs = $signed($urandom_range(0, 65535)) - 32768;
        rf = $signed($urandom_range(0, 65535)) - 32768;
        rsh = $urandom_range(0, 1) ? 15 : $urandom_range(0, 31);
        issue("random", rop, ra, rb, rc, rs, rf, rsh, $urandom_range(0, 1), t);
      end
    end
    drain();

    $display("--------------------------------------------");
    $display("%0d instructions, %0d checks, %0d errors", next_tag, checks, errors);
    if (errors == 0) $display("PASS");
    else             $display("FAIL");
    $finish;
  end

endmodule
