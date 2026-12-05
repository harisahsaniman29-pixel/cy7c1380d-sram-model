`timescale 1ns / 1ps

// Testbench for cy7c1380d_sram.
// Written to avoid classes / randomize() / array task-arguments so it also runs
// on Icarus Verilog (-g2012). Constraints are applied by hand with $urandom.
module tb_cy7c1380d;

  localparam int  ADDR_W = 10;
  localparam int  DATA_W = 32;
  localparam real PERIOD = 10.0;       // 100 MHz
  localparam int  N_INJ   = 15;        // repeats of each timing-violation injection
  localparam bit  VERBOSE = 1;         // 1 = print every WRITE / READ PASS line (needed by parse_log.py)

  // DUT signals
  logic                  CLK;
  logic                  ZZ, CE1_n, CE2, CE3_n;
  logic [ADDR_W-1:0]     ADDR;
  logic                  ADSP_n, ADSC_n, ADV_n, MODE;
  logic                  GW_n, BWE_n, OE_n;
  logic [DATA_W/8-1:0]   BW_n;
  tri   [DATA_W-1:0]     DQ;

  // Testbench DQ driver
  logic [DATA_W-1:0]     dq_drv;
  logic                  dq_en;
  assign DQ = dq_en ? dq_drv : 'z;

  cy7c1380d_sram #(.ADDR_W(ADDR_W), .DATA_W(DATA_W),
                   .T_CDV(3.4), .T_DOH(1.3), .T_SU(1.5), .T_H(0.5)) dut (
    .CLK(CLK), .ZZ(ZZ), .CE1_n(CE1_n), .CE2(CE2), .CE3_n(CE3_n),
    .ADDR(ADDR), .ADSP_n(ADSP_n), .ADSC_n(ADSC_n), .ADV_n(ADV_n),
    .MODE(MODE), .GW_n(GW_n), .BWE_n(BWE_n), .BW_n(BW_n),
    .OE_n(OE_n), .DQ(DQ));

  // Clock + waveform dump (for EPWave)
  initial CLK = 1'b0;
  always #(PERIOD/2.0) CLK = ~CLK;

  initial begin
    $dumpfile("dump.vcd");
    $dumpvars(0, tb_cy7c1380d);
  end

  // Watchdog
  initial begin
    #2000000;
    $display("[TB] RESULT FAIL (watchdog timeout)");
    $finish;
  end

  // ----------------------------------------------------------------
  // Helpers
  // ----------------------------------------------------------------
  function automatic int rnd(input int lo, input int hi);
    rnd = lo + ($urandom % (hi - lo + 1));
  endfunction

  // Burst data / byte-enables for the next do_write call
  logic [DATA_W-1:0]     wr_d  [0:3];
  logic [DATA_W/8-1:0]   wr_bw [0:3];
  bit                    wr_oe_low = 0;   // 1 = keep OE low during writes

  // ----------------------------------------------------------------
  // Reference model + scoreboard
  // ----------------------------------------------------------------
  logic [DATA_W-1:0] exp_mem [0:(1<<ADDR_W)-1];   // 'x until written

  int checks = 0, errors = 0;
  int n_writes = 0, n_reads = 0;
  int inj_setup_ctrl = 0, inj_setup_dq = 0, inj_hold_ctrl = 0, inj_hold_dq = 0, inj_contention = 0;

  // Burst order for A[1:0], taken from the datasheet tables
  // (packed {beat3, beat2, beat1, beat0})
  function automatic logic [1:0] seq_lo(input logic [1:0] s, input int beat, input logic mode);
    logic [7:0] row;
    logic [7:0] sh;
    case ({mode, s})
      3'b0_00: row = 8'b11_10_01_00;   // linear
      3'b0_01: row = 8'b00_11_10_01;
      3'b0_10: row = 8'b01_00_11_10;
      3'b0_11: row = 8'b10_01_00_11;
      3'b1_00: row = 8'b11_10_01_00;   // interleaved
      3'b1_01: row = 8'b10_11_00_01;
      3'b1_10: row = 8'b01_00_11_10;
      default: row = 8'b00_01_10_11;   // 3'b1_11
    endcase
    sh = row >> (beat * 2);
    seq_lo = sh[1:0];
  endfunction

  function automatic logic [ADDR_W-1:0] exp_addr(input logic [ADDR_W-1:0] a,
                                                  input int beat, input logic mode);
    logic [1:0] lo;
    lo = seq_lo(a[1:0], beat, mode);
    exp_addr = {a[ADDR_W-1:2], lo};
  endfunction

  task automatic exp_write_byte(input logic [ADDR_W-1:0] a, input int b,
                                input logic [DATA_W-1:0] d);
    logic [DATA_W-1:0] tmp;
    tmp = exp_mem[a];
    tmp[b*8 +: 8] = d[b*8 +: 8];
    exp_mem[a] = tmp;
  endtask

  // Read command handed from driver to checker (set at negedge, sampled at posedge)
  bit                rd_cmd_v = 0;
  logic [DATA_W-1:0] rd_cmd_exp;
  logic [ADDR_W-1:0] rd_cmd_addr;
  int                rd_cmd_beat;

  bit                pend_v = 0, chk_v = 0;
  logic [DATA_W-1:0] pend_exp, chk_exp;
  logic [ADDR_W-1:0] pend_addr, chk_addr;
  int                pend_beat, chk_beat;

  // Read issued at edge N -> data valid tCO after edge N+1 -> sample at N+1 + 8 ns
  always @(posedge CLK) begin
    chk_v = pend_v;  chk_exp = pend_exp;  chk_addr = pend_addr;  chk_beat = pend_beat;
    pend_v = rd_cmd_v; pend_exp = rd_cmd_exp; pend_addr = rd_cmd_addr; pend_beat = rd_cmd_beat;
    if (chk_v) begin
      #8.0;
      checks++;
      if (DQ !== chk_exp) begin
        errors++;
        $display("[TB] READ FAIL addr=0x%03h beat=%0d got=0x%08h exp=0x%08h",
                 chk_addr, chk_beat, DQ, chk_exp);
      end else if (VERBOSE)
        $display("[TB] READ PASS addr=0x%03h beat=%0d got=0x%08h",
                 chk_addr, chk_beat, DQ);
    end
  end

  // Direct check that DQ is high-impedance right now
  task automatic check_dq_z(input [8*24-1:0] name);
    checks++;
    if (DQ !== 32'bz) begin
      errors++;
      $display("[TB] CHECK FAIL %0s DQ=0x%08h (expected Z)", name, DQ);
    end else
      $display("[TB] CHECK PASS %0s", name);
  endtask

  // ----------------------------------------------------------------
  // Driver tasks (every cycle starts at a negedge: 5 ns setup / 5 ns hold margin)
  // ----------------------------------------------------------------
  task automatic set_ce();
    CE1_n = 0; CE2 = 1; CE3_n = 0;
  endtask

  task automatic idle_core(input int n, input bit keep_oe_low);
    repeat (n) begin
      @(negedge CLK);
      ADSP_n = 1; ADSC_n = 1; ADV_n = 1;
      GW_n = 1; BWE_n = 1; BW_n = '1;
      dq_en = 0; rd_cmd_v = 0;
      if (!keep_oe_low) OE_n = 1;
    end
  endtask

  task automatic idle(input int n);
    idle_core(n, 0);
  endtask

  task automatic idle_oe_low(input int n);
    idle_core(n, 1);
  endtask

  // 4-beat burst write using wr_d / wr_bw (first beat loads address via ADSC,
  // the rest advance with ADV)
  task automatic do_write(input logic [ADDR_W-1:0] addr,
                          input logic              mode,
                          input logic              use_gw);
    logic [ADDR_W-1:0]   ea;
    logic [DATA_W/8-1:0] bw;
    for (int c = 0; c < 4; c++) begin
      @(negedge CLK);
      set_ce();
      MODE = mode; OE_n = !wr_oe_low; rd_cmd_v = 0;
      ADSP_n = 1;
      ADSC_n = (c != 0);
      ADV_n  = (c == 0);
      ADDR   = (c == 0) ? addr : $urandom;        // ADDR must be ignored mid-burst
      dq_en  = 1; dq_drv = wr_d[c];
      bw = wr_bw[c];
      if (use_gw) begin GW_n = 0; BWE_n = 1; BW_n = '1;  end
      else        begin GW_n = 1; BWE_n = 0; BW_n = bw;  end

      ea = exp_addr(addr, c, mode);
      for (int b = 0; b < DATA_W/8; b++)
        if (use_gw || !bw[b]) exp_write_byte(ea, b, wr_d[c]);
      n_writes++;
      if (VERBOSE)
        $display("[TB] WRITE addr=0x%03h beat=%0d data=0x%08h gw=%0d bw_n=%b mode=%0d",
                 ea, c, wr_d[c], use_gw, bw, mode);
    end
    idle(1);
  endtask

  // 4-beat burst read with scoreboard expectations
  task automatic do_read(input logic [ADDR_W-1:0] addr,
                         input logic              mode,
                         input logic              use_adsp);
    logic [ADDR_W-1:0] ea;
    for (int c = 0; c < 4; c++) begin
      @(negedge CLK);
      set_ce();
      MODE = mode; OE_n = 0; dq_en = 0;
      GW_n = 1; BWE_n = 1; BW_n = '1;
      ADSP_n = (c == 0) ? !use_adsp : 1'b1;
      ADSC_n = (c == 0) ?  use_adsp : 1'b1;
      ADV_n  = (c == 0);
      ADDR   = (c == 0) ? addr : $urandom;
      ea = exp_addr(addr, c, mode);
      rd_cmd_v = 1; rd_cmd_exp = exp_mem[ea]; rd_cmd_addr = ea; rd_cmd_beat = c;
      n_reads++;
    end
    idle_oe_low(2);   // keep OE low so the last beat is still driven when sampled
  endtask

  // Read burst where beat 1 has CE1 high and ADSP low: ADSP must be ignored,
  // so the burst continues and no new address is loaded.
  task automatic do_read_ce1_glitch(input logic [ADDR_W-1:0] addr, input logic mode);
    logic [ADDR_W-1:0] ea;
    for (int c = 0; c < 4; c++) begin
      @(negedge CLK);
      set_ce();
      MODE = mode; OE_n = 0; dq_en = 0;
      GW_n = 1; BWE_n = 1; BW_n = '1;
      ADSP_n = 1;
      ADSC_n = (c != 0);
      ADV_n  = (c == 0);
      ADDR   = (c == 0) ? addr : $urandom;
      if (c == 1) begin CE1_n = 1; ADSP_n = 0; end
      ea = exp_addr(addr, c, mode);
      rd_cmd_v = 1; rd_cmd_exp = exp_mem[ea]; rd_cmd_addr = ea; rd_cmd_beat = c;
      n_reads++;
    end
    idle_oe_low(2);
  endtask

  // ----------------------------------------------------------------
  // Violation injection tasks
  // ----------------------------------------------------------------
  // DQ changes 1 ns before the edge (< 1.5 ns setup) -> word stored as X
  task automatic inj_dq_setup(input logic [ADDR_W-1:0] addr, input logic [DATA_W-1:0] d);
    @(negedge CLK);
    set_ce(); MODE = 0; OE_n = 1; rd_cmd_v = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = addr;
    GW_n = 0; BWE_n = 1; BW_n = '1;
    dq_en = 1; dq_drv = ~d;
    #4.0;
    dq_drv = d;
    exp_mem[addr] = 'x;
    inj_setup_dq++;
    $display("[TB] INJECT SETUP_DQ addr=0x%03h", addr);
    idle(1);
  endtask

  // ADDR changes 1 ns before the edge -> address captured as X -> read data X
  task automatic inj_ctrl_setup(input logic [ADDR_W-1:0] addr);
    @(negedge CLK);
    set_ce(); MODE = 0; OE_n = 0; dq_en = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1;
    GW_n = 1; BWE_n = 1; BW_n = '1;
    ADDR = ~addr;
    rd_cmd_v = 1; rd_cmd_exp = 'x; rd_cmd_addr = addr; rd_cmd_beat = 0;
    #4.0;
    ADDR = addr;
    inj_setup_ctrl++;
    $display("[TB] INJECT SETUP_CTRL addr=0x%03h", addr);
    idle_oe_low(2);
  endtask

  // ADDR changes 0.2 ns after the edge (< 0.5 ns hold) -> read data X
  task automatic inj_ctrl_hold(input logic [ADDR_W-1:0] addr);
    @(negedge CLK);
    set_ce(); MODE = 0; OE_n = 0; dq_en = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1;
    GW_n = 1; BWE_n = 1; BW_n = '1;
    ADDR = addr;
    rd_cmd_v = 1; rd_cmd_exp = 'x; rd_cmd_addr = addr; rd_cmd_beat = 0;
    @(posedge CLK);
    #0.2;
    ADDR = ~addr;
    inj_hold_ctrl++;
    $display("[TB] INJECT HOLD_CTRL addr=0x%03h", addr);
    idle_oe_low(2);
  endtask

  // DQ changes 0.2 ns after the edge -> the write just made is corrupted to X
  task automatic inj_dq_hold(input logic [ADDR_W-1:0] addr, input logic [DATA_W-1:0] d);
    @(negedge CLK);
    set_ce(); MODE = 0; OE_n = 1; rd_cmd_v = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = addr;
    GW_n = 0; BWE_n = 1; BW_n = '1;
    dq_en = 1; dq_drv = d;
    @(posedge CLK);
    #0.2;
    dq_drv = ~d;
    exp_mem[addr] = 'x;
    inj_hold_dq++;
    $display("[TB] INJECT HOLD_DQ addr=0x%03h", addr);
    idle(1);
  endtask

  // Testbench drives DQ while the SRAM is also driving it
  task automatic inj_contention_test();
    for (int i = 0; i < 4; i++) begin wr_d[i] = '0; wr_bw[i] = '0; end
    do_write(10'h100, 0, 1);
    do_read (10'h100, 0, 0);          // SRAM keeps driving the held word (0)
    @(negedge CLK);
    dq_en = 1; dq_drv = '1;           // fight it with all ones
    inj_contention++;
    $display("[TB] INJECT CONTENTION");
    repeat (2) @(negedge CLK);
    dq_en = 0;
  endtask

  // ----------------------------------------------------------------
  // Datasheet-behaviour tests
  // ----------------------------------------------------------------
  // ADSP with CE1 high must be ignored: the burst continues
  task test_adsp_ce1_high();
    for (int i = 0; i < 4; i++) begin wr_d[i] = 32'hC1E10000 + i; wr_bw[i] = '0; end
    do_write(10'h070, 0, 1);
    do_read_ce1_glitch(10'h070, 0);
  endtask

  // Read launched, then a write in the very next cycle with OE still low:
  // the SRAM must tri-state at the write and must not fight the testbench.
  task test_write_after_read_oe_low();
    for (int i = 0; i < 4; i++) begin wr_d[i] = 32'hA0A00000 + i; wr_bw[i] = '0; end
    do_write(10'h080, 0, 1);
    @(negedge CLK);                             // deselect (CE1 high + ADSC low) so the SRAM stops driving
    CE1_n = 1; CE2 = 1; CE3_n = 0; MODE = 0; OE_n = 1; rd_cmd_v = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = 10'h080;
    GW_n = 1; BWE_n = 1; BW_n = '1; dq_en = 0;
    idle(4);                                    // let the read pipeline drain
    $display("[TB] EXPECT_NO_CONTENTION BEGIN");
    @(negedge CLK);                             // cycle A: read launch, OE low
    set_ce(); MODE = 0; OE_n = 0; dq_en = 0; rd_cmd_v = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = 10'h080;
    GW_n = 1; BWE_n = 1; BW_n = '1;
    @(negedge CLK);                             // cycle B: write launch, OE still low
    set_ce(); MODE = 0; OE_n = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = 10'h090;
    GW_n = 0; BWE_n = 1; BW_n = '1;
    dq_en = 1; dq_drv = 32'h5A5A1234;
    exp_mem[10'h090] = 32'h5A5A1234;
    n_writes++;
    $display("[TB] WRITE addr=0x090 beat=0 data=0x5A5A1234 gw=1 bw_n=0000 mode=0");
    idle(3);
    $display("[TB] EXPECT_NO_CONTENTION END");
    do_read(10'h090, 0, 0);                     // the write must have landed
  endtask

  // ZZ: DQ goes Z immediately, array contents survive, a burst-advance
  // without a fresh address load must not produce data.
  task test_zz();
    for (int i = 0; i < 4; i++) begin wr_d[i] = 32'h22000000 + i; wr_bw[i] = '0; end
    do_write(10'h0A0, 0, 1);
    idle(3);
    @(negedge CLK);                             // read launch, OE low
    set_ce(); MODE = 0; OE_n = 0; dq_en = 0; rd_cmd_v = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = 10'h0A0;
    GW_n = 1; BWE_n = 1; BW_n = '1;
    @(negedge CLK);                             // enter sleep before the data would appear
    ZZ = 1;
    ADSP_n = 1; ADSC_n = 1; ADV_n = 1;
    @(posedge CLK); #8.0;
    check_dq_z("zz_dq_tristate");
    repeat (3) @(negedge CLK);
    ZZ = 0;                                     // wake up
    @(negedge CLK);                             // burst advance with no address load
    set_ce(); OE_n = 0; ADV_n = 0; ADSC_n = 1; ADSP_n = 1;
    @(posedge CLK); @(posedge CLK); #8.0;
    check_dq_z("zz_no_data_without_load");
    idle(2);
    do_read(10'h0A0, 0, 0);                     // contents preserved
  endtask

  // ----------------------------------------------------------------
  // Main test sequence
  // ----------------------------------------------------------------
  initial begin : main
    int           r, c, k;
    logic [ADDR_W-1:0] a;
    logic         m, is_wr, use_gw, use_adsp;

    // Reset values
    ZZ = 0; CE1_n = 1; CE2 = 0; CE3_n = 1;
    ADSP_n = 1; ADSC_n = 1; ADV_n = 1; MODE = 0;
    GW_n = 1; BWE_n = 1; BW_n = '1; OE_n = 1;
    ADDR = '0; dq_en = 0; dq_drv = '0;
    idle(3);

    // 1) Corner / boundary addresses, both burst modes
    $display("[TB] PHASE corner_addresses");
    for (int mm = 0; mm < 2; mm++)
      for (k = 0; k < 8; k++) begin
        a = (k < 4) ? k : (10'h3FC + (k - 4));
        for (c = 0; c < 4; c++) begin wr_d[c] = $urandom; wr_bw[c] = '0; end
        do_write(a, mm[0], 1'b1);
        do_read (a, mm[0], 1'b0);
      end

    // 2) Uninitialised memory must read back X
    $display("[TB] PHASE uninitialised_read");
    do_read(10'h200, 0, 0);

    // 3) ADSP cycle must ignore write enables
    $display("[TB] PHASE adsp_write_ignored");
    for (c = 0; c < 4; c++) begin wr_d[c] = 32'hAAAA0000 + c; wr_bw[c] = '0; end
    do_write(10'h010, 0, 1);
    @(negedge CLK);
    set_ce(); MODE = 0; OE_n = 1; rd_cmd_v = 0;
    ADSP_n = 0; ADSC_n = 1; ADV_n = 1; ADDR = 10'h010;
    GW_n = 0; BWE_n = 1; BW_n = '1;
    dq_en = 1; dq_drv = 32'hDEADBEEF;
    idle(1);
    do_read(10'h010, 0, 0);           // expect original AAAA000x data

    // 4) Deselected chip must ignore writes
    $display("[TB] PHASE deselected_write_ignored");
    @(negedge CLK);
    CE1_n = 1; CE2 = 1; CE3_n = 0; MODE = 0; OE_n = 1; rd_cmd_v = 0;
    ADSP_n = 1; ADSC_n = 0; ADV_n = 1; ADDR = 10'h010;
    GW_n = 0; BWE_n = 1; BW_n = '1;
    dq_en = 1; dq_drv = 32'hBADBAD00;
    idle(1);
    do_read(10'h010, 0, 0);

    // 5) Constrained-random bursts (constraints applied by hand)
    $display("[TB] PHASE constrained_random");
    for (int n = 0; n < 120; n++) begin
      r = rnd(0, 99);
      if      (r < 50) a = rnd(0, 15);               // hot region
      else if (r < 80) a = 10'h3F0 + rnd(0, 15);     // top boundary
      else             a = rnd(16, 10'h3EF);
      m        = rnd(0, 1);
      is_wr    = (rnd(0, 99) < 55);
      use_gw   = (rnd(0, 99) < 60);
      use_adsp = (!is_wr) && (rnd(0, 1) == 1);       // writes need ADSC
      for (c = 0; c < 4; c++) begin
        wr_d[c]  = $urandom;
        wr_bw[c] = rnd(0, 14);                       // never 4'hF: >= 1 byte enabled
      end
      if (is_wr) do_write(a, m, use_gw);
      else       do_read (a, m, use_adsp);
    end
    $display("[TB] RANDOM_BURSTS count=120");

    // 6) Datasheet behaviours
    $display("[TB] PHASE adsp_ce1_high");
    test_adsp_ce1_high();
    $display("[TB] PHASE write_after_read_oe_low");
    test_write_after_read_oe_low();
    $display("[TB] PHASE zz_sleep");
    test_zz();

    // 7) Timing-violation injection
    $display("[TB] PHASE violation_injection");
    // Each violation type is injected N_INJ times at random 4-word-aligned addresses
    for (int n = 0; n < N_INJ; n++) begin
      // DQ setup violation -> stored word becomes X
      a = rnd(0, 255) * 4;
      for (c = 0; c < 4; c++) begin wr_d[c] = $urandom; wr_bw[c] = '0; end
      do_write(a, 0, 1);
      inj_dq_setup(a, $urandom);
      do_read(a, 0, 0);

      // DQ hold violation -> the write just made is corrupted to X
      a = rnd(0, 255) * 4;
      for (c = 0; c < 4; c++) begin wr_d[c] = $urandom; wr_bw[c] = '0; end
      do_write(a, 0, 1);
      inj_dq_hold(a, $urandom);
      do_read(a, 0, 0);

      // Control/address setup violation -> read data X
      a = rnd(0, 255) * 4;
      for (c = 0; c < 4; c++) begin wr_d[c] = $urandom; wr_bw[c] = '0; end
      do_write(a, 0, 1);
      inj_ctrl_setup(a);

      // Control/address hold violation -> read data X
      a = rnd(0, 255) * 4;
      for (c = 0; c < 4; c++) begin wr_d[c] = $urandom; wr_bw[c] = '0; end
      do_write(a, 0, 1);
      inj_ctrl_hold(a);
    end

    // 8) Bus contention
    $display("[TB] PHASE contention");
    inj_contention_test();

    // 9) Recovery: normal operation after all the abuse
    $display("[TB] PHASE recovery");
    OE_n = 1;
    for (c = 0; c < 4; c++) begin wr_d[c] = $urandom; wr_bw[c] = '0; end
    do_write(10'h060, 1, 1);
    do_read (10'h060, 1, 0);

    idle(3);
    $display("[TB] SUMMARY checks=%0d errors=%0d writes=%0d reads=%0d inj_setup_ctrl=%0d inj_setup_dq=%0d inj_hold_ctrl=%0d inj_hold_dq=%0d inj_contention=%0d",
             checks, errors, n_writes, n_reads,
             inj_setup_ctrl, inj_setup_dq, inj_hold_ctrl, inj_hold_dq, inj_contention);
    $display("[TB] RESULT %s", (errors == 0) ? "PASS" : "FAIL");
    $finish;
  end

endmodule