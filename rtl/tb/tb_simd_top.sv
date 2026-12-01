// =============================================================================
// tb_simd_top.sv  -  full-system test: simd_top + AXI memory, driven like the ARM
//
//   vvp top.vvp +TEST=../tests/lms_anc            (one test)
//   vvp top.vvp +TEST=../tests/lms_anc +DMAERR    (also: DDR answers SLVERR)
//
// Exactly the sequence the C driver will use, all over AXI4-Lite:
//   1. write the program into the IMEM window (0x1000 + 4k)
//   2. load the input data into "DDR" (the AXI memory model)
//   3. write ARG1-15, PC_START, then CTRL = IRQ_EN | START
//   4. wait for the interrupt, read STATUS, ERR_CODE, ERR_PC, CYCLES, RESULT0-7
//   5. compare the output data in DDR, then clear STATUS (W1C)
// The data moves through the real DMA engine and AXI4 bursts with random
// delays; the memory model checks every AXI rule on the way.
// Test files: tools/gen_core_tests.py.
// =============================================================================
`timescale 1ns/1ps

module tb_simd_top;

  localparam logic [31:0] DDR_BASE  = 32'h1000_0000;
  localparam int          DDR_WORDS = 1 << 15;          // 64 KB

  localparam logic [12:0] CTRL = 13'h000, STATUS = 13'h004, ERR_CODE = 13'h008,
                          ERR_PC = 13'h00C, PC_START = 13'h010, CYCLES = 13'h014,
                          INSTRS = 13'h018, HW_PARAMS = 13'h01C;

  logic clk = 0, rstn = 0;
  always #5 clk = ~clk;                                // 100 MHz

  // ------------------------------------------------------------ AXI-Lite
  logic [12:0] awaddr = 0, araddr = 0;
  logic [31:0] wdata = 0;
  logic        awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  wire         awready, wready, bvalid, arready, rvalid, irq;
  wire  [1:0]  bresp, rresp;
  wire  [31:0] rdata;

  // ---------------------------------------------------------------- AXI4
  wire [0:0]  m_awid, m_bid, m_arid, m_rid;
  wire [31:0] m_awaddr, m_araddr;
  wire [7:0]  m_awlen, m_arlen, m_wstrb;
  wire [2:0]  m_awsize, m_arsize, m_awprot, m_arprot;
  wire [1:0]  m_awburst, m_arburst, m_bresp, m_rresp;
  wire        m_awlock, m_arlock;
  wire [3:0]  m_awcache, m_arcache;
  wire        m_awvalid, m_awready, m_wlast, m_wvalid, m_wready, m_bvalid, m_bready;
  wire        m_arvalid, m_arready, m_rlast, m_rvalid, m_rready;
  wire [63:0] m_wdata, m_rdata;

  simd_top dut (
    .clk(clk), .rstn(rstn),
    .s_axil_awaddr(awaddr), .s_axil_awprot(3'b0), .s_axil_awvalid(awvalid), .s_axil_awready(awready),
    .s_axil_wdata(wdata), .s_axil_wstrb(4'hF), .s_axil_wvalid(wvalid), .s_axil_wready(wready),
    .s_axil_bresp(bresp), .s_axil_bvalid(bvalid), .s_axil_bready(bready),
    .s_axil_araddr(araddr), .s_axil_arprot(3'b0), .s_axil_arvalid(arvalid), .s_axil_arready(arready),
    .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rvalid(rvalid), .s_axil_rready(rready),
    .m_axi_awid(m_awid), .m_axi_awaddr(m_awaddr), .m_axi_awlen(m_awlen), .m_axi_awsize(m_awsize),
    .m_axi_awburst(m_awburst), .m_axi_awlock(m_awlock), .m_axi_awcache(m_awcache), .m_axi_awprot(m_awprot),
    .m_axi_awvalid(m_awvalid), .m_axi_awready(m_awready),
    .m_axi_wdata(m_wdata), .m_axi_wstrb(m_wstrb), .m_axi_wlast(m_wlast),
    .m_axi_wvalid(m_wvalid), .m_axi_wready(m_wready),
    .m_axi_bid(m_bid), .m_axi_bresp(m_bresp), .m_axi_bvalid(m_bvalid), .m_axi_bready(m_bready),
    .m_axi_arid(m_arid), .m_axi_araddr(m_araddr), .m_axi_arlen(m_arlen), .m_axi_arsize(m_arsize),
    .m_axi_arburst(m_arburst), .m_axi_arlock(m_arlock), .m_axi_arcache(m_arcache), .m_axi_arprot(m_arprot),
    .m_axi_arvalid(m_arvalid), .m_axi_arready(m_arready),
    .m_axi_rid(m_rid), .m_axi_rdata(m_rdata), .m_axi_rresp(m_rresp), .m_axi_rlast(m_rlast),
    .m_axi_rvalid(m_rvalid), .m_axi_rready(m_rready),
    .irq(irq)
  );

  axi_mem_model #(.BASE(DDR_BASE), .BYTES(2 * DDR_WORDS)) ddr (
    .clk(clk), .rstn(rstn),
    .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen), .awsize(m_awsize), .awburst(m_awburst),
    .awvalid(m_awvalid), .awready(m_awready),
    .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast), .wvalid(m_wvalid), .wready(m_wready),
    .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready),
    .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen), .arsize(m_arsize), .arburst(m_arburst),
    .arvalid(m_arvalid), .arready(m_arready),
    .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast), .rvalid(m_rvalid), .rready(m_rready)
  );

  // ===================================================== AXI-Lite master
  int errors = 0;

  task automatic axil_write(logic [12:0] addr, logic [31:0] data);
    @(negedge clk);
    awaddr = addr; wdata = data; awvalid = 1; wvalid = 1;
    do @(posedge clk); while (!(awready && wready));
    @(negedge clk);
    awvalid = 0; wvalid = 0; bready = 1;
    do @(posedge clk); while (!bvalid);
    @(negedge clk);
    bready = 0;
  endtask

  task automatic axil_read(logic [12:0] addr, output logic [31:0] data);
    @(negedge clk);
    araddr = addr; arvalid = 1;
    do @(posedge clk); while (!arready);
    @(negedge clk);
    arvalid = 0; rready = 1;
    do @(posedge clk); while (!rvalid);
    data = rdata;
    @(negedge clk);
    rready = 0;
  endtask

  // ================================================================ test
  string       dir;
  logic [31:0] prog    [0:1023];
  logic [31:0] argv    [0:14];
  logic [31:0] res_exp [0:7];
  logic [31:0] meta    [0:5];
  logic [15:0] img     [0:DDR_WORDS-1];
  logic [15:0] exp_img [0:DDR_WORDS-1];
  logic [31:0] v, status, code, epc, cycles, instrs;
  int          bad, n;
  bit          dmaerr;

  initial begin
    if (!$value$plusargs("TEST=%s", dir)) dir = "../tests/lms_anc";
    dmaerr = $test$plusargs("DMAERR");
    $readmemh({dir, "/prog.hex"},    prog);
    $readmemh({dir, "/args.hex"},    argv);
    $readmemh({dir, "/res_exp.hex"}, res_exp);
    $readmemh({dir, "/meta.hex"},    meta);
    for (int i = 0; i < DDR_WORDS; i++) begin img[i] = 0; exp_img[i] = 0; end
    $readmemh({dir, "/ddr_in.hex"},  img);
    $readmemh({dir, "/ddr_exp.hex"}, exp_img);
    for (int i = 0; i < DDR_WORDS; i++) begin              // "DDR" contents
      ddr.mem[2*i]     = img[i][7:0];
      ddr.mem[2*i + 1] = img[i][15:8];
    end
    if (dmaerr) begin                                       // DDR word 4096 onwards fails
      ddr.err_lo = DDR_BASE + 32'h2000;
      ddr.err_hi = DDR_BASE + 32'h2010;
    end

    repeat (5) @(negedge clk);
    rstn = 1;
    repeat (2) @(negedge clk);

    axil_read(HW_PARAMS, v);
    if (v !== 32'h0A0E1008) begin errors++; $display("ERROR: HW_PARAMS = %08h", v); end

    // 1. program
    for (int k = 0; k < meta[5]; k++) axil_write(13'h1000 + 13'(4 * k), prog[k]);
    // 3. arguments, start
    for (int k = 1; k <= 15; k++) axil_write(13'h040 + 13'(4 * k), argv[k - 1]);
    axil_write(PC_START, 0);
    axil_write(CTRL, 32'h5);                                // IRQ_EN | START

    // 4. wait for the interrupt
    n = 0;
    while (!irq && n < 3_000_000) begin @(negedge clk); n++; end
    if (!irq) begin errors++; $display("ERROR: no interrupt (timeout)"); end

    axil_read(STATUS, status);
    axil_read(ERR_CODE, code);
    axil_read(ERR_PC, epc);
    axil_read(CYCLES, cycles);
    axil_read(INSTRS, instrs);

    if (dmaerr) begin
      if (!(status[2] && code == 5)) begin
        errors++; $display("ERROR: expected DMA_ERROR (code 5), STATUS %08h code %0d", status, code);
      end
    end else if (meta[0] != 0) begin
      if (!(status[2] && code == meta[0] && epc == meta[1])) begin
        errors++;
        $display("ERROR: expected exception %0d at PC %0d; STATUS %08h code %0d PC %0d",
                 meta[0], meta[1], status, code, epc);
      end
    end else begin
      if (!status[1] || status[2]) begin
        errors++; $display("ERROR: STATUS %08h (code %0d at PC %0d), expected DONE", status, code, epc);
      end
      if (meta[4] != 2 && status[3] != meta[4][0]) begin
        errors++; $display("ERROR: STATUS.SAT = %0d, expected %0d", status[3], meta[4]);
      end
      for (int k = 0; k < 8; k++) if (meta[2][k]) begin
        axil_read(13'h080 + 13'(4 * k), v);
        if (v !== res_exp[k]) begin
          errors++; $display("ERROR: RESULT%0d = %0d, expected %0d", k, $signed(v), $signed(res_exp[k]));
        end
      end
      // 5. output data in DDR
      bad = 0;
      for (int i = 0; i < meta[3]; i++)
        if ({ddr.mem[2*i + 1], ddr.mem[2*i]} !== exp_img[i]) begin
          if (bad < 5) $display("ERROR: DDR word %0d = %0d, expected %0d",
                                i, $signed({ddr.mem[2*i + 1], ddr.mem[2*i]}), $signed(exp_img[i]));
          bad++;
        end
      if (bad) begin errors++; $display("       %0d DDR words differ", bad); end
    end

    // clear the interrupt
    axil_write(STATUS, 32'hE);
    repeat (3) @(negedge clk);
    if (irq) begin errors++; $display("ERROR: irq still high after W1C"); end

    errors += ddr.violations;

    $display("");
    $display("==================================================");
    $display(" TEST    : %s%s", dir, dmaerr ? "  (with DMA error)" : "");
    $display(" CYCLES  : %0d   INSTRUCTIONS: %0d", cycles, instrs);
    $display(" AXI     : %0d read bursts, %0d write bursts, %0d rule violations",
             ddr.n_rd_bursts, ddr.n_wr_bursts, ddr.violations);
    $display(" ERRORS  : %0d", errors);
    $display(" RESULT  : %s", errors == 0 ? "PASS" : "FAIL");
    $display("==================================================");
    $finish;
  end

endmodule
