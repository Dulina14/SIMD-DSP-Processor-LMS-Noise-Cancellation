// =============================================================================
// axi_mem_model.sv  -  AXI4 slave memory for testbenches (stands in for DDR)
//
// Behaves like DDR behind S_AXI_HP0, with random delays everywhere, and checks
// the AXI rules the DMA must follow. Any violation increments `violations`
// and prints a message.
//   * ARREADY / AWREADY / WREADY / RVALID / BVALID come after random delays
//   * read data starts LAT_MIN..LAT_MAX clocks after the address
//   * checks: 64-bit beats (SIZE = 3), INCR bursts, 8-byte aligned addresses,
//             no burst crosses a 4 KB boundary, WLAST exactly on the last beat,
//             VALID stays high and payload stays stable until READY
//   * addresses in [err_lo, err_hi) answer SLVERR (to test DMA_ERROR)
// Memory: BYTES bytes starting at BASE. Testbench access: mem[] (bytes).
// =============================================================================
`timescale 1ns/1ps

module axi_mem_model #(
  parameter logic [31:0] BASE  = 32'h1000_0000,
  parameter int          BYTES = 1 << 17,
  parameter int          IDW   = 1,
  parameter int          LAT_MIN = 4,
  parameter int          LAT_MAX = 30
)(
  input  logic           clk,
  input  logic           rstn,
  input  logic [IDW-1:0] awid,
  input  logic [31:0]    awaddr,
  input  logic [7:0]     awlen,
  input  logic [2:0]     awsize,
  input  logic [1:0]     awburst,
  input  logic           awvalid,
  output logic           awready,
  input  logic [63:0]    wdata,
  input  logic [7:0]     wstrb,
  input  logic           wlast,
  input  logic           wvalid,
  output logic           wready,
  output logic [IDW-1:0] bid,
  output logic [1:0]     bresp,
  output logic           bvalid,
  input  logic           bready,
  input  logic [IDW-1:0] arid,
  input  logic [31:0]    araddr,
  input  logic [7:0]     arlen,
  input  logic [2:0]     arsize,
  input  logic [1:0]     arburst,
  input  logic           arvalid,
  output logic           arready,
  output logic [IDW-1:0] rid,
  output logic [63:0]    rdata,
  output logic [1:0]     rresp,
  output logic           rlast,
  output logic           rvalid,
  input  logic           rready
);

  logic [7:0]  mem [0:BYTES-1];
  int          violations = 0;
  int          n_rd_bursts = 0, n_wr_bursts = 0;
  logic [31:0] err_lo = 32'hFFFF_FFFF, err_hi = 32'hFFFF_FFFF;
  logic [31:0] ra, wa;
  logic [7:0]  rlen, wlen;
  bit          errb;

  task automatic violation(string msg);
    violations++;
    $display("AXI VIOLATION [%0t] %s", $time, msg);
  endtask

  task automatic check_burst(string ch, logic [31:0] a, logic [7:0] len, logic [2:0] size, logic [1:0] burst);
    if (size != 3)   violation($sformatf("%s: SIZE %0d, expected 3 (8 bytes)", ch, size));
    if (burst != 1)  violation($sformatf("%s: BURST %0d, expected INCR", ch, burst));
    if (a[2:0] != 0) violation($sformatf("%s: address 0x%08h not 8-byte aligned", ch, a));
    if ((a & 32'hFFF) + (32'(len) + 1) * 8 > 4096)
      violation($sformatf("%s: burst at 0x%08h, %0d beats crosses a 4 KB boundary", ch, a, len + 1));
    if (a < BASE || a + (32'(len) + 1) * 8 > BASE + BYTES)
      violation($sformatf("%s: burst at 0x%08h outside the memory", ch, a));
  endtask

  function automatic bit is_err(logic [31:0] a);
    return a >= err_lo && a < err_hi;
  endfunction

  // ------------------------------------------- stability checks (VALID held)
  logic [31:0] ar_hold_addr; logic ar_wait = 0;
  logic [31:0] aw_hold_addr; logic aw_wait = 0;
  logic [63:0] w_hold_data;  logic w_wait = 0;
  always @(posedge clk) if (rstn) begin
    if (ar_wait && !arvalid) violation("ARVALID dropped before ARREADY");
    if (ar_wait && arvalid && araddr !== ar_hold_addr) violation("ARADDR changed while waiting");
    if (aw_wait && !awvalid) violation("AWVALID dropped before AWREADY");
    if (aw_wait && awvalid && awaddr !== aw_hold_addr) violation("AWADDR changed while waiting");
    if (w_wait && !wvalid)  violation("WVALID dropped before WREADY");
    if (w_wait && wvalid && wdata !== w_hold_data) violation("WDATA changed while waiting");
    ar_wait <= arvalid && !arready;  ar_hold_addr <= araddr;
    aw_wait <= awvalid && !awready;  aw_hold_addr <= awaddr;
    w_wait  <= wvalid && !wready;    w_hold_data  <= wdata;
  end

  // ================================================================ reads
  initial begin
    arready = 0; rvalid = 0; rlast = 0; rdata = '0; rresp = 0; rid = '0;
    forever begin
      @(negedge clk);
      if (rstn && arvalid) begin
      repeat ($urandom_range(0, 3)) @(negedge clk);     // random ARREADY delay
      arready = 1;
      @(posedge clk);
      ra = araddr; rlen = arlen; rid = arid;
      check_burst("AR", araddr, arlen, arsize, arburst);
      n_rd_bursts++;
      @(negedge clk); arready = 0;
      repeat ($urandom_range(LAT_MIN, LAT_MAX)) @(negedge clk);
      for (int b = 0; b <= rlen; b++) begin
        while ($urandom_range(0, 3) == 0) @(negedge clk); // gaps between beats
        for (int k = 0; k < 8; k++) rdata[k*8 +: 8] = mem[(ra - BASE) + b*8 + k];
        rresp  = is_err(ra + b*8) ? 2'b10 : 2'b00;
        rlast  = (b == rlen);
        rvalid = 1;
        do @(posedge clk); while (!rready);              // hold until accepted
        @(negedge clk);
        rvalid = 0; rlast = 0;
      end
      end
    end
  end

  // =============================================================== writes
  initial begin
    awready = 0; wready = 0; bvalid = 0; bresp = 0; bid = '0;
    forever begin
      @(negedge clk);
      if (rstn && awvalid) begin
      repeat ($urandom_range(0, 3)) @(negedge clk);
      awready = 1;
      @(posedge clk);
      wa = awaddr; wlen = awlen; bid = awid;
      check_burst("AW", awaddr, awlen, awsize, awburst);
      n_wr_bursts++;
      @(negedge clk); awready = 0;
      errb = 0;
      for (int b = 0; b <= wlen; b++) begin
        while ($urandom_range(0, 3) == 0) @(negedge clk); // random WREADY stalls
        wready = 1;
        do @(posedge clk); while (!wvalid);
        if (wlast !== (b == wlen))
          violation($sformatf("WLAST = %b on beat %0d of %0d", wlast, b + 1, wlen + 1));
        if (is_err(wa + b*8)) errb = 1;
        else for (int k = 0; k < 8; k++)
          if (wstrb[k]) mem[(wa - BASE) + b*8 + k] = wdata[k*8 +: 8];
        @(negedge clk); wready = 0;
      end
      repeat ($urandom_range(0, 5)) @(negedge clk);
      bresp = errb ? 2'b10 : 2'b00;
      bvalid = 1;
      do @(posedge clk); while (!bready);
      @(negedge clk); bvalid = 0;
      end
    end
  end

endmodule
