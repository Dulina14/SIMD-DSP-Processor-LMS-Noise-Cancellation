# Project status and handover (2 December 2026)

Read this first when continuing the project in a new chat. It records what has
been built, how it was verified, the decisions taken, and what is left.

**Owner:** R. P. D. D. H. Ranaweera (Dulina), EN4021 Advanced Digital Systems, University of Moratuwa.
**Working alone** on everything (RTL, verification, SoC, software, report). Was originally a group project;
a team work-package doc exists (claude.ai artifact "SIMD Processor - Team Work Packages") but is no longer the plan.
**Deadline:** about **5 December 2026** (submission + demo). Four days were left on 1 Dec.
**Tools:** Vivado/Vitis **2026.1** on Windows (free BASIC licence, node-locked; already working),
Zybo Z7-10 board (xc7z010clg400-1), Digilent board files installed. Git repo in this folder.
**Preference:** explanations for a beginner, step by step; the owner wants to understand the design, not just receive it.

---

## 1. What the project is

A programmable **8-lane SIMD processor** in the Zynq PL, driven by the ARM:
- ARM writes the program into Instruction Memory and the ARG registers over **AXI-Lite (M_AXI_GP0)**, sets START.
- The processor moves its own data DDR <-> Local Data Memory with **DMA over AXI4 (S_AXI_HP0, 64-bit)**.
- HALT -> STATUS.DONE + **interrupt (IRQ_F2P[0], GIC ID 61)**. Exceptions -> STATUS.ERROR + ERR_CODE/ERR_PC.
- 41-instruction ISA (docs/ISA_Specification.md), Q1.15 data, 48-bit accumulators, 16 vector + 16 scalar registers.
- Demo: **LMS adaptive noise cancellation**, 8 taps, 9 instructions/sample (sw/asm/lms_anc.s).

Grading: architecture 30%, RTL 25% (incl. static timing + optimisation), verification 15%, SoC + demo 30%.

## 2. What is DONE (all verified in simulation)

| Block | File(s) | Status |
|---|---|---|
| Package (control encodings, `vop_ctrl()` = the PE control table) | rtl/src/simd_pkg.sv | done |
| Processing element (1 DSP, pipelined A1/B1 -> M -> P -> WB) | rtl/src/simd_pe.sv | PASS (15k random instr, 6 mutants caught) |
| Vector register file (2R/1W, write-through bypass) | rtl/src/simd_vrf.sv | PASS |
| Reduction tree (VDOT/VRSUM, 3 levels + round/sat32) | rtl/src/simd_redtree.sv | PASS |
| Vector datapath (VRF + 8 PEs + shuffle + vb[c] + tree) | rtl/src/simd_vdp.sv | PASS (18k random instr, N = 2/4/8/16, 10 mutants caught) |
| Instruction Memory (1 BRAM) | rtl/src/simd_imem.sv | done |
| Load/store unit + 8-bank Local Data Memory (port B for DMA) | rtl/src/simd_lsu.sv | PASS (27k loads/stores, 7 mutants) |
| Register block, AXI-Lite slave, IRQ | rtl/src/simd_csr.sv | PASS (771 checks) |
| **Core v2**: Control Unit (IF/ID/RR), scalar unit, scoreboard, LOOP stack, branches, FSM, exceptions | rtl/src/simd_core.sv | PASS (13 programs, 13 mutants) |
| DMA engine (custom, AXI4 64-bit, bursts <= 16, 4 KB split, 4-cmd queue) | rtl/src/simd_dma.sv | PASS (0 AXI violations, 7 mutants) |
| Top level (Verilog, for Add Module; same ports as stub) | rtl/src/simd_top.v | PASS (full system) |
| Stub top (fake core, real registers) | rtl/src/simd_top_stub.v | PASS |
| Assembler | tools/asm.py (+ tools/test_asm.py) | matches the 5 encoding examples of the spec |
| Bit-exact Python models | tools/simd_ref.py | used for all expected results |
| Test generator | tools/gen_core_tests.py -> rtl/tests/<name>/ | 13 tests |
| C driver | sw/driver/simd.h, simd.c | compiles (host check); not yet run on board |
| Board test + demo app | sw/apps/simd_demo.c | compiles; C LMS reference = RTL output on 1,024 samples |
| UART capture + plot + WAV | sw/host/plot_uart.py | tested with model data |
| OOC build script (timing/resources, any N) | hw/build_ooc.tcl, rtl/constraints/simd_top_ooc.xdc | used |

