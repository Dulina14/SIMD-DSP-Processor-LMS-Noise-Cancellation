# RTL

All RTL is complete and verified. Modules (SystemVerilog, parameterised by N lanes and W bits):

| Module | Contents |
|---|---|
| `simd_top` | **Done + verified.** Top level (Verilog, for Add Module): `simd_csr` + `simd_core` + `simd_dma`. Same ports as `simd_top_stub` |
| `simd_dma` | **Done + verified.** DMA engine: 4-entry command queue, AXI4 master (64-bit, INCR bursts up to 16 beats, split at 4 KB boundaries), DMEM rows on port B |
| `simd_csr` | **Done + verified.** Control / Status Registers, ARG and RESULT registers, IMEM write window, AXI4-Lite slave ([src/simd_csr.sv](src/simd_csr.sv)) |
| `simd_imem` | **Done.** Instruction Memory, 1,024 x 32 (1 BRAM), write port from the ARM, synchronous read for fetch |
| `simd_core` | **Done + verified (v2).** Control Unit with a separate register-read (RR) stage for timing: IF -> ID -> RR -> EX1 -> EX2 -> WB (fetch, decode, scoreboard, 2-level `LOOP` stack, branches, FSM, exceptions) + scalar unit + IMEM + vector datapath + load/store unit. Version 1 leaves out `VLDS`/`VSTS` (ILLEGAL_OP) |
| (inside `simd_core`) | Scalar Register File (3 write ports, bypass) and Scalar ALU (4-stage pipeline, SMUL in a DSP) |
| `simd_vrf` | **Done + verified.** Vector Register File (2 read + 1 write ports, write-through bypass) |
| `simd_pe` | **Done + verified.** One lane: DSP48E1-based add / sub / mul / MAC with 48-bit accumulator, round and saturate ([src/simd_pe.sv](src/simd_pe.sv)) |
| `simd_redtree` | **Done + verified.** Pipelined reduction adder tree (log2 N stages + round/saturate) for `VDOT` / `VRSUM` |
| `simd_vdp` | **Done + verified.** Vector datapath: VRF + N PEs + lane shuffle + vb[c] select + adder tree |
| `simd_lsu` | **Done + verified.** Load/Store Unit + Local Data Memory: N true dual-port BRAM banks (port A: VLD/VST/SLD/SST, port B: DMA rows), 3-clock load latency |

Shared control encodings and the per-PE control bundle are in [src/simd_pkg.sv](src/simd_pkg.sv).

## Status

| Module | RTL | Testbench | Result |
|---|---|---|---|
| `simd_pe` | [src/simd_pe.sv](src/simd_pe.sv) | [tb/tb_simd_pe.sv](tb/tb_simd_pe.sv) | PASS: directed Q1.15 cases + 15,000 random instructions with random bubbles and stalls, checked against a reference model |
| `simd_vdp` (+ `simd_vrf`, `simd_redtree`) | [src/simd_vdp.sv](src/simd_vdp.sv) | [tb/tb_simd_vdp.sv](tb/tb_simd_vdp.sv) | PASS: 18,000 random vector instructions (all 16 vector ops + VLD/VST) with bubbles and stalls, every VRF write and reduction checked; also passes with N = 2, 4, 16 |
| `simd_lsu` | [src/simd_lsu.sv](src/simd_lsu.sv) | [tb/tb_simd_lsu.sv](tb/tb_simd_lsu.sv) | PASS: 27,000 loads + 27,000 stores (vector and scalar) with stalls, DMA row reads/writes, DMA and processor sharing data, both ports at once |
| `simd_core` | [src/simd_core.sv](src/simd_core.sv) | [tb/tb_simd_core.sv](tb/tb_simd_core.sv) | PASS: 13 assembly programs (vector add, vector add across 4 KB boundaries, dot product, 8x8 matmul + bias, LMS noise canceller bit-exact on 1,024 samples, 32 KB DMA copy, an ISA test of every other instruction, 6 exception cases) against `tools/simd_ref.py` |
| `simd_top` (full system) | [src/simd_top.v](src/simd_top.v), [src/simd_dma.sv](src/simd_dma.sv) | [tb/tb_simd_top.sv](tb/tb_simd_top.sv) + [tb/axi_mem_model.sv](tb/axi_mem_model.sv) | PASS: all 13 programs driven over AXI-Lite like the C driver, data through the real DMA into an AXI memory model with random delays that checks every AXI rule (0 violations); buffers across 4 KB boundaries; injected SLVERR gives DMA_ERROR |
| `simd_csr` + `simd_top_stub` | [src/simd_csr.sv](src/simd_csr.sv), [src/simd_top_stub.v](src/simd_top_stub.v) | [tb/tb_simd_top_stub.sv](tb/tb_simd_top_stub.sv) | PASS: 771 checks over AXI-Lite with random timing: reset values, RW/RO registers, IMEM window, run + IRQ, W1C, error path, SAT, polling, SOFT_RESET |

