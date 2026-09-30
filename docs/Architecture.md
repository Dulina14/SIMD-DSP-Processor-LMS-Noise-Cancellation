# Architecture Explained

This document explains every block of the SIMD processor in plain language: what each term means, where each piece of data is stored, and from where to where it moves. The diagram is [../diagrams/SIMD_Processor_Architecture_v2_2.drawio.png](../diagrams/SIMD_Processor_Architecture_v2_2.drawio.png).

## 1. Terms used in this project

| Term | Exact meaning | Block in the diagram |
|---|---|---|
| **Element** | One 16-bit number. The basic unit of data. | Anywhere |
| **Vector register** (v0–v15) | A row of **8 elements**. `v3[2]` means element 2 of v3. | Vector Register File |
| **Vector Register File** | The block that holds all 16 vector registers | Vector Register File |
| **Lane** | Column position 0–7. Lane 2 always uses element 2 of every vector register and is served by PE 2. | SIMD Lanes |
| **PE (processing element)** | The arithmetic unit of one lane (add, subtract, multiply, multiply-accumulate) | SIMD Lanes (PE 0 … PE 7) |
| **Scalar register** (s0–s15) | Holds **one** 32-bit number. s0 always reads as 0. | Scalar Register File |
| **Local Data Memory (DMEM)** | The on-chip working memory: **16,384 locations**, each holding one element | Local Data Memory |
| **DMEM location / DMEM address** | One place in DMEM, numbered 0 to 16,383 | Local Data Memory |
| **DMEM row** | 8 neighbouring DMEM locations starting at an address divisible by 8 (0–7, 8–15, …). One `VLD` moves one DMEM row. | Local Data Memory |
| **BRAM (Block RAM)** | A ready-made memory block built into the FPGA chip (not made of flip-flops). The Zynq-7010 has 60 of them, 36 Kbit each. | Inside Local Data Memory and Instruction Memory |
| **Bank** | One of the 8 BRAMs that together form DMEM. Bank k feeds lane k. | Inside Local Data Memory |
| **Buffer A / Buffer B** | Two **address ranges inside DMEM** (not separate memories) used for double buffering | Inside Local Data Memory |
| **Accumulator** (acc[0]–acc[7]) | A 48-bit running total inside each PE's DSP48E1 | Inside each PE |
| **DDR** | The 1 GB DDR3 DRAM chip on the Zybo board, outside the FPGA, where the ARM keeps its data | DDR3 |

## 2. What each storage block is built from

| Block | Size | Built from | Why |
|---|---|---|---|
| Vector Register File | 16 × 8 × 16 bits = 2,048 bits | Flip-flops or LUT-RAM | Small, and needs 2 reads + 1 write every cycle |
| Scalar Register File | 16 × 32 bits = 512 bits | Flip-flops or LUT-RAM | Very small |
| Accumulators | 8 × 48 bits | The P register inside each DSP48E1 | Already built into the DSP slice |
| Instruction Memory | 1,024 × 32 bits | 1 BRAM | Medium-sized memory |
| Local Data Memory | 16,384 × 16 bits = 32 KB | **8 BRAMs** (8 banks × 2,048 elements) | 262,144 bits: far more than the ~35,200 flip-flops in the whole Zynq-7010 |
| DDR3 | 1 GB | DRAM chip on the board | Huge but slow; reached only through the DMA |

Three kinds of memory, from smallest/fastest to biggest/slowest:

1. **Flip-flops:** a few thousand bits, inside the FPGA, read instantly.
2. **BRAM:** tens of KB, inside the FPGA, one element per port per clock.
3. **DRAM (DDR3):** 1 GB, outside the FPGA, slow, reached through the DMA.

## 3. The Vector Register File as a table

```
Vector Register File (16 rows × 8 columns = 128 elements)

            lane0  lane1  lane2  lane3  lane4  lane5  lane6  lane7
   v0   →  [  .      .      .      .      .      .      .      .  ]
   v1   →  [  .      .      .      .      .      .      .      .  ]
   ...
   v15  →  [  .      .      .      .      .      .      .      .  ]
```

Each **row** is one vector register. Each **column** belongs to one lane, and PE k only reads and writes column k.

**Why 16 vector registers?**

- The 8×8 matrix-multiply program needs 11: v0–v7 hold the rows of X, v8 the current row of K, v9 the result and v10 the bias row. Eight registers would not be enough.
- 16 registers need exactly 4-bit register fields, which fit the 32-bit instruction format.
- The cost is tiny: 2,048 bits.

## 4. Local Data Memory, banks and buffers

DMEM is **8 BRAMs placed side by side**. DMEM addresses are dealt out across them like playing cards: bank = address mod 8.

```
          bank0  bank1  bank2  bank3  bank4  bank5  bank6  bank7
row 0:      0      1      2      3      4      5      6      7     ← DMEM addresses
row 1:      8      9     10     11     12     13     14     15
row 2:     16     17     18     19     20     21     22     23
...
row 2047: 16376  …                                          16383
   │        │      │      │      │      │      │      │
 lane 0   lane 1 lane 2 lane 3 lane 4 lane 5 lane 6 lane 7
```