Testbenches (rtl/tb/): tb_simd_pe, tb_simd_vdp, tb_simd_lsu, tb_simd_top_stub, **tb_simd_core** (programs on the core,
behavioural DMA), **tb_simd_top** (programs over AXI-Lite through the real DMA into axi_mem_model.sv, a strict AXI DDR model).
Run with `+TEST=<path>/rtl/tests/<name>` (Vivado: xsim.simulate.xsim.more_options = -testplusarg TEST=...; runtime = all).
Tests: isa_test, vector_add, vector_add_4k, dot_product, matmul_8x8, lms_anc, dma_copy, exc_illegal, exc_misaligned,
exc_range, exc_loopdepth, exc_dma, exc_store; plus `+DMAERR` (injected SLVERR -> ERR_CODE 5).
How to run everything with Icarus Verilog: rtl/README.md.

## 3. Key numbers (for the report)

| Item | Value |
|---|---|
| LMS, 1,024 samples, full system | 31,963 cycles (~31 cycles/sample incl. DMA); core alone 30,304 |
| LMS quality (Python model) | noise -13.6 dB -> -30.8 dB, weights converge to h = [0.6, -0.3, 0.15, 0.05] |
| vector_add 1,024 | 3,547 cycles (full system) |
| DMA, sim (random latency 4-30) | 64 KB in 24,822 cycles = ~2.6 bytes/clock |
| Datapath alone (synth) | 8 DSP48E1, 4,204 LUT, 1,796 FF, 0 BRAM. DSP holds A/B regs + multiplier; the 48-bit accumulate is in LUTs |
| simd_top v1 (one decode stage), routed OOC N=8 | **WNS -5.52 ns @100 MHz, ~65 MHz**; path IMEM BRAM -> decode -> reg read -> address adders -> exception -> issue (17 levels, 66% routing). Reports: results/vivado/N8_v1_before_RR_stage/ ; source: rtl/archive/simd_core_v1_single_issue_stage.sv.txt |
| simd_top v2 (added RR stage), routed OOC N=8 | **WNS -3.84 ns, ~72 MHz**. Resources: 8,077 LUT (46%), 4,612 FF, 9 BRAM36, 9 DSP. Reports: results/vivado/N8/ |
| v2 critical path | RR reg read -> LOOP-count bypass (push_now / v_cnt > 1) -> next PC -> IMEM address |
| Board clock chosen | **FCLK_CLK0 = 50 MHz** (safe margin) |

## 4. Decisions taken (and why)

- **Programmable processor, not accelerator** (lecturer feedback on v1 design). No separate accumulator, no "DMA controller": the program issues DMARD/DMAWR/DMAWAIT.
- **Custom DMA engine instead of Alex Forencich's or Xilinx AXI DMA**: matches the ISA one-to-one, plain RTL (simulates anywhere), no width adapter (moves whole 128-bit DMEM rows as 2 x 64-bit beats). Xilinx AXI DMA rejected because the ARM must drive it. README/diagram still mention Alex's IP: **update them**.
- **Core v2 pipeline IF -> ID -> RR -> EX1 -> EX2 -> WB** for timing. Taken branch = 1 bubble; LOOP stays zero-overhead.
- **Scoreboard, no forwarding**: reader waits 4 clocks after a vector/scalar writer, 7 after VDOT/VRSUM.
- **Exceptions resolved in RR**; a faulting instruction is blocked before it writes anything.
- **Polling is the default wait in the C driver**; interrupt mode is test 10 (GIC macro differs between Vitis versions; both handled with `#ifdef SDT`).
- **matmul_8x8.s** now loads/stores its own data with DMA (was incomplete).

## 5. Known limitations (state them in the report)

- VLDS / VSTS (strided load/store, needed for transpose) **not implemented**: raise ILLEGAL_OP.
- No forwarding -> LMS ~31 cycles/sample instead of 9 (dependency chain SLD->VSLIDE->VDOT->SSUB->SMUL->VSMUL->VADD).
- A branch must not be the last instruction of a LOOP body.
- DMA: one burst in flight; needs N >= 4 (lane sweep for DMA-enabled builds: N = 4, 8, 16).
- Fmax ~72 MHz (v2); board runs at 50 MHz.
- ARM at 667 MHz may beat the SIMD processor in wall-clock time on the small 8-tap LMS: present **cycles/sample**,
  offload (ARM free while SIMD runs), and where cycles go; measure on the board before claiming a speed-up.
