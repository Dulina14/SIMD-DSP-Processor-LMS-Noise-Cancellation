// =============================================================================
// simd_top_stub.v  -  stand-in for simd_top (same ports, fake compute)
// EN4021 Advanced Digital Systems - SIMD processor
//
// Purpose: lets the block design (WP-C) and the C driver (WP-D) be built and
// tested on the board before the real processor exists. When the real
// simd_top is ready it replaces this file with the SAME ports, so the block
// design wiring does not change.
//
// What is real:  the AXI-Lite register block (simd_csr, reused unchanged in
//                the final design), the register map, the interrupt.
// What is fake:  the core. After START it stays BUSY for STUB_CYCLES clocks,
//                then finishes like a real program would:
//                  RESULT0 = ARG1 + ARG2      (proves ARGs reach the core)
//                  RESULT1 = 0x57AB0001       (says "this is the stub")
//                  RESULT2 = PC_START         (proves PC_START reaches the core)
//                  INSTRS  = STUB_CYCLES
//                Test hooks for the driver:
//                  ARG15 = 0xDEADBEEF -> ends with ERROR, ERR_CODE = 1,
//                                        ERR_PC = PC_START (instead of DONE)
//                  ARG14 bit 0 = 1    -> also sets STATUS.SAT
//                The AXI master (m_axi, for the DMA) is idle: no transfers.
//
// Written in Verilog-2001 so Vivado's "Add Module" (module reference) accepts
// it as a block-design module. simd_csr.sv underneath may be SystemVerilog.
// =============================================================================
`timescale 1ns/1ps

module simd_top_stub #(
  parameter integer N              = 8,
  parameter integer W              = 16,
  parameter integer DMEM_AW        = 14,
  parameter integer IMEM_AW        = 10,
  parameter integer M_AXI_ID_WIDTH = 1,
  parameter integer STUB_CYCLES    = 1000   // 10 us at 100 MHz
)(
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axil:m_axi, ASSOCIATED_RESET rstn, FREQ_HZ 100000000" *)
  input  wire        clk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rstn RST" *)
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  input  wire        rstn,

  // ------------------------------------------- AXI4-Lite slave (from GP0)
  input  wire [12:0] s_axil_awaddr,
  input  wire [2:0]  s_axil_awprot,
  input  wire        s_axil_awvalid,
  output wire        s_axil_awready,
  input  wire [31:0] s_axil_wdata,
  input  wire [3:0]  s_axil_wstrb,
  input  wire        s_axil_wvalid,
  output wire        s_axil_wready,
  output wire [1:0]  s_axil_bresp,
  output wire        s_axil_bvalid,
  input  wire        s_axil_bready,
  input  wire [12:0] s_axil_araddr,
  input  wire [2:0]  s_axil_arprot,
  input  wire        s_axil_arvalid,
  output wire        s_axil_arready,
  output wire [31:0] s_axil_rdata,
  output wire [1:0]  s_axil_rresp,
  output wire        s_axil_rvalid,
  input  wire        s_axil_rready,

  // --------------------------------------- AXI4 master (to HP0, for DMA)
  output wire [M_AXI_ID_WIDTH-1:0] m_axi_awid,
  output wire [31:0] m_axi_awaddr,
  output wire [7:0]  m_axi_awlen,
  output wire [2:0]  m_axi_awsize,
  output wire [1:0]  m_axi_awburst,
  output wire        m_axi_awlock,
  output wire [3:0]  m_axi_awcache,
  output wire [2:0]  m_axi_awprot,
  output wire        m_axi_awvalid,
  input  wire        m_axi_awready,
  output wire [63:0] m_axi_wdata,
  output wire [7:0]  m_axi_wstrb,
  output wire        m_axi_wlast,
  output wire        m_axi_wvalid,
  input  wire        m_axi_wready,
  input  wire [M_AXI_ID_WIDTH-1:0] m_axi_bid,
  input  wire [1:0]  m_axi_bresp,
  input  wire        m_axi_bvalid,
  output wire        m_axi_bready,
  output wire [M_AXI_ID_WIDTH-1:0] m_axi_arid,
  output wire [31:0] m_axi_araddr,
  output wire [7:0]  m_axi_arlen,
  output wire [2:0]  m_axi_arsize,
  output wire [1:0]  m_axi_arburst,
  output wire        m_axi_arlock,
  output wire [3:0]  m_axi_arcache,
  output wire [2:0]  m_axi_arprot,
  output wire        m_axi_arvalid,
  input  wire        m_axi_arready,
  input  wire [M_AXI_ID_WIDTH-1:0] m_axi_rid,
  input  wire [63:0] m_axi_rdata,
  input  wire [1:0]  m_axi_rresp,
  input  wire        m_axi_rlast,
  input  wire        m_axi_rvalid,
  output wire        m_axi_rready,

  // ------------------------------------------------ interrupt (to IRQ_F2P)
  (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
  (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
  output wire        irq
);

  // ===========================================================================
  // Register block (the real one)
  // ===========================================================================
  wire               start, soft_reset;
  wire [IMEM_AW-1:0] pc_start;
  wire [15*32-1:0]   args;
  wire               imem_we;
  wire [IMEM_AW-1:0] imem_addr;
  wire [31:0]        imem_wdata;

  reg                busy, done_p, err_p, sat_p, res_we;
  reg  [2:0]         res_idx;
  reg  [31:0]        res_data;

  simd_csr #(.N(N), .W(W), .DMEM_AW(DMEM_AW), .IMEM_AW(IMEM_AW)) u_csr (
    .clk            (clk),
    .rstn           (rstn),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awprot  (s_axil_awprot),
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awready (s_axil_awready),
    .s_axil_wdata   (s_axil_wdata),
    .s_axil_wstrb   (s_axil_wstrb),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wready  (s_axil_wready),
    .s_axil_bresp   (s_axil_bresp),
    .s_axil_bvalid  (s_axil_bvalid),
    .s_axil_bready  (s_axil_bready),
    .s_axil_araddr  (s_axil_araddr),
    .s_axil_arprot  (s_axil_arprot),
    .s_axil_arvalid (s_axil_arvalid),
    .s_axil_arready (s_axil_arready),
    .s_axil_rdata   (s_axil_rdata),
    .s_axil_rresp   (s_axil_rresp),
    .s_axil_rvalid  (s_axil_rvalid),
    .s_axil_rready  (s_axil_rready),
    .start_o        (start),
    .soft_reset_o   (soft_reset),
    .pc_start_o     (pc_start),
    .args_o         (args),
    .imem_we_o      (imem_we),
    .imem_addr_o    (imem_addr),
    .imem_wdata_o   (imem_wdata),
    .busy_i         (busy),
    .done_i         (done_p),
    .err_i          (err_p),
    .err_code_i     (4'd1),
    .err_pc_i       (pc_start),
    .sat_i          (sat_p),
    .retire_i       (busy),
    .res_we_i       (res_we),
    .res_idx_i      (res_idx),
    .res_data_i     (res_data),
    .irq_o          (irq)
  );

  // ===========================================================================
  // Fake core: BUSY for STUB_CYCLES clocks, then DONE (or ERROR)
  // ===========================================================================
  wire [31:0] arg1  = args[ 0*32 +: 32];
  wire [31:0] arg2  = args[ 1*32 +: 32];
  wire [31:0] arg14 = args[13*32 +: 32];
  wire [31:0] arg15 = args[14*32 +: 32];

  reg [31:0] cnt;

  always @(posedge clk) begin
    if (!rstn || soft_reset) begin
      busy   <= 1'b0;
      cnt    <= 32'd0;
      done_p <= 1'b0;
      err_p  <= 1'b0;
      sat_p  <= 1'b0;
      res_we <= 1'b0;
    end else begin
      done_p <= 1'b0;
      err_p  <= 1'b0;
      sat_p  <= 1'b0;
      res_we <= 1'b0;

      if (!busy) begin
        if (start) begin
          busy <= 1'b1;
          cnt  <= 32'd0;
        end
      end else begin
        cnt <= cnt + 1;
        // write three results early in the run, like SOUT would
        if (cnt == 1) begin res_we <= 1'b1; res_idx <= 3'd0; res_data <= arg1 + arg2;   end
        if (cnt == 2) begin res_we <= 1'b1; res_idx <= 3'd1; res_data <= 32'h57AB0001;  end
        if (cnt == 3) begin res_we <= 1'b1; res_idx <= 3'd2; res_data <= {{(32-IMEM_AW){1'b0}}, pc_start}; end
        if (cnt == STUB_CYCLES - 1) begin
          busy  <= 1'b0;
          sat_p <= arg14[0];
          if (arg15 == 32'hDEADBEEF) err_p  <= 1'b1;
          else                       done_p <= 1'b1;
        end
      end
    end
  end

  // ===========================================================================
  // AXI master: idle in the stub (the real DMA drives it)
  // ===========================================================================
  assign m_axi_awid    = {M_AXI_ID_WIDTH{1'b0}};
  assign m_axi_awaddr  = 32'd0;
  assign m_axi_awlen   = 8'd0;
  assign m_axi_awsize  = 3'd3;      // 8 bytes per beat
  assign m_axi_awburst = 2'b01;     // INCR
  assign m_axi_awlock  = 1'b0;
  assign m_axi_awcache = 4'b0011;
  assign m_axi_awprot  = 3'b000;
  assign m_axi_awvalid = 1'b0;
  assign m_axi_wdata   = 64'd0;
  assign m_axi_wstrb   = 8'd0;
  assign m_axi_wlast   = 1'b0;
  assign m_axi_wvalid  = 1'b0;
  assign m_axi_bready  = 1'b1;
  assign m_axi_arid    = {M_AXI_ID_WIDTH{1'b0}};
  assign m_axi_araddr  = 32'd0;
  assign m_axi_arlen   = 8'd0;
  assign m_axi_arsize  = 3'd3;
  assign m_axi_arburst = 2'b01;
  assign m_axi_arlock  = 1'b0;
  assign m_axi_arcache = 4'b0011;
  assign m_axi_arprot  = 3'b000;
  assign m_axi_arvalid = 1'b0;
  assign m_axi_rready  = 1'b1;

endmodule
