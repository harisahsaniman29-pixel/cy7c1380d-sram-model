# CY7C1380D-style Synchronous SRAM: SystemVerilog Model and Self-Checking Testbench

Behavioural model of a 1K x 32 synchronous burst SRAM, with a self-checking testbench and a Python log parser.

![Read timing](waveform_read_timing.png)

*Read timing from the simulation: DQ holds the old value for tDOH (1.3 ns), goes unknown, and is valid at tCO (3.4 ns) after the clock edge.*

## What it models
- 10-bit address (0x000 to 0x3FF), 32-bit data, byte write enables, global write
- Linear and interleaved 4-beat bursts
- ADSP / ADSC address load, ADV burst advance; ADSP ignored when CE1 is high
- Tri-state DQ: released on OE high, during writes, and in ZZ sleep
- Setup and hold violation checks that propagate X into the stored data or read data
- Bus contention monitor

## Timing
Values are from the 167 MHz speed grade of the CY7C1380D datasheet. The testbench clocks the model at 100 MHz (10 ns period), which is slower than the grade's maximum.

| Parameter | Value |
|---|---|
| tCO (clock to output valid) | 3.4 ns |
| tDOH (output hold after clock) | 1.3 ns |
| Setup | 1.5 ns |
| Hold | 0.5 ns |

## Verification
Simulator: Icarus Verilog 12.0 (`-g2012`) on EDA Playground. The simulator needs to be 4-state, because the checks rely on X and Z.

| Item | Result |
|---|---|
| Constrained-random bursts | 120 (weighted address, mode, read/write mix, byte enables) |
| Boundary addresses | 0x000 to 0x003 and 0x3FC to 0x3FF, both burst modes |
| Self-checking comparisons | 456, 0 errors |
| Setup/hold violations injected vs detected | 15 of each type (DQ setup, DQ hold, control setup, control hold): 60 of 60 detected |
| Bus contention | deliberately forced, detected; none in clean tests |
| Datasheet behaviours | ADSP ignored with CE1 high, write after read with OE low, ZZ sleep, uninitialised read returns X |

`parse_log.py` reads the simulation log and reports injected versus detected violations and any failing checks.

## Run it
1. Open EDA Playground, choose SystemVerilog/Verilog and Icarus Verilog 12.0.
2. Paste `design.sv` into the design pane and `testbench.sv` into the testbench pane.
3. Use compile option `-g2012`.
4. For the log parser, set `VERBOSE = 1` in `testbench.sv`, run, save the log as `sim.log`, then:
   `python3 parse_log.py sim.log`

## Limitations
- Behavioural model, not cycle-exact silicon. ZZ sleep has no wake-up delay, and setup/hold checks are simplified.
- Randomisation is hand-weighted with `$urandom`, not a constraint solver, because Icarus does not support SystemVerilog classes with `randomize()`.
- The reference model in the testbench was written from the same reading of the datasheet as the design.
- No assertions or functional coverage yet.

## Notes
An earlier version used 5.0 ns for the output delay, which was a misreading; it was corrected to the datasheet's 3.4 ns tCO.
