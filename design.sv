`timescale 1ns / 1ps

// Behavioural model of a CY7C1380D-style 100 MHz synchronous burst SRAM.
// Timing values come from the 167 MHz speed grade of the CY7C1380D datasheet
// (tCO 3.4 ns max, tDOH 1.3 ns min, setup 1.5 ns, hold 0.5 ns). The testbench
// clocks it at 100 MHz, which is slower than the grade's maximum.
module cy7c1380d_sram #(
  parameter int  ADDR_W = 10,         // 10-bit -> 1024 words (0x000 - 0x3FF)
  parameter int  DATA_W = 32,         // 32-bit (4 bytes)
  parameter real T_CDV  = 3.4,        // Clock-to-output valid, tCO max (ns)
  parameter real T_DOH  = 1.3,        // Output hold after clock, tDOH min (ns)
  parameter real T_SU   = 1.5,        // Input setup time (ns)
  parameter real T_H    = 0.5         // Input hold time (ns)
)(
  input  logic                  CLK,
  input  logic                  ZZ,       // Tie 0 for normal mode
  input  logic                  CE1_n,
  input  logic                  CE2,
  input  logic                  CE3_n,
  input  logic [ADDR_W-1:0]     ADDR,
  input  logic                  ADSP_n,
  input  logic                  ADSC_n,
  input  logic                  ADV_n,
  input  logic                  MODE,     // 0 = Linear burst, 1 = Interleaved
  input  logic                  GW_n,
  input  logic                  BWE_n,
  input  logic [(DATA_W/8)-1:0] BW_n,
  input  logic                  OE_n,
  inout  tri   [DATA_W-1:0]     DQ
);

  // ------------------------------------------------------------------
  // Memory array (uninitialised -> 'x in 4-state logic)
  // ------------------------------------------------------------------
  logic [DATA_W-1:0] mem [0:(1<<ADDR_W)-1];

  // ------------------------------------------------------------------
  // Internal state
  // ------------------------------------------------------------------
  logic [ADDR_W-1:0]     addr_reg;
  logic [ADDR_W-1:0]     start_addr;
  logic [ADDR_W-1:0]     cur_addr;
  logic [1:0]            burst_cnt;
  logic                  chip_selected;
  logic                  rd_stage1;
  logic                  read_active;
  logic                  wr_active;
  logic [DATA_W-1:0]     pipe_data;
  logic [DATA_W-1:0]     q_out;
  logic                  drive_en;

  logic [(DATA_W/8)-1:0] byte_we;
  logic                  sel, adsp_valid, load, do_wr;
  logic                  ctrl_setup_viol, dq_setup_viol;
  logic [DATA_W-1:0]     wr_word;

  // Last write info (so a late DQ hold violation can corrupt that write)
  logic                  last_wr_en;
  logic [ADDR_W-1:0]     last_wr_addr;

  // Timing tracking
  realtime last_ctrl_change = -100.0;
  realtime last_dq_change   = -100.0;
  realtime last_clk_edge    = -100.0;
  bit      ctrl_viol_flag   = 0;
  bit      dq_viol_flag     = 0;

  initial begin
    $timeformat(-9, 3, " ns", 10);
    chip_selected = 1'b0;
    rd_stage1     = 1'b0;
    read_active   = 1'b0;
    wr_active     = 1'b0;
    last_wr_en    = 1'b0;
    pipe_data     = 'x;
    q_out         = 'x;
    addr_reg      = 'x;
    start_addr    = 'x;
    burst_cnt     = 2'd0;
  end

  // ------------------------------------------------------------------
  // Burst address function (2-bit wraparound counter on A[1:0])
  // ------------------------------------------------------------------
  function automatic logic [ADDR_W-1:0] burst_addr(
      input logic [ADDR_W-1:0] start,
      input logic [1:0]        cnt,
      input logic              mode);        // 0 = linear, 1 = interleaved
    logic [1:0] low;
    low = mode ? (start[1:0] ^ cnt) : (start[1:0] + cnt);
    burst_addr = {start[ADDR_W-1:2], low};
  endfunction

  // ------------------------------------------------------------------
  // Hold-time checkers (input changes shortly AFTER the clock edge)
  // ------------------------------------------------------------------
  always @(ADDR or CE1_n or CE2 or CE3_n or ADSP_n or ADSC_n or ADV_n or
           GW_n or BWE_n or BW_n) begin
    last_ctrl_change = $realtime;
    if (($realtime - last_clk_edge) > 0.0 && ($realtime - last_clk_edge) < T_H) begin
      ctrl_viol_flag = 1;
      $display("[%0.3f ns] [TIMING_VIOLATION] Hold violation on control/address inputs", $realtime);
      // Registered address/read may be corrupt -> propagate X
      addr_reg   = 'x;
      start_addr = 'x;
      pipe_data  = 'x;
    end
  end

  always @(DQ) begin
    if (!drive_en) begin                 // only external changes
      last_dq_change = $realtime;
      if (($realtime - last_clk_edge) > 0.0 && ($realtime - last_clk_edge) < T_H) begin
        dq_viol_flag = 1;
        $display("[%0.3f ns] [TIMING_VIOLATION] Hold violation on DQ write data", $realtime);
        if (last_wr_en) mem[last_wr_addr] = 'x;   // corrupt the write just made
      end
    end
  end

  // ------------------------------------------------------------------
  // Tri-state output driver (auto-tri-stated on sleep or write cycles)
  // ------------------------------------------------------------------
  assign drive_en = (!ZZ) && read_active && (!wr_active) && (!OE_n);
  assign DQ       = drive_en ? q_out : 'z;

  // ------------------------------------------------------------------
  // Clocked synchronous logic
  // ------------------------------------------------------------------
  always @(posedge CLK) begin
    last_clk_edge = $realtime;

    // --- Setup checks ---
    ctrl_setup_viol = ($realtime - last_ctrl_change) < T_SU;
    dq_setup_viol   = ($realtime - last_dq_change)   < T_SU;
    if (ctrl_setup_viol) begin
      ctrl_viol_flag = 1;
      $display("[%0.3f ns] [TIMING_VIOLATION] Setup violation on control/address inputs", $realtime);
    end
    if (dq_setup_viol) begin
      dq_viol_flag = 1;
      $display("[%0.3f ns] [TIMING_VIOLATION] Setup violation on DQ write data", $realtime);
    end

    // --- Sleep mode override (ZZ = 1 deselects and drops pending accesses) ---
    if (ZZ) begin
      chip_selected <= 1'b0;
      rd_stage1     <= 1'b0;
      read_active   <= 1'b0;
      wr_active     <= 1'b0;
      last_wr_en     = 1'b0;
      q_out         <= 'x;
    end else begin
      // --- Chip select / address load / burst advance ---
      // ADSP is ignored if CE1 is HIGH (datasheet truth table)
      sel        = !CE1_n && CE2 && !CE3_n;
      adsp_valid = !ADSP_n && !CE1_n;
      load       = adsp_valid || !ADSC_n;    // ADSP has priority over ADSC

      if (load) begin
        chip_selected <= sel;
        start_addr    <= ctrl_setup_viol ? 'x : ADDR;
        burst_cnt     <= 2'd0;
        cur_addr       = ctrl_setup_viol ? 'x : ADDR;
      end else if (!ADV_n && chip_selected) begin
        burst_cnt <= burst_cnt + 2'd1;
        cur_addr   = burst_addr(start_addr, burst_cnt + 2'd1, MODE);
      end else begin
        cur_addr   = addr_reg;               // burst suspended / deselected
      end
      addr_reg <= cur_addr;

      // --- Write (first valid ADSP cycle ignores write enables) ---
      byte_we = '0;
      if (!GW_n)       byte_we = '1;
      else if (!BWE_n) byte_we = ~BW_n;
      do_wr = (|byte_we) && !adsp_valid && (load ? sel : chip_selected);

      last_wr_en   = do_wr;
      last_wr_addr = cur_addr;
      wr_active   <= do_wr;
      if (do_wr) begin
        wr_word = mem[cur_addr];
        for (int i = 0; i < DATA_W/8; i++)
          if (byte_we[i])
            wr_word[i*8 +: 8] = dq_setup_viol ? 8'hxx : DQ[i*8 +: 8];
        mem[cur_addr] = wr_word;
      end

      // --- Read pipeline (data appears one clock after address) ---
      rd_stage1   <= (load ? sel : chip_selected) && !do_wr;
      read_active <= rd_stage1 && !do_wr;    // a write cancels read data that would appear now
      pipe_data   <= mem[cur_addr];          // X address -> X data

      // --- Output timing: old data holds for tDOH, unknown until tCO, then valid ---
      q_out <= #(T_DOH) 'x;
      q_out <= #(T_CDV) pipe_data;
    end
  end

  // ------------------------------------------------------------------
  // Bus contention monitor
  // (^v === 1'bx is true when any bit of v is X or Z)
  // ------------------------------------------------------------------
  always @(DQ or drive_en or q_out) begin
    if (drive_en && ((^q_out) !== 1'bx) && ((^DQ) === 1'bx))
      $display("[%0.3f ns] [CONTENTION] SRAM driving %h but DQ resolved to %h",
               $realtime, q_out, DQ);
  end

endmodule