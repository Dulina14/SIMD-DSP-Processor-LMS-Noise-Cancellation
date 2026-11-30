// =============================================================================
// tb_simd_top_stub.sv  -  self-checking testbench for simd_csr + simd_top_stub
//
// The testbench plays the ARM: it reads and writes registers over AXI4-Lite,
// exactly like the C driver will, and checks every answer.
// AXI timing is randomised (address/data skew, slow BREADY/RREADY) to prove
// the slave follows the AXI handshake rules.
//
// Run:  iverilog -g2012 -o top.vvp ../src/simd_csr.sv ../src/simd_top_stub.v tb_simd_top_stub.sv && vvp top.vvp
// =============================================================================
`timescale 1ns/1ps

module tb_simd_top_stub;

  localparam int STUB_CYCLES = 100;

  // ----------------------------------------------------- register offsets
  localparam logic [12:0] CTRL = 13'h000, STATUS = 13'h004, ERR_CODE = 13'h008,
                          ERR_PC = 13'h00C, PC_START = 13'h010, CYCLES = 13'h014,
                          INSTRS = 13'h018, HW_PARAMS = 13'h01C, IMEM = 13'h1000;
  function automatic logic [12:0] ARG(int k);    return 13'h040 + 13'(4*k); endfunction
  function automatic logic [12:0] RESULT(int k); return 13'h080 + 13'(4*k); endfunction

  localparam logic [31:0] C_START = 32'h1, C_RESET = 32'h2, C_IRQEN = 32'h4;
  localparam logic [31:0] S_BUSY = 32'h1, S_DONE = 32'h2, S_ERROR = 32'h4, S_SAT = 32'h8;

  // ------------------------------------------------------------------ DUT
  logic clk = 0, rstn = 0;
  always #5 clk = ~clk;

  logic [12:0] awaddr = 0, araddr = 0;
  logic [31:0] wdata = 0;
  logic        awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  wire         awready, wready, bvalid, arready, rvalid;
  wire  [1:0]  bresp, rresp;
  wire  [31:0] rdata;
  wire         irq;

  simd_top_stub #(.STUB_CYCLES(STUB_CYCLES)) dut (
    .clk(clk), .rstn(rstn),
    .s_axil_awaddr(awaddr), .s_axil_awprot(3'b0), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
    .s_axil_wdata(wdata), .s_axil_wstrb(4'hF), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
    .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
    .s_axil_araddr(araddr), .s_axil_arprot(3'b0), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
    .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
    .m_axi_awready(1'b0), .m_axi_wready(1'b0), .m_axi_bid(1'b0), .m_axi_bresp(2'b0), .m_axi_bvalid(1'b0),
    .m_axi_arready(1'b0), .m_axi_rid(1'b0), .m_axi_rdata(64'b0), .m_axi_rresp(2'b0),
    .m_axi_rlast(1'b0), .m_axi_rvalid(1'b0),
    .irq(irq)
  );

  int errors = 0, checks = 0;

  task automatic check(string what, logic [31:0] got, logic [31:0] exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("ERROR [%0t] %s: got 0x%08h, expected 0x%08h", $time, what, got, exp);
    end
  endtask

  // ====================================================== AXI-Lite master
  // Signals change on the falling edge. A handshake happens on the rising
  // edge where VALID and READY are both high; "do @(posedge clk) while (...)"
  // looks at the values just before that edge, as the slave does.
  task automatic axil_write(logic [12:0] addr, logic [31:0] data);
    int skew = $urandom_range(0, 3);
    bit aw_first = $urandom_range(0, 1);
    @(negedge clk);
    awaddr = addr; wdata = data;
    if (aw_first) awvalid = 1; else wvalid = 1;   // one channel may come first
    repeat (skew) @(negedge clk);
    awvalid = 1; wvalid = 1;
    do @(posedge clk); while (!(awready && wready));  // handshake on this edge
    @(negedge clk);
    awvalid = 0; wvalid = 0;
    repeat ($urandom_range(0, 2)) @(negedge clk);    // slow BREADY
    bready = 1;
    do @(posedge clk); while (!bvalid);
    check("BRESP", 32'(bresp), 0);
    @(negedge clk);
    bready = 0;
  endtask

  task automatic axil_read(logic [12:0] addr, output logic [31:0] data);
    @(negedge clk);
    araddr = addr; arvalid = 1;
    do @(posedge clk); while (!arready);
    @(negedge clk);
    arvalid = 0;
    repeat ($urandom_range(0, 2)) @(negedge clk);    // slow RREADY
    rready = 1;
    do @(posedge clk); while (!rvalid);
    data = rdata;
    check("RRESP", 32'(rresp), 0);
    @(negedge clk);
    rready = 0;
  endtask

  task automatic expect_reg(string name, logic [12:0] addr, logic [31:0] exp);
    logic [31:0] v;
    axil_read(addr, v);
    check(name, v, exp);
  endtask

  // Wait for the interrupt, with a timeout
  task automatic wait_irq(int max_cycles);
    int n = 0;
    while (!irq && n < max_cycles) begin @(negedge clk); n++; end
    checks++;
    if (!irq) begin errors++; $display("ERROR [%0t] no interrupt", $time); end
  endtask

  // Poll STATUS until BUSY = 0
  task automatic wait_idle();
    logic [31:0] st;
    do axil_read(STATUS, st); while (st[0]);
  endtask

  // ========================================================= IMEM monitor
  logic [31:0] imem_seen [0:1023];
  always @(posedge clk)
    if (dut.imem_we) imem_seen[dut.imem_addr] <= dut.imem_wdata;

  // ================================================================ tests
  logic [31:0] v, argv [1:15];
  int kk;

  initial begin
    $display("simd_top_stub testbench");
    repeat (4) @(negedge clk);
    rstn = 1;

    // ------------------------------------------- 1. reset values
    expect_reg("HW_PARAMS", HW_PARAMS, 32'h0A0E1008);
    expect_reg("STATUS after reset", STATUS, 0);
    expect_reg("CTRL after reset", CTRL, 0);
    check("irq after reset", 32'(irq), 0);

    // ------------------------------------------- 2. RW registers
    for (int k = 1; k <= 15; k++) begin
      argv[k] = $urandom;
      axil_write(ARG(k), argv[k]);
    end
    for (int k = 1; k <= 15; k++) expect_reg($sformatf("ARG%0d", k), ARG(k), argv[k]);
    axil_write(PC_START, 32'hFFFF_F005);            // only 10 bits are kept
    expect_reg("PC_START (10 bits)", PC_START, 32'h005);
    axil_write(CYCLES, 32'h1234);                   // read-only: ignored
    expect_reg("CYCLES is read-only", CYCLES, 0);
    expect_reg("unmapped 0x0F0", 13'h0F0, 0);

    // ------------------------------------------- 3. IMEM write window
    axil_write(IMEM + 0,      32'h80C48000);        // VADD v3, v1, v2
    axil_write(IMEM + 4,      32'h60560000);        // VLD v1, [s5]+
    axil_write(IMEM + 13'hFFC, 32'h04000000);       // last slot (1023): HALT
    repeat (2) @(negedge clk);
    check("IMEM[0]",    imem_seen[0],    32'h80C48000);
    check("IMEM[1]",    imem_seen[1],    32'h60560000);
    check("IMEM[1023]", imem_seen[1023], 32'h04000000);
    expect_reg("IMEM reads as 0", IMEM, 0);

    // ------------------------------------------- 4. a normal run with IRQ
    axil_write(ARG(1), 5);
    axil_write(ARG(2), 7);
    axil_write(ARG(14), 0);
    axil_write(ARG(15), 0);
    axil_write(PC_START, 3);
    axil_write(CTRL, C_IRQEN | C_START);
    expect_reg("STATUS while running", STATUS, S_BUSY);
    check("irq low while running", 32'(irq), 0);
    // START again while BUSY must be ignored
    axil_write(CTRL, C_IRQEN | C_START);
    wait_irq(STUB_CYCLES * 2);
    expect_reg("STATUS = DONE", STATUS, S_DONE);
    expect_reg("CYCLES", CYCLES, STUB_CYCLES);
    expect_reg("INSTRS", INSTRS, STUB_CYCLES);
    expect_reg("RESULT0 = ARG1 + ARG2", RESULT(0), 12);
    expect_reg("RESULT1 = stub id", RESULT(1), 32'h57AB0001);
    expect_reg("RESULT2 = PC_START", RESULT(2), 3);
    expect_reg("CTRL reads IRQ_EN", CTRL, C_IRQEN);
    axil_write(STATUS, S_DONE);                     // W1C
    repeat (2) @(negedge clk);
    check("irq cleared by W1C", 32'(irq), 0);
    expect_reg("STATUS after W1C", STATUS, 0);

    // ------------------------------------------- 5. error path
    axil_write(ARG(15), 32'hDEADBEEF);
    axil_write(CTRL, C_IRQEN | C_START);
    wait_irq(STUB_CYCLES * 2);
    expect_reg("STATUS = ERROR", STATUS, S_ERROR);
    expect_reg("ERR_CODE", ERR_CODE, 1);
    expect_reg("ERR_PC", ERR_PC, 3);
    axil_write(STATUS, S_ERROR);
    repeat (2) @(negedge clk);
    check("irq cleared after ERROR", 32'(irq), 0);
    axil_write(ARG(15), 0);

    // ------------------------------------------- 6. SAT, cleared on its own
    axil_write(ARG(14), 1);
    axil_write(CTRL, C_IRQEN | C_START);
    wait_irq(STUB_CYCLES * 2);
    expect_reg("STATUS = DONE|SAT", STATUS, S_DONE | S_SAT);
    axil_write(STATUS, S_DONE);                     // clear DONE only
    expect_reg("SAT survives clearing DONE", STATUS, S_SAT);
    check("irq low once DONE cleared", 32'(irq), 0);
    axil_write(CTRL, C_IRQEN | C_START);            // run again, SAT set again
    wait_irq(STUB_CYCLES * 2);
    axil_write(STATUS, S_SAT);                      // clear SAT only
    expect_reg("DONE survives clearing SAT", STATUS, S_DONE);
    check("irq still high (DONE)", 32'(irq), 1);
    axil_write(STATUS, S_DONE);
    axil_write(ARG(14), 0);

    // ------------------------------------------- 7. IRQ disabled: poll instead
    axil_write(CTRL, C_START);                      // IRQ_EN = 0
    wait_idle();
    expect_reg("DONE without IRQ_EN", STATUS, S_DONE);
    check("no irq when IRQ_EN = 0", 32'(irq), 0);
    axil_write(CTRL, C_IRQEN);                      // enabling now raises irq
    repeat (2) @(negedge clk);
    check("irq once IRQ_EN set", 32'(irq), 1);
    axil_write(STATUS, S_DONE);

    // ------------------------------------------- 8. SOFT_RESET mid-run
    axil_write(CTRL, C_IRQEN | C_START);
    repeat (20) @(negedge clk);
    axil_write(CTRL, C_IRQEN | C_RESET);
    expect_reg("STATUS after SOFT_RESET", STATUS, 0);
    expect_reg("RESULT0 cleared", RESULT(0), 0);
    expect_reg("ARG1 kept", ARG(1), 5);
    repeat (STUB_CYCLES + 10) @(negedge clk);
    check("no irq after SOFT_RESET", 32'(irq), 0);

    // ------------------------------------------- 9. a second clean run
    axil_write(CTRL, C_IRQEN | C_START);
    wait_irq(STUB_CYCLES * 2);
    expect_reg("CYCLES restarts from 0", CYCLES, STUB_CYCLES);
    axil_write(STATUS, S_DONE);

    // ------------------------------------------- 10. AXI stress: 200 random
    for (int i = 0; i < 200; i++) begin
      kk = $urandom_range(1, 15);
      argv[kk] = $urandom;
      axil_write(ARG(kk), argv[kk]);
      expect_reg("ARG stress", ARG(kk), argv[kk]);
    end

    $display("--------------------------------------------");
    $display("%0d checks, %0d errors", checks, errors);
    if (errors == 0) $display("PASS"); else $display("FAIL");
    $finish;
  end

  initial begin
    #2_000_000;
    $display("ERROR: timeout"); $display("FAIL"); $finish;
  end

endmodule
