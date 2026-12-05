# Programmable 8-Lane SIMD Processor on the Zynq-7010

A programmable **SIMD (single instruction, multiple data) processor** built in the programmable logic of a
Xilinx Zynq-7010 and controlled by the on-chip ARM Cortex-A9. It has its own **41-instruction ISA**,
eight processing elements working on 16-bit Q1.15 fixed-point data with 48-bit accumulators, a pipelined
reduction tree, an 8-bank local data memory, zero-overhead hardware loops, and a DMA engine that the
program itself drives into DDR. The example application is **LMS adaptive noise cancellation**.

EN4021 Advanced Digital Systems, University of Moratuwa, 2026.
Author: R. P. D. D. H. Ranaweera (220511N).

**Status: complete.** RTL verified in simulation (31 of 31 simulations pass) and running on a Digilent
Zybo board (10 of 10 hardware tests pass). The full write-up is [report/main.pdf](report/main.pdf).

---

## Results at a glance

| | |
|---|---|
| ISA | 41 instructions, 32-bit, formats R / I / M / B; 16 vector registers (8 x 16 bit), 16 scalar registers (32 bit) |
| Pipeline | IF - ID - RR - EX1 - EX2 - WB, in order, scoreboard, no forwarding; reduction tree +3 stages |
| Resources (full SoC, xc7z010) | 9,859 LUT (56 %), 6,284 FF, 9 BRAM36, 9 DSP48E1 |
| Clock | 50 MHz on the board (timing met, WNS +0.64 ns); processor alone reaches about 72 MHz |
| LMS noise canceller | 9 instructions per sample; 31.3 cycles per sample including DMA; 16.6 dB of noise removed on the board, output bit-exact with the same algorithm in C on the ARM |
| vs ARM Cortex-A9 (650 MHz, -O2) | same wall-clock time (ARM / SIMD = 0.96) with 12.5x fewer clock cycles per sample |
| DMA | 121 MB/s (32 KB in + 32 KB out) |
| Lane sweep (N = 4 / 8 / 16) | 5.7k / 8.1k / 12.5k LUT, 72-75 MHz for all three: about 570 LUT and 1 DSP per lane |

---

## Folder structure

```
SIMD_processor/
├── README.md                  this file
├── presentation/              SIMD_Processor_Presentation.pptx (with speaker notes)
├── report/                    final report (LaTeX)
│   ├── main.pdf               <- the report
│   ├── main.tex, sections/    sources (build: latexmk -pdf main.tex)
│   └── figures/
├── rtl/
│   ├── src/                   synthesizable RTL (SystemVerilog + Verilog top)
│   │   ├── simd_pkg.sv          shared types, PE control table vop_ctrl()
│   │   ├── simd_pe.sv           one lane: DSP48E1-style multiply / MAC, 48-bit acc, round, saturate
│   │   ├── simd_vrf.sv          vector register file (2R/1W, write-through bypass)
│   │   ├── simd_redtree.sv      pipelined adder tree for VDOT / VRSUM
│   │   ├── simd_vdp.sv          vector datapath: VRF + N PEs + shuffle + tree
│   │   ├── simd_imem.sv         instruction memory, 1,024 x 32
│   │   ├── simd_lsu.sv          load/store unit + local data memory (N BRAM banks)
│   │   ├── simd_core.sv         control unit (IF/ID/RR, scoreboard, loops, exceptions) + scalar unit
│   │   ├── simd_csr.sv          AXI4-Lite register block, IRQ
│   │   ├── simd_dma.sv          AXI4 DMA engine (64-bit, bursts <= 16, 4 KB split)
│   │   ├── simd_top.v           top level: csr + core + dma (used in the block design)
│   │   └── simd_top_stub.v      same ports, fake core (used to bring up the SoC early)
│   ├── tb/                    self-checking testbenches (print PASS / FAIL)
│   │   ├── tb_simd_pe.sv        PE: directed + 15,000 random instructions vs a model
│   │   ├── tb_simd_vdp.sv       vector datapath: 18,000 random vector instructions
│   │   ├── tb_simd_lsu.sv       load/store unit + DMA port: 54,000 accesses
│   │   ├── tb_simd_top_stub.sv  register block over AXI-Lite: 771 checks
│   │   ├── tb_simd_core.sv      whole core running assembly programs (+TEST=<dir>)
│   │   ├── tb_simd_top.sv       full system over AXI-Lite with the real DMA (+TEST=<dir>, +DMAERR)
│   │   └── axi_mem_model.sv     DDR model with random delays and an AXI protocol checker
│   ├── tests/                 test programs: src/*.s + generated <name>/ folders (program,
│   │                          data, expected results), made by tools/gen_core_tests.py
│   ├── constraints/           simd_top_ooc.xdc (100 MHz, out-of-context builds)
│   ├── archive/               version-1 control unit, kept for the timing comparison
│   └── third_party/           AXI modules from an earlier plan; NOT used by the final design
├── tools/                     Python tools
│   ├── run_sims.py            <- runs every simulation and prints a summary
│   ├── asm.py                 assembler: .s -> .hex / C header / listing
│   ├── test_asm.py            assembler self-test against the ISA spec encodings
│   ├── simd_ref.py            bit-exact reference models (Q1.15 rounding, saturation, LMS)
│   └── gen_core_tests.py      builds rtl/tests/<name>/ with inputs and expected outputs
├── sw/
│   ├── asm/                   example programs in SIMD assembly (lms_anc.s, vector_add.s, ...)
│   │   └── build/             assembled programs as C headers for the ARM
│   ├── driver/                bare-metal C driver for the ARM (simd.h, simd.c)
│   ├── apps/simd_demo.c       board test application (10 tests + LMS demo)
│   ├── host/plot_uart.py      PC side: captures the board output, plots, writes WAV files
│   └── README.md              Vitis steps
├── hw/
│   ├── create_soc.tcl         builds the whole Zynq SoC, bitstream and .xsa from scratch
│   ├── simd_soc_bd.tcl        the block design exported as Tcl
│   ├── simd_soc.xsa           hardware platform for Vitis (includes the bitstream)
│   └── build_ooc.tcl          processor alone at 100 MHz: timing + resources (lane sweep)
├── results/
│   ├── vivado/                utilisation and timing reports (soc/, N4/, N8/, N16/, v1)
│   └── lms/                   board run: board_log.txt, lms_demo.png, noisy/cleaned/clean .wav
├── docs/                      ISA specification, architecture and design-decision notes
└── diagrams/                  draw.io architecture, PE and FSM diagrams
```