`simd_top_stub` has the final `simd_top` ports and the real register block, but a fake core: BUSY for 1,000 clocks after START, then DONE with RESULT0 = ARG1 + ARG2, RESULT1 = 0x57AB0001, RESULT2 = PC_START. ARG15 = 0xDEADBEEF makes it end with ERROR (ERR_CODE 1, ERR_PC = PC_START); ARG14 bit 0 also sets SAT. Its AXI master is idle. For the block design (WP-C stage 2), add `simd_csr.sv` and `simd_top_stub.v` and use Add Module on `simd_top_stub`.

`simd_pe` pipeline: ID (B mux) → A1/B1 → EX1 (multiply) → M, A2/B2 → EX2 (sign-extend, Z/X mux, 48-bit ALU) → P → WB (round, saturate, R mux) → WB register. Operands and control presented in cycle t are captured at edge t+1; P updates at edge t+3 and vd at edge t+4. The control bundle enters in ID and is delayed inside the PE. When ID stalls, the Control Unit sends `PE_NOP` (a bubble). `ce = 0` freezes the whole PE.

## Running the tests

Icarus Verilog 12:

```
cd rtl/tb
iverilog -g2012 -o pe.vvp ../src/simd_pkg.sv ../src/simd_pe.sv tb_simd_pe.sv
vvp pe.vvp
```

Vector datapath:

```
iverilog -g2012 -o vdp.vvp ../src/simd_pkg.sv ../src/simd_pe.sv ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv tb_simd_vdp.sv
vvp vdp.vvp
```

Full system (register block + core + DMA + AXI memory):

```
iverilog -g2012 -o top.vvp ../src/simd_pkg.sv ../src/simd_pe.sv ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv ../src/simd_imem.sv ../src/simd_lsu.sv ../src/simd_core.sv ../src/simd_csr.sv ../src/simd_dma.sv ../src/simd_top.v axi_mem_model.sv tb_simd_top.sv
vvp top.vvp +TEST=../tests/lms_anc            (add +DMAERR to test the DMA error path)
```

Build on its own at 100 MHz (timing + resources): `hw/build_ooc.tcl` (see the comment at its top).

Timing history: v1 (decode + register read + exception checks in one stage) failed 100 MHz with WNS -5.52 ns (critical path 15.2 ns, 17 logic levels from the Instruction Memory output; about 65 MHz). Reports: `results/vivado/N8_v1_before_RR_stage/`. v2 adds the RR stage; v1 source kept in `archive/` for comparison.

Whole core, running real programs (make the test files first with `python tools/gen_core_tests.py` from the repository root):

```
iverilog -g2012 -o core.vvp ../src/simd_pkg.sv ../src/simd_pe.sv ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv ../src/simd_imem.sv ../src/simd_lsu.sv ../src/simd_core.sv tb_simd_core.sv
vvp core.vvp +TEST=../tests/lms_anc
```

In Vivado, pass the test folder as a plusarg: Settings > Simulation > Simulation > `xsim.simulate.xsim.more_options` = `-testplusarg TEST=<full path>/rtl/tests/lms_anc`.

Load/store unit:

```
iverilog -g2012 -o lsu.vvp ../src/simd_pkg.sv ../src/simd_lsu.sv tb_simd_lsu.sv
vvp lsu.vvp
```

Register block + stub:

```
iverilog -g2012 -o top.vvp ../src/simd_csr.sv ../src/simd_top_stub.v tb_simd_top_stub.sv
vvp top.vvp
```

Vivado (xsim): add `src/simd_pkg.sv` and `src/simd_pe.sv` as design sources and `tb/tb_simd_pe.sv` as a simulation source, set `tb_simd_pe` as top, then run behavioural simulation. The last lines of the log print PASS or FAIL.

[third_party/](third_party/) holds AXI modules from an earlier plan (Alex Forencich's verilog-axi). They are **not used** by the final design, which has its own DMA engine (`simd_dma.sv`).

To run every testbench at once: `python tools/run_sims.py` from the repository root (see the top-level README).