- **Row load (`VLD`)**, e.g. addresses 16–23: each of the 8 banks gives one element in the **same clock cycle**, so it takes 1 cycle.
- **Column load (`VLDS`)**, e.g. addresses 0, 8, 16, …, 56: all of them are in **bank 0**, which can give only one element per cycle, so it takes 8 cycles (a *bank conflict*). It is better to store matrices already transposed so the needed columns become rows.
- **Why `VLD` addresses must be a multiple of 8:** bank k is wired straight to lane k. From address 17, the element in bank 1 would need to go to lane 0, which needs an extra rotate circuit that version 1 does not have.

**Buffer A and Buffer B** (the program chooses the split; this is the suggested one):

| Buffer | DMEM addresses | Size |
|---|---|---|
| Buffer A | 0 – 8,191 | 8,192 elements = 16 KB |
| Buffer B | 8,192 – 16,383 | 8,192 elements = 16 KB |

Each BRAM has **two ports**, so the DMA can write the next tile into Buffer B through one port while the PEs read the current tile from Buffer A through the other, in the same cycle. After each tile the program swaps the roles by changing addresses. This hides the DMA transfer time behind the compute time.

## 5. Every data movement: from where to where

| Instruction | From | To | Amount |
|---|---|---|---|
| `DMARD` | DDR | Local Data Memory | A whole block |
| `VLD` | Local Data Memory (one DMEM row) | One vector register | 8 elements |
| `VADD`, `VMUL`, … | Vector registers → PEs | A vector register | 8 elements |
| `VMAC`, `VEMAC`, … | Vector registers → PEs | Accumulators (inside the PEs) | 8 totals |
| `VRDACC` | Accumulators | A vector register | 8 elements |
| `VDOT`, `VRSUM` | PEs → reduction adder tree | One scalar register | 1 number |
| `VST` | One vector register | Local Data Memory (one DMEM row) | 8 elements |
| `SLD` | Local Data Memory (one location) | One scalar register | 1 element |
| `SST` | One scalar register | Local Data Memory (one location) | 1 element |
| `SOUT` | One scalar register | RESULT register (read by the ARM) | 1 number |
| `DMAWR` | Local Data Memory | DDR | A whole block |

**Worked example: `VLD v1, [s5]` with s5 = 16**

1. The Control Unit reads scalar register **s5** in the Scalar Register File. It holds **16**.
2. It asks Local Data Memory for the DMEM row starting at **address 16** (addresses 16–23).
3. Those 8 addresses sit in bank 0 … bank 7, one per bank, so all 8 banks answer in the same clock cycle.
4. Bank 0's element goes into `v1[0]`, bank 1's into `v1[1]`, … bank 7's into `v1[7]`.

## 6. Which blocks each instruction group uses

| Group | Main blocks |
|---|---|
| Scalar arithmetic and shifts (`SADD`, `SSUB`, `SADDI`, `SMUL`, `SSRA`, `SSLL`) | Scalar Register File + **Scalar ALU** |
| Load constant (`SLI`, `SLUI`) | Scalar Register File only (the number is inside the instruction) |
| Scalar memory (`SLD`, `SST`) | Scalar Register File + **Local Data Memory** |
| System (`NOP`, `HALT`, `SOUT`) | Control Unit (+ Control/Status Regs for `HALT` and `SOUT`) |
| Vector memory (`VLD`, `VST`, `VLDS`, `VSTS`) | Scalar Register File (address) + Local Data Memory + Vector Register File |
| Vector arithmetic (`VADD` … `VPERM`) | Vector Register File + SIMD Lanes (+ Scalar Register File for `VS…` instructions) |
| Multiply-accumulate (`VMAC` …) | Vector Register File + SIMD Lanes (accumulators) |
| Reduction (`VDOT`, `VRSUM`) | SIMD Lanes + reduction adder tree → Scalar Register File |
| DMA (`DMARD`, `DMAWR`, `DMAWAIT`) | Scalar Register File (addresses, length) → Control Unit → DMA engines |

The same number means different things depending on the instruction: `SLI s5, 100` treats 100 as a **value**, `SLD s1, [s5]` treats it as a **DMEM address**, and `DMARD s2, s5, s8` treats s2 as a **DDR address**. The opcode decides which address space a register's number belongs to.

## 7. Multiply-accumulate and the reduction tree

- **MAC adds within one lane, over time.** Each PE keeps its own running total in its 48-bit accumulator. The accumulator keeps full precision in the middle of a sum (for example +0.6 + 0.6 − 0.7 = 0.5 is computed correctly, while a 16-bit running total would clamp 1.2 to 0.99997 and end at 0.29997).
- **The reduction adder tree adds across lanes, at one moment.** A dot product leaves 8 partial results in 8 different PEs, and no PE can see another's value. The tree adds them in log2(8) = 3 pipelined stages (7 adders) and writes one number into a scalar register.
- **They work together on long vectors:** a 256-element dot product is 32 × `VMAC` (each lane sums its share) followed by 1 × `VRSUM` (the tree combines the 8 partial sums).