---

## Running the simulations

### Requirements

- **Icarus Verilog 12** (`iverilog`, `vvp`). Windows installer: <https://bleyer.org/icarus/>
  (tick "add to PATH"); Linux: `sudo apt install iverilog`.
- **Python 3** (standard library only).

### All simulations with one command

From the repository root:

```
python tools/run_sims.py
```

This assembles the test programs, computes their expected results with the reference models, runs the
four block-level testbenches and then every program on the core alone and on the full system. It takes
about 30 seconds and ends with:

```
 31 of 31 simulations passed
```

`python tools/run_sims.py --quick` runs a shorter set (10 simulations); `--keep` keeps the logs in
`rtl/sim_out/`.

### One testbench by hand

Generate the programs first (only needed for `tb_simd_core` and `tb_simd_top`):

```
python tools/gen_core_tests.py
cd rtl/tb
```

| Testbench | Commands |
|---|---|
| PE | `iverilog -g2012 -o pe.vvp ../src/simd_pkg.sv ../src/simd_pe.sv tb_simd_pe.sv` <br> `vvp pe.vvp` |
| Vector datapath | `iverilog -g2012 -o vdp.vvp ../src/simd_pkg.sv ../src/simd_pe.sv ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv tb_simd_vdp.sv` <br> `vvp vdp.vvp` |
| Load/store unit | `iverilog -g2012 -o lsu.vvp ../src/simd_pkg.sv ../src/simd_lsu.sv tb_simd_lsu.sv` <br> `vvp lsu.vvp` |
| Register block | `iverilog -g2012 -o stub.vvp ../src/simd_csr.sv ../src/simd_top_stub.v tb_simd_top_stub.sv` <br> `vvp stub.vvp` |
| Core + a program | `iverilog -g2012 -o core.vvp ../src/simd_pkg.sv ../src/simd_pe.sv ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv ../src/simd_imem.sv ../src/simd_lsu.sv ../src/simd_core.sv tb_simd_core.sv` <br> `vvp core.vvp +TEST=../tests/lms_anc` |
| Full system + a program | `iverilog -g2012 -o top.vvp ../src/simd_pkg.sv ../src/simd_pe.sv ../src/simd_vrf.sv ../src/simd_redtree.sv ../src/simd_vdp.sv ../src/simd_imem.sv ../src/simd_lsu.sv ../src/simd_core.sv ../src/simd_csr.sv ../src/simd_dma.sv ../src/simd_top.v axi_mem_model.sv tb_simd_top.sv` <br> `vvp top.vvp +TEST=../tests/lms_anc` (add `+DMAERR` to inject a DDR error) |

