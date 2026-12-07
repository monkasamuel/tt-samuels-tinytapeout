# Testbench

Uses [cocotb](https://docs.cocotb.org/) with Icarus Verilog.

    pip install -r requirements.txt
    make -B          # RTL simulation

The waveform is written to `tb.fst`; open it with GTKWave or Surfer.
Gate-level sim (`make -B GATES=yes`) runs in CI after the GDS is built.

## Running on this Windows machine

Icarus Verilog + cocotb live in the conda env `tinytapeout`; `make` comes from winget (ezwinports.make).

    conda activate tinytapeout
    make -C test

RTL sim overrides parameters in `tb.v` (fast duty steps, timeouts of a few hundred PWM periods).
Gate-level sim uses the real values, so the long tests (full charge, timeout) are skipped there.
