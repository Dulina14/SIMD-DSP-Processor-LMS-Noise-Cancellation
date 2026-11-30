// =============================================================================
// simd_csr.sv  -  Control / Status Registers + AXI4-Lite slave
// EN4021 Advanced Digital Systems - SIMD processor
//
// The ARM talks to the processor only through this block (M_AXI_GP0).
// Register map: docs/ISA_Specification.md section 7 (also in the team doc).
//
//   0x000 CTRL       RW   [0] START (self-clearing) [1] SOFT_RESET [2] IRQ_EN
//   0x004 STATUS     R/W1C [0] BUSY (RO) [1] DONE [2] ERROR [3] SAT
//   0x008 ERR_CODE   RO
//   0x00C ERR_PC     RO
//   0x010 PC_START   RW
//   0x014 CYCLES     RO   clock cycles while BUSY (cleared at START)
//   0x018 INSTRS     RO   instructions completed (cleared at START)
//   0x01C HW_PARAMS  RO   [7:0] N [15:8] W [23:16] log2 DMEM [31:24] log2 IMEM
//   0x044-0x07C ARG1-ARG15  RW  (ARGk at 0x040 + 4k)
//   0x080-0x09C RESULT0-7   RO  (RESULTk at 0x080 + 4k), written by SOUT
//   0x1000-0x1FFF IMEM      WO  instruction k at 0x1000 + 4k
//
// AXI4-Lite notes
//   * 32-bit accesses only (WSTRB is ignored).
//   * A write is accepted when AWVALID and WVALID are both high (allowed by
//     the AXI spec: a slave may wait for both before raising its READYs).
//   * Reads return data one clock after the address handshake.
//   * Unmapped or read-only targets: writes are ignored, reads return 0,
//     the response is always OKAY.
//
// Other behaviour
//   * START is ignored while BUSY. START also clears DONE / ERROR / SAT and the
//     CYCLES / INSTRS counters, so every run starts clean.
//   * SOFT_RESET resets the core and clears STATUS, counters and RESULTs.
//     ARGs, PC_START, IRQ_EN and IMEM are kept.
//   * irq_o = IRQ_EN & (DONE | ERROR), level-high until the ARM clears the bit.
// =============================================================================
`timescale 1ns/1ps

module simd_csr #(
  parameter int N       = 8,    // lanes
  parameter int W       = 16,   // element width
  parameter int DMEM_AW = 14,   // log2 DMEM depth (16,384 elements)
  parameter int IMEM_AW = 10    // log2 IMEM depth (1,024 instructions)
)(
  input  logic        clk,
  input  logic        rstn,

  // ------------------------------------------------------ AXI4-Lite slave
  input  logic [12:0] s_axil_awaddr,
  input  logic [2:0]  s_axil_awprot,
  input  logic        s_axil_awvalid,
  output logic        s_axil_awready,
  input  logic [31:0] s_axil_wdata,
  input  logic [3:0]  s_axil_wstrb,
  input  logic        s_axil_wvalid,
  output logic        s_axil_wready,
  output logic [1:0]  s_axil_bresp,
  output logic        s_axil_bvalid,
  input  logic        s_axil_bready,
  input  logic [12:0] s_axil_araddr,
  input  logic [2:0]  s_axil_arprot,
  input  logic        s_axil_arvalid,
  output logic        s_axil_arready,
  output logic [31:0] s_axil_rdata,
  output logic [1:0]  s_axil_rresp,
  output logic        s_axil_rvalid,
  input  logic        s_axil_rready,

  // ---------------------------------------------------- to the core
  output logic               start_o,       // 1-clock pulse
  output logic               soft_reset_o,  // 1-clock pulse
  output logic [IMEM_AW-1:0] pc_start_o,
  output logic [15*32-1:0]   args_o,        // ARG1 in [31:0] ... ARG15 in [479:448]

  output logic               imem_we_o,     // IMEM write port (from the ARM)
  output logic [IMEM_AW-1:0] imem_addr_o,
  output logic [31:0]        imem_wdata_o,

  // -------------------------------------------------- from the core
  input  logic               busy_i,        // high from START until HALT/error
  input  logic               done_i,        // 1-clock pulse at the end of DRAIN
  input  logic               err_i,         // 1-clock pulse on an exception
  input  logic [3:0]         err_code_i,    // valid with err_i
  input  logic [IMEM_AW-1:0] err_pc_i,      // valid with err_i
  input  logic               sat_i,         // any lane saturated this clock
  input  logic               retire_i,      // one instruction completed
  input  logic               res_we_i,      // SOUT
  input  logic [2:0]         res_idx_i,
  input  logic [31:0]        res_data_i,

  // ----------------------------------------------------------- interrupt
  output logic               irq_o
);

  // ===========================================================================
  // Register storage
  // ===========================================================================
  logic               irq_en;
  logic               st_done, st_error, st_sat;
  logic [3:0]         err_code;
  logic [IMEM_AW-1:0] err_pc;
  logic [IMEM_AW-1:0] pc_start;
  logic [31:0]        cycles, instrs;
  logic [31:0]        args    [1:15];
  logic [31:0]        results [0:7];

  localparam logic [31:0] HW_PARAMS = {8'(IMEM_AW), 8'(DMEM_AW), 8'(W), 8'(N)};

  // Register index = byte offset / 4, for offsets 0x000-0x0FF
  localparam logic [5:0] R_CTRL = 6'd0, R_STATUS = 6'd1, R_ERRCODE = 6'd2, R_ERRPC = 6'd3,
                         R_PCSTART = 6'd4, R_CYCLES = 6'd5, R_INSTRS = 6'd6, R_HWPARAMS = 6'd7;
  // ARGk  -> index 16 + k  (k = 1..15)
  // RESULTk -> index 32 + k (k = 0..7)

  // ===========================================================================
  // AXI4-Lite write channel
  // ===========================================================================
  wire wr_fire = s_axil_awvalid && s_axil_wvalid && !s_axil_bvalid;

  assign s_axil_awready = wr_fire;
  assign s_axil_wready  = wr_fire;
  assign s_axil_bresp   = 2'b00;            // OKAY

  wire        wr_imem = wr_fire &&  s_axil_awaddr[12];
  wire        wr_reg  = wr_fire && !s_axil_awaddr[12] && (s_axil_awaddr[11:8] == 4'd0);
  wire [5:0]  wr_idx  = s_axil_awaddr[7:2];
  wire [31:0] wd      = s_axil_wdata;

  always_ff @(posedge clk) begin
    if (!rstn)                              s_axil_bvalid <= 1'b0;
    else if (wr_fire)                       s_axil_bvalid <= 1'b1;
    else if (s_axil_bready)                 s_axil_bvalid <= 1'b0;
  end

  // Command pulses
  wire wr_ctrl   = wr_reg && (wr_idx == R_CTRL);
  wire wr_status = wr_reg && (wr_idx == R_STATUS);

  always_ff @(posedge clk) begin
    if (!rstn) begin
      start_o      <= 1'b0;
      soft_reset_o <= 1'b0;
    end else begin
      start_o      <= wr_ctrl && wd[0] && !busy_i;
      soft_reset_o <= wr_ctrl && wd[1];
    end
  end

  // IMEM write port: passes straight through, one clock later
  always_ff @(posedge clk) begin
    if (!rstn) imem_we_o <= 1'b0;
    else       imem_we_o <= wr_imem;
  end
  always_ff @(posedge clk) begin
    if (wr_imem) begin
      imem_addr_o  <= s_axil_awaddr[IMEM_AW+1:2];
      imem_wdata_o <= wd;
    end
  end

  // ===========================================================================
  // RW registers: IRQ_EN, PC_START, ARG1-15
  // ===========================================================================
  always_ff @(posedge clk) begin
    if (!rstn) begin
      irq_en   <= 1'b0;
      pc_start <= '0;
      for (int k = 1; k <= 15; k++) args[k] <= '0;
    end else if (wr_reg) begin
      if (wr_idx == R_CTRL)    irq_en   <= wd[2];
      if (wr_idx == R_PCSTART) pc_start <= wd[IMEM_AW-1:0];
      for (int k = 1; k <= 15; k++)
        if (wr_idx == 6'(16 + k)) args[k] <= wd;
    end
  end

  assign pc_start_o = pc_start;
  always_comb
    for (int k = 1; k <= 15; k++) args_o[(k-1)*32 +: 32] = args[k];

  // ===========================================================================
  // STATUS sticky bits. Set by the core beats clear by the ARM in the same
  // clock, so an event is never lost.
  // ===========================================================================
  wire clr_run = start_o || soft_reset_o;

  always_ff @(posedge clk) begin
    if (!rstn || clr_run) begin
      st_done  <= 1'b0;
      st_error <= 1'b0;
      st_sat   <= 1'b0;
    end else begin
      if (done_i)                    st_done  <= 1'b1;
      else if (wr_status && wd[1])   st_done  <= 1'b0;
      if (err_i)                     st_error <= 1'b1;
      else if (wr_status && wd[2])   st_error <= 1'b0;
      if (sat_i)                     st_sat   <= 1'b1;
      else if (wr_status && wd[3])   st_sat   <= 1'b0;
    end
  end

  always_ff @(posedge clk) begin
    if (!rstn || soft_reset_o) begin
      err_code <= '0;
      err_pc   <= '0;
    end else if (err_i) begin
      err_code <= err_code_i;
      err_pc   <= err_pc_i;
    end
  end

  // ===========================================================================
  // Counters and RESULT registers
  // ===========================================================================
  always_ff @(posedge clk) begin
    if (!rstn || clr_run) begin
      cycles <= '0;
      instrs <= '0;
    end else begin
      if (busy_i)   cycles <= cycles + 1;
      if (retire_i) instrs <= instrs + 1;
    end
  end

  always_ff @(posedge clk) begin
    if (!rstn || soft_reset_o) begin
      for (int k = 0; k < 8; k++) results[k] <= '0;
    end else if (res_we_i) begin
      results[res_idx_i] <= res_data_i;
    end
  end

  // ===========================================================================
  // AXI4-Lite read channel
  // ===========================================================================
  wire rd_fire = s_axil_arvalid && !s_axil_rvalid;
  assign s_axil_arready = rd_fire;
  assign s_axil_rresp   = 2'b00;

  wire [5:0] rd_idx = s_axil_araddr[7:2];
  wire       rd_reg = !s_axil_araddr[12] && (s_axil_araddr[11:8] == 4'd0);

  logic [31:0] rd_mux;
  always_comb begin
    rd_mux = '0;
    if (rd_reg) begin
      case (rd_idx)
        R_CTRL:     rd_mux = {29'd0, irq_en, 2'b00};
        R_STATUS:   rd_mux = {28'd0, st_sat, st_error, st_done, busy_i};
        R_ERRCODE:  rd_mux = {28'd0, err_code};
        R_ERRPC:    rd_mux = 32'(err_pc);
        R_PCSTART:  rd_mux = 32'(pc_start);
        R_CYCLES:   rd_mux = cycles;
        R_INSTRS:   rd_mux = instrs;
        R_HWPARAMS: rd_mux = HW_PARAMS;
        default: begin
          for (int k = 1; k <= 15; k++) if (rd_idx == 6'(16 + k)) rd_mux = args[k];
          for (int k = 0; k < 8;   k++) if (rd_idx == 6'(32 + k)) rd_mux = results[k];
        end
      endcase
    end
    // IMEM (0x1000-0x1FFF) is write-only: reads return 0
  end

  always_ff @(posedge clk) begin
    if (!rstn)                    s_axil_rvalid <= 1'b0;
    else if (rd_fire)             s_axil_rvalid <= 1'b1;
    else if (s_axil_rready)       s_axil_rvalid <= 1'b0;
  end

  always_ff @(posedge clk) begin
    if (rd_fire) s_axil_rdata <= rd_mux;
  end

  // ===========================================================================
  // Interrupt
  // ===========================================================================
  assign irq_o = irq_en && (st_done || st_error);

endmodule