Icarus Verilog prints many `sorry: constant selects in always_* processes ...` and `Case unique ...
ignored` notes while compiling. They are limitations of the simulator's messages, not errors, and do not
affect the results.

Programs available for `+TEST=../tests/<name>`: `vector_add`, `vector_add_4k`, `dot_product`,
`matmul_8x8`, `lms_anc`, `dma_copy`, `isa_test`, `exc_illegal`, `exc_misaligned`, `exc_range`,
`exc_loopdepth`, `exc_dma`, `exc_store`. The core and system testbenches print a block like:

```
 TEST    : ../tests/lms_anc
 CYCLES  : 31966   INSTRUCTIONS: 9229
 RESULT  : PASS
```

### In Vivado (xsim)

1. Add the files from `rtl/src/` needed by the testbench (table above) as design sources and the
   testbench as a simulation source; set the testbench as top.
2. For `tb_simd_core` / `tb_simd_top`: run `python tools/gen_core_tests.py` first, then set
   *Settings > Simulation > Simulation > xsim.simulate.xsim.more_options* to
   `-testplusarg TEST=<full path>/rtl/tests/lms_anc`, and *xsim.simulate.runtime* to `all`.
3. Run Behavioral Simulation; the Tcl console ends with PASS or FAIL.

### Assembler self-test

```
python tools/test_asm.py
python tools/asm.py sw/asm/lms_anc.s -o sw/asm/build/lms_anc     (assemble one program)
```

---

## Building the hardware (Vivado 2026.1)

| What | How (Vivado Tcl console) | Output |
|---|---|---|
| Whole SoC, bitstream, `.xsa` | `source <repo>/hw/create_soc.tcl` (about 20 min). Uses the original Zybo board preset; `set BOARD zybo-z7-10` first for a Zybo Z7 | `hw/simd_soc.xsa`, `results/vivado/soc/` |
| Processor alone, timing + resources | `set LANES 8` then `source <repo>/hw/build_ooc.tcl` (4, 8 or 16 lanes) | `results/vivado/N<lanes>/` |

The board files for the Zybo must be installed in Vivado (`<Vivado>/data/boards` or the Board Store).

## Running on the board (Vitis 2026.1)

Summary (details and troubleshooting in [sw/README.md](sw/README.md)):

1. Platform component from `hw/simd_soc.xsa` (standalone, `ps7_cortexa9_0`).
2. Application component with `sw/apps/simd_demo.c`, `sw/driver/simd.c`, `sw/driver/simd.h` and
   `sw/asm/build/*.h`; optimisation `-O2`.
3. Zybo: JP5 on JTAG, USB to PROG/UART. On the PC: `python sw/host/plot_uart.py COMx`, then Run.
4. The board prints ten tests and `==== 10 passed, 0 failed ====`; the script saves the plot, the WAV
   files and the log in `results/lms/`.

---

## Documentation

| Document | Contents |
|---|---|
| [report/main.pdf](report/main.pdf) | Final report: architecture, ISA, microarchitecture, implementation results, verification, board results, LMS application |
| [docs/ISA_Specification.md](docs/ISA_Specification.md) | Complete ISA: registers, formats, every instruction with encoding and semantics |
| [docs/Architecture.md](docs/Architecture.md) | Block-by-block description |
| [docs/Design_Decisions.md](docs/Design_Decisions.md) | How the design moved from a fixed accelerator to a programmable processor |
| [docs/Application_LMS_Noise_Cancellation.md](docs/Application_LMS_Noise_Cancellation.md) | The LMS algorithm and how it maps onto the ISA |
| [rtl/README.md](rtl/README.md) | Module list, test status, PE pipeline notes |
| [sw/README.md](sw/README.md) | Vitis platform / application steps and troubleshooting |

## References

1. D. Jain and P. Beniwal, "Review paper on noise cancellation using adaptive filters," *IJERT*, vol. 11, no. 1, 2022.
2. B. Widrow and M. E. Hoff, "Adaptive switching circuits," *IRE WESCON Convention Record*, 1960.
3. AMD/Xilinx, *7 Series DSP48E1 Slice User Guide* (UG479); *Zynq-7000 SoC Technical Reference Manual* (UG585).
4. Arm, *AMBA AXI and ACE Protocol Specification* (IHI 0022).
5. Digilent, *ZYBO FPGA Board Reference Manual*.
