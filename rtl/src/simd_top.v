// =============================================================================
// simd_top.v  -  the SIMD processor, as one block for the Vivado block design
// EN4021 Advanced Digital Systems - SIMD processor
//
//   s_axil (AXI4-Lite, from M_AXI_GP0) --> simd_csr --+--> simd_core --+
//                                                     |               |
//   irq  (to IRQ_F2P)  <------------------------------+    DMA cmds   |
//                                                                     v
//   m_axi (AXI4, 64-bit, to S_AXI_HP0) <------------------------- simd_dma
//                                          DMEM port B (rows) <-->  simd_core
//
// Same ports and parameters as simd_top_stub.v, so it replaces the stub in the
// block design without any rewiring. Written in Verilog-2001 because Vivado's
// "Add Module" needs a Verilog or VHDL top file; everything below it is
// SystemVerilog. DMA needs N >= 4 (a DMEM row must be at least one 64-bit beat).
// =============================================================================
`timescale 1ns/1ps

module simd_top #(
  parameter integer N              = 8,
  parameter integer W              = 16,
  parameter integer DMEM_AW        = 14,
  parameter integer IMEM_AW        = 10,
  parameter integer M_AXI_ID_WIDTH = 1
)(
  // FREQ_HZ must equal FCLK_CLK0 in the block design (hw/create_soc.tcl),
  // otherwise Validate Design reports a FREQ_HZ mismatch on s_axil / m_axi.
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axil:m_axi, ASSOCIATED_RESET rstn, FREQ_HZ 50000000" *)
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


  localparam integer LB = (N <= 1) ? 1 : $clog2(N);
  localparam integer RW = DMEM_AW - LB;

  // ---------------------------------------------- register block <-> core
  wire               start, soft_reset;
  wire [IMEM_AW-1:0] pc_start;
  wire [15*32-1:0]   args;
  wire               imem_we;
  wire [IMEM_AW-1:0] imem_addr;
  wire [31:0]        imem_wdata;
  wire               busy, done, err, sat, retire, res_we;
  wire [3:0]         err_code;
  wire [IMEM_AW-1:0] err_pc;
  wire [2:0]         res_idx;
  wire [31:0]        res_data;

  // ---------------------------------------------------- core <-> DMA
  wire               cmd_valid, cmd_ready, cmd_wr;
  wire [31:0]        cmd_ddr;
  wire [RW-1:0]      cmd_row;
  wire [RW:0]        cmd_rows;
  wire               done_rd, done_wr, dma_err;
  wire               b_en, b_we;
  wire [RW-1:0]      b_row;
  wire [N*W-1:0]     b_wdata, b_rdata;

  simd_csr #(.N(N), .W(W), .DMEM_AW(DMEM_AW), .IMEM_AW(IMEM_AW)) u_csr (
    .clk(clk), .rstn(rstn),
    .s_axil_awaddr(s_axil_awaddr), .s_axil_awprot(s_axil_awprot),
    .s_axil_awvalid(s_axil_awvalid), .s_axil_awready(s_axil_awready),
    .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
    .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready),
    .s_axil_bresp(s_axil_bresp), .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready),
    .s_axil_araddr(s_axil_araddr), .s_axil_arprot(s_axil_arprot),
    .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
    .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp),
    .s_axil_rvalid(s_axil_rvalid), .s_axil_rready(s_axil_rready),
    .start_o(start), .soft_reset_o(soft_reset), .pc_start_o(pc_start), .args_o(args),
    .imem_we_o(imem_we), .imem_addr_o(imem_addr), .imem_wdata_o(imem_wdata),
    .busy_i(busy), .done_i(done), .err_i(err), .err_code_i(err_code), .err_pc_i(err_pc),
    .sat_i(sat), .retire_i(retire),
    .res_we_i(res_we), .res_idx_i(res_idx), .res_data_i(res_data),
    .irq_o(irq)
  );

  simd_core #(.N(N), .DMEM_AW(DMEM_AW), .IMEM_AW(IMEM_AW)) u_core (
    .clk(clk), .rstn(rstn),
    .start(start), .soft_reset(soft_reset), .pc_start(pc_start), .args(args),
    .imem_we(imem_we), .imem_waddr(imem_addr), .imem_wdata(imem_wdata),
    .busy(busy), .done(done), .err(err), .err_code(err_code), .err_pc(err_pc),
    .sat(sat), .retire(retire), .res_we(res_we), .res_idx(res_idx), .res_data(res_data),
    .dma_cmd_valid(cmd_valid), .dma_cmd_ready(cmd_ready), .dma_cmd_wr(cmd_wr),
    .dma_cmd_ddr(cmd_ddr), .dma_cmd_row(cmd_row), .dma_cmd_rows(cmd_rows),
    .dma_done_rd(done_rd), .dma_done_wr(done_wr), .dma_err(dma_err),
    .dmem_b_en(b_en), .dmem_b_we(b_we), .dmem_b_row(b_row),
    .dmem_b_wdata(b_wdata), .dmem_b_rdata(b_rdata)
  );

  simd_dma #(.N(N), .W(W), .DMEM_AW(DMEM_AW), .ID_WIDTH(M_AXI_ID_WIDTH)) u_dma (
    .clk(clk), .rstn(rstn),
    .cmd_valid(cmd_valid), .cmd_ready(cmd_ready), .cmd_wr(cmd_wr),
    .cmd_ddr(cmd_ddr), .cmd_row(cmd_row), .cmd_rows(cmd_rows),
    .done_rd(done_rd), .done_wr(done_wr), .err(dma_err),
    .dmem_en(b_en), .dmem_we(b_we), .dmem_row(b_row),
    .dmem_wdata(b_wdata), .dmem_rdata(b_rdata),
    .m_axi_awid(m_axi_awid), .m_axi_awaddr(m_axi_awaddr), .m_axi_awlen(m_axi_awlen),
    .m_axi_awsize(m_axi_awsize), .m_axi_awburst(m_axi_awburst), .m_axi_awlock(m_axi_awlock),
    .m_axi_awcache(m_axi_awcache), .m_axi_awprot(m_axi_awprot),
    .m_axi_awvalid(m_axi_awvalid), .m_axi_awready(m_axi_awready),
    .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb), .m_axi_wlast(m_axi_wlast),
    .m_axi_wvalid(m_axi_wvalid), .m_axi_wready(m_axi_wready),
    .m_axi_bid(m_axi_bid), .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid),
    .m_axi_bready(m_axi_bready),
    .m_axi_arid(m_axi_arid), .m_axi_araddr(m_axi_araddr), .m_axi_arlen(m_axi_arlen),
    .m_axi_arsize(m_axi_arsize), .m_axi_arburst(m_axi_arburst), .m_axi_arlock(m_axi_arlock),
    .m_axi_arcache(m_axi_arcache), .m_axi_arprot(m_axi_arprot),
    .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
    .m_axi_rid(m_axi_rid), .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp),
    .m_axi_rlast(m_axi_rlast), .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready)
  );

endmodule
