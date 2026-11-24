# RTL

RTL in progress. Modules (SystemVerilog, parameterised by N lanes and W bits):

| Module | Contents |
|---|---|
| `simd_top` | Top level: AXI-Lite slave, DMA interfaces, IRQ |
| `simd_csr` | Control / Status Registers, ARG and RESULT registers, IMEM write window |
| `simd_imem` | Instruction Memory (1 BRAM) |
| `simd_ctrl` | Control Unit: fetch, decode, scoreboard, `LOOP` stack, DMA descriptor issue, exceptions |
| `simd_srf`, `simd_salu` | Scalar Register File and Scalar ALU |
| `simd_vrf` | Vector Register File (2 read + 1 write ports) |
| `simd_pe` | **Done + verified.** One lane: DSP48E1-based add / sub / mul / MAC with 48-bit accumulator, round and saturate ([src/simd_pe.sv](src/simd_pe.sv)) |
| `simd_redtree` | Pipelined reduction adder tree (log2 N stages) for `VDOT` / `VRSUM` |
| `simd_dmem` | Local Data Memory: N BRAM banks, dual-port (lanes + DMA) |

Shared control encodings and the per-PE control bundle are in [src/simd_pkg.sv](src/simd_pkg.sv).

## Status

| Module | RTL | Testbench | Result |
|---|---|---|---|
| `simd_pe` | [src/simd_pe.sv](src/simd_pe.sv) | [tb/tb_simd_pe.sv](tb/tb_simd_pe.sv) | PASS: directed Q1.15 cases + 15,000 random instructions with random bubbles and stalls, checked against a reference model |

`simd_pe` pipeline: ID (B mux) → A1/B1 → EX1 (multiply) → M, A2/B2 → EX2 (sign-extend, Z/X mux, 48-bit ALU) → P → WB (round, saturate, R mux) → WB register. Operands and control presented in cycle t are captured at edge t+1; P updates at edge t+3 and vd at edge t+4. The control bundle enters in ID and is delayed inside the PE. When ID stalls, the Control Unit sends `PE_NOP` (a bubble). `ce = 0` freezes the whole PE.

## Running the tests

Icarus Verilog 12:

```
cd rtl/tb
iverilog -g2012 -o pe.vvp ../src/simd_pkg.sv ../src/simd_pe.sv tb_simd_pe.sv
vvp pe.vvp
```

Vivado (xsim): add `src/simd_pkg.sv` and `src/simd_pe.sv` as design sources and `tb/tb_simd_pe.sv` as a simulation source, set `tb_simd_pe` as top, then run behavioural simulation. The last lines of the log print PASS or FAIL.

Third-party modules used for the AXI side are in [third_party/](third_party/).
