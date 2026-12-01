// =============================================================================
// simd_dma.sv  -  DMA engine: Local Data Memory <-> DDR over one AXI4 master
// EN4021 Advanced Digital Systems - SIMD processor
//
// The Control Unit sends one command per DMARD / DMAWR instruction:
//     direction, DDR byte address, first DMEM row, number of rows
// Commands wait in a 4-entry queue and run one at a time, in order.
// When a command has finished, done_rd or done_wr pulses for one clock.
//
// AXI4 master, 64-bit data (to S_AXI_HP0 through a SmartConnect):
//   * INCR bursts of up to 16 beats (128 bytes), 8 bytes per beat
//   * a burst never crosses a 4 KB boundary (an AXI rule)
//   * one burst in flight at a time (simple, and plenty for this workload)
//   * read and write channels are used by different commands, never together
//
// A DMEM row is N x 16 bits = 2N bytes = BPR beats (N = 8: 16 bytes, 2 beats).
// The first beat of a row holds its lowest lanes (little-endian, like the ARM).
// Requirements (checked by the Control Unit before a command is sent):
//   DDR address 16-byte aligned, length a whole number of rows. N >= 4.
//
// Error: any SLVERR / DECERR response pulses err (-> ERR_CODE 5, DMA_ERROR).
// =============================================================================
`timescale 1ns/1ps

module simd_dma #(
  parameter int N        = 8,
  parameter int W        = 16,
  parameter int DMEM_AW  = 14,
  parameter int ID_WIDTH = 1,
  parameter int MAX_BURST = 16,                   // beats
  localparam int LB      = $clog2(N),
  localparam int RW      = DMEM_AW - LB,          // DMEM row address width
  localparam int ROWB    = N * W,                 // row width in bits
  localparam int BPR     = ROWB / 64              // beats per row
)(
  input  logic                clk,
  input  logic                rstn,

  // ------------------------------------------------ commands from the core
  input  logic                cmd_valid,
  output logic                cmd_ready,
  input  logic                cmd_wr,             // 0: DDR -> DMEM, 1: DMEM -> DDR
  input  logic [31:0]         cmd_ddr,
  input  logic [RW-1:0]       cmd_row,
  input  logic [RW:0]         cmd_rows,
  output logic                done_rd,
  output logic                done_wr,
  output logic                err,

  // ---------------------------------------------------- DMEM port B
  output logic                dmem_en,
  output logic                dmem_we,
  output logic [RW-1:0]       dmem_row,
  output logic [ROWB-1:0]     dmem_wdata,
  input  logic [ROWB-1:0]     dmem_rdata,

  // ------------------------------------------------------ AXI4 master
  output logic [ID_WIDTH-1:0] m_axi_awid,
  output logic [31:0]         m_axi_awaddr,
  output logic [7:0]          m_axi_awlen,
  output logic [2:0]          m_axi_awsize,
  output logic [1:0]          m_axi_awburst,
  output logic                m_axi_awlock,
  output logic [3:0]          m_axi_awcache,
  output logic [2:0]          m_axi_awprot,
  output logic                m_axi_awvalid,
  input  logic                m_axi_awready,
  output logic [63:0]         m_axi_wdata,
  output logic [7:0]          m_axi_wstrb,
  output logic                m_axi_wlast,
  output logic                m_axi_wvalid,
  input  logic                m_axi_wready,
  input  logic [ID_WIDTH-1:0] m_axi_bid,
  input  logic [1:0]          m_axi_bresp,
  input  logic                m_axi_bvalid,
  output logic                m_axi_bready,
  output logic [ID_WIDTH-1:0] m_axi_arid,
  output logic [31:0]         m_axi_araddr,
  output logic [7:0]          m_axi_arlen,
  output logic [2:0]          m_axi_arsize,
  output logic [1:0]          m_axi_arburst,
  output logic                m_axi_arlock,
  output logic [3:0]          m_axi_arcache,
  output logic [2:0]          m_axi_arprot,
  output logic                m_axi_arvalid,
  input  logic                m_axi_arready,
  input  logic [ID_WIDTH-1:0] m_axi_rid,
  input  logic [63:0]         m_axi_rdata,
  input  logic [1:0]          m_axi_rresp,
  input  logic                m_axi_rlast,
  input  logic                m_axi_rvalid,
  output logic                m_axi_rready
);

  // fixed AXI fields
  assign m_axi_awid = '0;  assign m_axi_awsize = 3'd3;  assign m_axi_awburst = 2'b01;
  assign m_axi_awlock = 1'b0; assign m_axi_awcache = 4'b0011; assign m_axi_awprot = 3'b000;
  assign m_axi_arid = '0;  assign m_axi_arsize = 3'd3;  assign m_axi_arburst = 2'b01;
  assign m_axi_arlock = 1'b0; assign m_axi_arcache = 4'b0011; assign m_axi_arprot = 3'b000;
  assign m_axi_wstrb = 8'hFF;

  // ===========================================================================
  // Command queue (4 entries)
  // ===========================================================================
  localparam int QW = 1 + 32 + RW + RW + 1;
  logic [QW-1:0] q [0:3];
  logic [1:0]    q_wp, q_rp;
  logic [2:0]    q_n;
  logic          q_pop;

  assign cmd_ready = (q_n != 3'd4);

  always_ff @(posedge clk) begin
    if (!rstn) begin
      q_wp <= '0; q_rp <= '0; q_n <= '0;
    end else begin
      if (cmd_valid && cmd_ready) begin
        q[q_wp] <= {cmd_wr, cmd_ddr, cmd_row, cmd_rows};
        q_wp    <= q_wp + 1'b1;
      end
      if (q_pop) q_rp <= q_rp + 1'b1;
      q_n <= q_n + 3'(cmd_valid && cmd_ready) - 3'(q_pop);
    end
  end

  wire          h_wr   = q[q_rp][QW-1];
  wire [31:0]   h_ddr  = q[q_rp][QW-2 -: 32];
  wire [RW-1:0] h_row  = q[q_rp][RW+RW : RW+1];
  wire [RW:0]   h_rows = q[q_rp][RW:0];

  // ===========================================================================
  // Engine
  // ===========================================================================
  typedef enum logic [3:0] {
    E_IDLE, E_START, E_AR, E_R, E_AW, E_WRD, E_WDAT, E_W, E_B, E_DONE
  } est_t;
  est_t st;

  logic          wr;                  // current direction
  logic [31:0]   addr;                // next DDR byte address
  logic [31:0]   beats_left;          // beats still to transfer (whole command)
  logic [8:0]    blen;                // beats in the current burst
  logic [8:0]    bcnt;                // beats done in the current burst
  logic [RW-1:0] row;                 // next DMEM row
  logic [ROWB-1:0] rowbuf;            // row being assembled / sent
  logic [$clog2(BPR+1)-1:0] bpos;     // beat position inside the row
  logic          bad;

  // beats in the next burst: limited by MAX_BURST, the 4 KB boundary, and what is left
  wire [9:0]  to_4k   = 10'((13'd4096 - {1'b0, addr[11:0]}) >> 3);
  wire [31:0] lim1    = (beats_left < MAX_BURST) ? beats_left : MAX_BURST;
  wire [8:0]  next_bl = (lim1 < to_4k) ? lim1[8:0] : to_4k[8:0];

  assign q_pop = (st == E_DONE);

  always_ff @(posedge clk) begin
    if (!rstn) begin
      st <= E_IDLE;
      m_axi_arvalid <= 0; m_axi_awvalid <= 0; m_axi_wvalid <= 0;
      m_axi_rready <= 0;  m_axi_bready <= 0;  m_axi_wlast <= 0;
      dmem_en <= 0; dmem_we <= 0;
      done_rd <= 0; done_wr <= 0; err <= 0; bad <= 0;
    end else begin
      dmem_en <= 0; dmem_we <= 0;
      done_rd <= 0; done_wr <= 0; err <= 0;

      unique case (st)
        E_IDLE: if (q_n != 0) begin
          wr         <= h_wr;
          addr       <= h_ddr;
          row        <= h_row;
          beats_left <= 32'(h_rows) * BPR;
          bad        <= 1'b0;
          st         <= E_START;
        end

        // choose the next burst, or finish
        E_START: begin
          if (beats_left == 0) st <= E_DONE;
          else begin
            blen <= next_bl;
            bcnt <= '0;
            bpos <= '0;
            if (!wr) begin
              m_axi_araddr  <= addr;
              m_axi_arlen   <= 8'(next_bl - 1);
              m_axi_arvalid <= 1'b1;
              st <= E_AR;
            end else begin
              m_axi_awaddr  <= addr;
              m_axi_awlen   <= 8'(next_bl - 1);
              m_axi_awvalid <= 1'b1;
              st <= E_AW;
            end
          end
        end

        // ---------------------------------------------------------- read
        E_AR: if (m_axi_arready) begin
          m_axi_arvalid <= 1'b0;
          m_axi_rready  <= 1'b1;
          st <= E_R;
        end

        E_R: if (m_axi_rvalid) begin
          // place this beat in the row buffer; write the row when complete
          rowbuf[int'(bpos)*64 +: 64] <= m_axi_rdata;
          if (m_axi_rresp != 2'b00) bad <= 1'b1;
          if (bpos == BPR - 1) begin
            dmem_en    <= 1'b1;
            dmem_we    <= 1'b1;
            dmem_row   <= row;
            for (int k = 0; k < BPR; k++)
              dmem_wdata[k*64 +: 64] <= (k == BPR - 1) ? m_axi_rdata : rowbuf[k*64 +: 64];
            row  <= row + 1'b1;
            bpos <= '0;
          end else begin
            bpos <= bpos + 1'b1;
          end
          bcnt <= bcnt + 1'b1;
          if (bcnt == blen - 1) begin           // last beat of this burst
            m_axi_rready <= 1'b0;
            addr         <= addr + {blen, 3'b000};
            beats_left   <= beats_left - blen;
            st           <= E_START;
          end
        end

        // --------------------------------------------------------- write
        E_AW: if (m_axi_awready) begin
          m_axi_awvalid <= 1'b0;
          st <= E_WRD;
        end

        // read the next row from DMEM (data arrives next clock)
        E_WRD: begin
          dmem_en  <= 1'b1;
          dmem_row <= row;
          row      <= row + 1'b1;
          st       <= E_WDAT;
        end

        E_WDAT: st <= E_W;                     // block RAM read latency

        E_W: begin
          if (!m_axi_wvalid) begin             // present the next beat
            if (bpos == 0) rowbuf <= dmem_rdata;
            m_axi_wdata  <= (bpos == 0) ? dmem_rdata[63:0] : rowbuf[int'(bpos)*64 +: 64];
            m_axi_wlast  <= (bcnt == blen - 1);
            m_axi_wvalid <= 1'b1;
          end else if (m_axi_wready) begin     // beat accepted
            m_axi_wvalid <= 1'b0;
            bcnt <= bcnt + 1'b1;
            if (bcnt == blen - 1) begin
              m_axi_bready <= 1'b1;
              bpos <= (bpos == BPR - 1) ? '0 : bpos + 1'b1;
              st   <= E_B;
            end else if (bpos == BPR - 1) begin
              bpos <= '0;
              st   <= E_WRD;                   // next row
            end else begin
              bpos <= bpos + 1'b1;
            end
          end
        end

        E_B: if (m_axi_bvalid) begin
          m_axi_bready <= 1'b0;
          if (m_axi_bresp != 2'b00) bad <= 1'b1;
          addr       <= addr + {blen, 3'b000};
          beats_left <= beats_left - blen;
          st         <= E_START;
        end

        E_DONE: begin
          if (wr) done_wr <= 1'b1; else done_rd <= 1'b1;
          err <= bad;
          st  <= E_IDLE;
        end

        default: st <= E_IDLE;
      endcase
    end
  end

endmodule