- Each LMS run handles <= 4,096 samples and restarts the weights (idea if needed: second entry point via PC_START that skips the VBCAST lines).

## 6. What is LEFT (in priority order)

1. **Block design (was next when this was written)** at 50 MHz:
   PS7 (board preset), FCLK_CLK0 = 50 MHz, M_AXI_GP0, S_AXI_HP0 64-bit, IRQ_F2P.
   Add all rtl/src files except simd_top_stub.v; Add Module `simd_top`.
   s_axil -> GP0 SmartConnect; m_axi -> 2nd SmartConnect -> S_AXI_HP0; irq -> IRQ_F2P; clk -> FCLK_CLK0; rstn -> peripheral_aresetn.
   Address Editor: s_axil at 0x43C0_0000, 8K; m_axi must see DDR. Validate -> wrapper -> bitstream -> Export Hardware (include bitstream).
   Save it as Tcl: `write_bd_tcl -force hw/simd_soc_bd.tcl` (commit the Tcl, not the project).
2. **Vitis + board run**: follow sw/README.md (platform from .xsa, empty C app, import simd_demo.c, simd.c, simd.h, sw/asm/build/*.h).
   Run `python sw/host/plot_uart.py COMx`. Expect 10 PASS + LMS timings + results/lms/lms_demo.png and WAVs.
   Keep the printed timings (LMS SIMD vs ARM, DMA MB/s) for the report. Record a backup video of the demo.
3. **Lane sweep (architecture 30%)**: in the Vivado Tcl console `set LANES 4; source .../hw/build_ooc.tcl`, then 8 and 16.
   Table + charts: LUT/FF/DSP/BRAM, Fmax vs N; cycles per LMS sample (only N = 8 programs exist; say so).
4. **Timing optimisation #2 (optional)**: remove the LOOP-count bypass (stall one clock when a 1-instruction loop body
   follows its LOOP instead of bypassing), rerun tests + build_ooc, add the row to the before/after table.
   Possibly also: put the 48-bit accumulate into the DSP48E1 (hand-instantiated) to save LUTs.
5. **Documentation updates**: ISA spec (accumulator-overwrite rule, DRAIN, operand-field table, final register map,
   irq level/W1C, v1 limitations), root README status + "custom DMA" instead of Alex's IP, architecture diagram, rtl/README.
6. **Report + slides**: sections = intro/application, ISA, microarchitecture (diagrams in diagrams/), RTL + pipelining +
   timing analysis (v1 -> v2 numbers), verification (testbench strategy, reference models, mutation testing, AXI checker,
   bugs found: function-in-continuous-assign sim bug, DMA 32 KB range bug), SoC + driver + cache handling, results
   (board timings, DMA bandwidth, LMS plot/SNR, lane sweep), limitations + future work (forwarding, VLDS/VSTS, DSP accumulate,
   more DMA bursts in flight, longer filters).

## 7. Useful facts and gotchas

- Register map: CTRL 0x000 (START/SOFT_RESET/IRQ_EN), STATUS 0x004 (BUSY/DONE/ERROR/SAT, W1C), ERR_CODE 0x008, ERR_PC 0x00C,
  PC_START 0x010, CYCLES 0x014, INSTRS 0x018, HW_PARAMS 0x01C (= 0x0A0E1008), ARGk 0x040+4k, RESULTk 0x080+4k, IMEM 0x1000+4k.
- Error codes: 1 ILLEGAL_OP, 2 MISALIGNED, 3 DMEM_RANGE, 4 IMEM_RANGE, 5 DMA_ERROR, 6 LOOP_DEPTH.
- DMA rules: DDR address 16-byte aligned, length multiple of 16 bytes, DMEM address multiple of 8, <= 32 KB.
- HP0 is not cache-coherent: flush inputs before START, invalidate outputs after DONE (the app's "cache lesson" test shows it).
- Simulation gotcha found: a SystemVerilog function called inside a continuous assignment is only re-evaluated when its
  arguments change (missed the bypass) -> write such logic as always_comb.
- Vivado: packages (simd_pkg) don't appear in the Hierarchy view; a saved .wcfg can hijack other simulations (remove it from
  the sim set); set xsim.simulate.runtime = all; Add Module needs a Verilog/VHDL top (simd_top.v).
- The Python test data changes if gen_core_tests.py changes order of random calls: always regenerate with
  `python tools/gen_core_tests.py` after editing it, and reassemble sw/asm/build/*.h with tools/asm.py after editing .s files.
