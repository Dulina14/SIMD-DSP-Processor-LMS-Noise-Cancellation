# SIMD Processor for DSP Acceleration on the Zybo Z7-10

A programmable **8-lane SIMD (Single Instruction, Multiple Data) processor** built in the FPGA fabric of a Xilinx Zynq-7010, working alongside the on-chip ARM Cortex-A9. It has its own **41-instruction ISA**, 16-bit fixed-point (Q1.15) arithmetic, and DMA access to main memory. The target application is **adaptive noise cancellation with the LMS algorithm**.

Course project for **EN4021 – Advanced Digital Systems**, Department of Electronic and Telecommunication Engineering, University of Moratuwa (Semester 7, 2026).

> **Project status: design phase.** The architecture and the complete ISA are defined and documented. RTL, verification and the hardware demo are the next steps (see [Status and roadmap](#9-status-and-roadmap)). All performance numbers in this repository are **estimates** until the design is simulated.

---

## Contents

1. [What this project is about](#1-what-this-project-is-about)
2. [Target application: LMS adaptive noise cancellation](#2-target-application-lms-adaptive-noise-cancellation)
3. [System architecture](#3-system-architecture)
4. [Instruction set (summary)](#4-instruction-set-summary)
5. [Example: the noise-canceller program](#5-example-the-noise-canceller-program)
6. [How the ARM runs a program](#6-how-the-arm-runs-a-program)
7. [Design decisions and history](#7-design-decisions-and-history)
8. [Performance estimates](#8-performance-estimates)
9. [Status and roadmap](#9-status-and-roadmap)
10. [Repository layout](#10-repository-layout)
11. [Third-party IP and credits](#11-third-party-ip-and-credits)
12. [References](#12-references)

---

## 1. What this project is about

Many signal-processing algorithms (filters, matrix operations, correlation) spend almost all their time doing the same thing: **multiply two numbers and add the result to a running total**, thousands of times. A normal processor such as the ARM Cortex-A9 does these one after another.

A **SIMD processor** does the same operation on **many numbers at once**. Here, one instruction drives **8 processing elements (PEs)**, so one `VADD` does 8 additions and one `VMAC` does 8 multiply-adds, in a single clock cycle.

**The project brief asks for:**

- An ISA that supports scalar, vector and matrix operations: add, subtract, multiply, scaling, element-wise multiply, dot product, cross product, matrix-vector and matrix-matrix multiply, and transpose.
- A SIMD array with **two or more PEs**, coupled to the application processor of the SoC.
- The ARM programs the SIMD instructions (through OCM or AXI-GP) and the input data.
- Data shared through main memory using **DMA** transfers.
- **Interrupts** to signal completion or exceptions.
- Deliverables: synthesizable RTL, verification, the FPGA SoC, a C driver, and an application demo.

**Hardware:** Digilent **Zybo Z7-10**, which holds a Xilinx Zynq-7010. That chip contains a dual-core ARM Cortex-A9 (the *Processing System*, PS) and Artix-7-class FPGA fabric (the *Programmable Logic*, PL), with 80 DSP48E1 slices and 60 36-Kb block RAMs.

---

## 2. Target application: LMS adaptive noise cancellation

The application follows *Review Paper on Noise Cancellation using Adaptive Filters* (Jain & Beniwal, IJERT 2022; see [References](#12-references)).

```
 d(n) = s(n) + noise ──────────────►(+)────────► e(n)  = system output ≈ clean signal s(n)
                                     ▲ −          │
 u(n) reference noise ─► [ Adaptive FIR filter w ]┘ y(n) = estimate of the noise
                                     ▲            │
                                     └── LMS update (uses e(n)) ◄┘
```

| Signal | Meaning |
|---|---|
| d(n) = s(n) + noise | Primary input: wanted signal plus noise |
| u(n) | Reference noise, related to the noise inside d(n) |
| y(n) | Filter output, an estimate of the noise |
| e(n) = d(n) − y(n) | Error, which is also the **cleaned output** |

**For every sample n** (filter length L = 8 taps):

1. Delay line: x(n) = [u(n), u(n−1), …, u(n−7)]
2. Filter output: y(n) = wᵀ · x(n)
3. Error: e(n) = d(n) − y(n)
4. Weight update: w(n+1) = w(n) + 2μ · e(n) · x(n)

**Why SIMD fits:** each sample needs about 33 arithmetic operations. With 8 lanes, **all 8 weights fit in one vector register and all 8 delayed samples in another**, so one sample takes **9 instructions**. Details: [docs/Application_LMS_Noise_Cancellation.md](docs/Application_LMS_Noise_Cancellation.md).

---

## 3. System architecture

![SIMD processor architecture](diagrams/SIMD_Processor_Architecture_v2_2.drawio.png)

*Source: [diagrams/SIMD_Processor_Architecture_v2_2.drawio](diagrams/SIMD_Processor_Architecture_v2_2.drawio) (open with [draw.io](https://app.diagrams.net)). Blue = Alex Forencich open-source IP, grey = our custom RTL, white outline = Zynq PS / Xilinx IP.*

### Blocks

| Block | What it does | Built from |
|---|---|---|
| **AXI SmartConnect** | Connects the ARM (M_AXI_GP0, AXI-Lite) to the processor's registers and instruction memory | Xilinx IP |
| **Control / Status Registers** | START, DONE, ERROR, interrupt enable, ARG1–ARG15 (inputs), RESULT0–7 (outputs), cycle counter | Flip-flops |
| **Instruction Memory** | Holds the program: 1,024 × 32-bit instructions, written by the ARM | 1 BRAM |
| **Control Unit** | Fetches, decodes and issues instructions; loop counters; stall logic; sends DMA requests; raises the interrupt on HALT or error | Custom logic |
| **Scalar Register File** | 16 × 32-bit registers (s0–s15; s0 is always 0): addresses, loop counts, single values | Flip-flops / LUT-RAM |
| **Scalar ALU** | Add, subtract, shift, compare, multiply for scalar instructions | Logic + 1 DSP48E1 |
| **Vector Register File** | 16 vector registers (v0–v15), each holding 8 elements of 16 bits | Flip-flops / LUT-RAM |
| **SIMD Lanes (PE 0 … PE 7)** | 8 identical PEs. Each does add / subtract / multiply / multiply-accumulate on its own lane, and each has a 48-bit accumulator. Includes the reduction adder tree that sums across lanes for `VDOT` / `VRSUM` | 1 DSP48E1 per PE + adders |
| **Local Data Memory** | 16,384 elements (32 KB) of on-chip working memory, split into Buffer A and Buffer B for double buffering | 8 BRAMs (one bank per lane) |
| **DMA Read / DMA Write** | Copy blocks between DDR and Local Data Memory (`axi_dma_rd`, `axi_dma_wr`, plus `axis_adapter` for width conversion) | Alex Forencich IP |
| **S_AXI_HP0 → DDR3** | 64-bit high-performance port into the Zynq DDR controller | Zynq PS |

### How data flows

- **Data path:** DDR3 → S_AXI_HP0 → DMA Read → Local Data Memory → (`VLD`) Vector Register File → SIMD Lanes → Vector Register File → (`VST`) Local Data Memory → DMA Write → DDR3.
- **Control path:** the ARM writes the program into Instruction Memory and the arguments into the ARG registers, then sets START. The Control Unit runs the program. `HALT` sets DONE and sends the interrupt IRQ_F2P to the ARM.

A full explanation of every block, the exact meaning of each term, and where every piece of data lives: [docs/Architecture.md](docs/Architecture.md).

---

## 4. Instruction set (summary)

| Feature | Value |
|---|---|
| Lanes (N) | 8 (a parameter: any power of 2 from 2 to 16) |
| Element format | 16-bit signed **Q1.15** (−1.0 to +0.99997), or plain INT16 with shift = 0 |
| Accumulators | 48 bits per lane, inside each DSP48E1 |
| Instructions | **41**, all 32 bits, 4 formats (R, I, M, B) |
| Registers | 16 vector (v0–v15) · 16 scalar (s0–s15) |
| Memories | 1,024-instruction Instruction Memory · 16,384-element Local Data Memory |

| Group | Instructions |
|---|---|
| System and scalar (13) | `NOP` `HALT` `SOUT` `SLI` `SLUI` `SADD` `SSUB` `SMUL` `SADDI` `SSRA` `SSLL` `SLD` `SST` |
| Control (5) | `BEQ` `BNE` `BLT` `JMP` `LOOP` (zero-overhead hardware loop) |
| Vector memory (4) | `VLD` `VST` `VLDS` `VSTS` (strided load / store for columns and transpose) |
| Vector arithmetic (8) | `VADD` `VSUB` `VMUL` `VSADD` `VSMUL` `VBCAST` `VSLIDE` `VPERM` |
| Multiply-accumulate (6) | `VACLR` `VMAC` `VMSU` `VSMAC` `VEMAC` `VRDACC` |
| Reduction (2) | `VDOT` `VRSUM` (use the adder tree across lanes) |
| DMA (3) | `DMARD` `DMAWR` `DMAWAIT` |

Full specification (bit encodings, operation of every instruction, pipeline, hazards, exceptions, register map): **[docs/ISA_Specification.md](docs/ISA_Specification.md)**. A Word copy is in [docs/SIMD_Processor_ISA_Specification.docx](docs/SIMD_Processor_ISA_Specification.docx).

---

## 5. Example: the noise-canceller program

The whole LMS noise canceller uses **16 of the 41 instructions**. The inner loop handles one sample in 9 instructions:

```asm
        LOOP    s4, 9              ; repeat for all n samples, no branch cost
          SLD    s10, [s5]+        ; u(n): Local Data Memory → s10
          VSLIDE v2, v2, s10       ; delay line v2 = [u(n) … u(n−7)]
          VDOT   s11, v1, v2, 15   ; y(n) = wᵀx  (8 multiplies + adder tree)
          SLD    s12, [s6]+        ; d(n)
          SSUB   s12, s12, s11     ; e(n) = d(n) − y(n)
          SST    s12, [s7]+        ; save e(n) (the clean output)
          SMUL   s14, s12, s13, 15 ; g = 2μ·e(n)
          VSMUL  v3, v2, s14, 15   ; g·x
          VADD   v1, v1, v3        ; w = w + g·x   (all 8 weights at once)
```

The weights stay in **v1** and the delay line in **v2** for the whole run. The complete program, with the DMA transfers: [sw/asm/lms_anc.s](sw/asm/lms_anc.s). Other examples: [vector add](sw/asm/vector_add.s), [dot product](sw/asm/dot_product.s), [8×8 matrix multiply](sw/asm/matmul_8x8.s).

---

## 6. How the ARM runs a program

1. The ARM writes the program into Instruction Memory (AXI-Lite window at offset 0x1000).
2. It places the input data in DDR and flushes the data cache (`Xil_DCacheFlushRange`).
3. It writes the DDR addresses, sizes and parameters (such as 2μ) into ARG1–ARG15, then sets `CTRL = IRQ_EN | START`.
4. The processor copies ARG1–ARG15 into s1–s15 and runs. Its own `DMARD` / `DMAWR` instructions move data between DDR and Local Data Memory.
5. `HALT` sets STATUS.DONE and raises the interrupt. The ARM's interrupt handler invalidates the cache (`Xil_DCacheInvalidateRange`) and reads the results and the CYCLES counter.

Draft register map and helper functions: [sw/driver/simd_regs.h](sw/driver/simd_regs.h).

---

## 7. Design decisions and history

The first design (v1, [diagrams/archive/SIMD_Processor_Architecture_v1.png](diagrams/archive/SIMD_Processor_Architecture_v1.png)) was a **fixed-function** INT8 matrix-multiply accelerator computing Y = K·X + A. After review with the lecturer it was redesigned into the **programmable processor** shown above:

| Lecturer feedback / review finding | What changed |
|---|---|
| "Remove the accumulator. The SIMD processor itself can add the matrices." | No separate accumulator block. Each lane's running sum is in its DSP48E1. The bias add is an ordinary `VADD` instruction. |
| "There is no separate thing called a DMA controller." | The DMA engines only move data. The **program** decides what to move (`DMARD` / `DMAWR` / `DMAWAIT`), so tiling a large matrix is just a loop. |
| The brief asks for a programmable ISA, not a fixed function | Added Instruction Memory, Control Unit, register files and a 41-instruction ISA. |
| INT8 is too coarse for LMS weights and step size | 16-bit Q1.15 elements with 48-bit accumulators |
| Four HP ports are not needed (HP0/HP1 and HP2/HP3 share DDR ports) | One 64-bit HP port; AXI reads and writes already run in parallel |

Full reasoning, including smaller corrections: [docs/Design_Decisions.md](docs/Design_Decisions.md).

---

## 8. Performance estimates

*These are hand estimates, not measurements. They will be replaced by simulation and hardware results (CYCLES register).*

| Kernel | Estimate |
|---|---|
| LMS noise canceller, 8 taps | 9 instructions per sample, about 20–25 cycles per sample in version 1 (no forwarding) → about 4 million samples/s at 100 MHz. 48 kHz audio needs 48,000 samples/s. |
| 8×8 matrix multiply (512 multiply-adds) | About 120 cycles (the ideal for 8 lanes is 64) |
| 256-element dot product | 32 × `VMAC` + 1 × `VRSUM`, compared with 256 sequential multiply-adds on one core |

---

## 9. Status and roadmap

- [x] Review of the original accelerator concept, and lecturer feedback
- [x] Revised architecture (block diagram v2 / v2_2)
- [x] Complete ISA specification (41 instructions, encodings, register map, exceptions)
- [x] Mapping of the LMS noise canceller onto the ISA
- [ ] Python golden model (instruction-set simulator) and assembler
- [ ] RTL: PE, register files, Local Data Memory banks, reduction tree
- [ ] RTL: Control Unit (fetch, decode, scoreboard, LOOP, DMA issue)
- [ ] Simulation against the golden model and MATLAB LMS results
- [ ] Vivado block design on the Zybo Z7-10, timing closure at 100 MHz, resource report
- [ ] C driver and demo: SIMD processor vs ARM-only LMS noise cancellation
- [ ] Optimisations (forwarding, lane-count sweep N = 2/4/8/16) and final report

---

## 10. Repository layout

```
.
├── README.md                        ← this file
├── diagrams/
│   ├── SIMD_Processor_Architecture_v2_2.drawio(.png)   ← current architecture
│   └── archive/                     ← v1 accelerator and first v2 draft
├── docs/
│   ├── ISA_Specification.md         ← complete ISA
│   ├── SIMD_Processor_ISA_Specification.docx
│   ├── Architecture.md              ← every block, term and data movement explained
│   ├── Design_Decisions.md          ← v1 → v2, lecturer feedback, corrections
│   ├── Application_LMS_Noise_Cancellation.md
│   └── Presentation_Slides.md       ← ISA presentation content
├── sw/
│   ├── asm/                         ← example programs in the SIMD assembly language
│   └── driver/simd_regs.h           ← draft ARM-side register map
└── rtl/
    ├── README.md                    ← planned RTL modules
    └── third_party/axis-systolic-array/ext/   ← Alex Forencich AXI / AXIS modules (MIT)
```

---

## 11. Third-party IP and credits

- **Alex Forencich – verilog-axi and verilog-axis** (MIT licence): AXI DMA read/write engines, AXI-Stream width adapter, AXI-Lite register interface, and AXI crossbar / register slices. These are the blue blocks in the diagram. The copies in [rtl/third_party/axis-systolic-array/ext](rtl/third_party/axis-systolic-array/ext) are modified versions (active-low reset, packed descriptor ports) from the *axis-systolic-array* reference project. Original licence headers are kept in every file. See [rtl/third_party/README.md](rtl/third_party/README.md).
- Architecture, ISA and documentation in this repository: R. P. D. D. H. Ranaweera.

---

## 12. References

1. D. Jain and P. Beniwal, "Review Paper on Noise Cancellation using Adaptive Filters," *International Journal of Engineering Research & Technology (IJERT)*, vol. 11, no. 01, pp. 241–244, Jan. 2022, paper ID IJERTV11IS010103 (CC BY 4.0).
2. B. Widrow and M. E. Hoff, "Adaptive switching circuits," *IRE WESCON Convention Record*, 1960.
3. A. Forencich, *verilog-axi*: https://github.com/alexforencich/verilog-axi and *verilog-axis*: https://github.com/alexforencich/verilog-axis
4. AMD/Xilinx, *7 Series DSP48E1 Slice User Guide* (UG479).
5. AMD/Xilinx, *Zynq-7000 SoC Technical Reference Manual* (UG585).
6. Digilent, *Zybo Z7 Reference Manual*.
7. EN4021 Advanced Digital Systems, *ADS Project 2026* brief, University of Moratuwa (course material, not included in this repository).

---

**Author:** R. P. D. D. H. Ranaweera (220511N), Department of Electronic and Telecommunication Engineering, University of Moratuwa.
