# SIMD Processor ISA Specification (v0.1)

EN4021 Advanced Digital Systems · R. P. D. D. H. Ranaweera · Draft v0.1 (September 2026)

## 1. Overview

The processor is a load/store SIMD machine with 41 fixed-length 32-bit instructions. One instruction drives all N lanes at once. The ARM Cortex-A9 writes the program into Instruction Memory, passes arguments through registers, and starts it. The program moves its own data with DMA instructions and raises an interrupt when it halts.

| Parameter | Default | Notes |
|---|---|---|
| Lanes (N) | 8 | Parameter; any power of 2 from 2 to 16 |
| Element width (W) | 16 bits | Signed, Q1.15 fixed-point (or plain INT16 with shift = 0) |
| Instruction width | 32 bits | 4 formats (R, I, M, B) |
| Vector registers | 16 × (N × 16 bits) | v0–v15 |
| Scalar registers | 16 × 32 bits | s0 is always 0 |
| Lane accumulators | N × 48 bits | Inside each DSP48E1 slice |
| Instruction Memory | 1,024 instructions (4 KB) | Written by the ARM over AXI-Lite |
| Local Data Memory | 16,384 elements (32 KB) | N banks, one per lane |
| Target clock | 100 MHz | Zybo Z7-10 (Zynq-7010) |

**Design choices**

- **No separate accumulator block.** Each lane's running sum lives in the accumulator register already built into its DSP48E1 slice. The bias add (Y = K·X + A) is an ordinary `VADD`.
- **No separate "DMA controller".** The DMA engines only move data. The program decides what to move, with `DMARD`, `DMAWR` and `DMAWAIT`, so tiling is just a loop in the program.
- **Throughput features:** zero-overhead hardware loops, post-increment addressing, a pipelined reduction tree, and DMA that runs in the background while the lanes compute.

## 2. Programmer's model

| Storage | Size | What it holds | Who writes it |
|---|---|---|---|
| Vector registers v0–v15 | N × 16 bits each | One row of N elements (lane i uses element i) | Vector instructions |
| Scalar registers s0–s15 | 32 bits each | Addresses, loop counts, single Q1.15 values, dot-product results | Scalar instructions; s1–s15 are preset from ARG1–ARG15 at START |
| Lane accumulators acc[0..N−1] | 48 bits each | Running sums for multiply-accumulate | MAC instructions only |
| Program counter (PC) | 10 bits | Address of the next instruction | Control Unit; starts at PC_START |
| Instruction Memory (IMEM) | 1,024 × 32 bits | The program | ARM over AXI-Lite (read-only to the program) |
| Local Data Memory (DMEM) | 16,384 × 16 bits | Data tiles, double buffers, results | `VST` / `SST`, and DMA reads from DDR |

**Addressing rules**

- DMEM addresses count **elements** (16-bit), not bytes.
- DMEM is split into N banks. Element *e* is in bank *e* mod N, at row *e* / N. A row load reads all N banks in one cycle.
- `VLD` / `VST` addresses must be a multiple of N, otherwise the processor raises a misaligned exception.
- Post-increment `[sX]+` adds N after a vector access and 1 after a scalar access.
- DDR addresses are 32-bit byte addresses held in scalar registers. Only DMA instructions use them.

## 3. Data types and arithmetic

Every vector element is a signed 16-bit number, usually read as Q1.15: 1 sign bit and 15 fraction bits, so the range is −1.0 to +0.99997. Integer programs use the same hardware with shift = 0.

| Format | Bits | Where | Example |
|---|---|---|---|
| Q1.15 element | 16 | Vector lanes, DMEM | 0.5 = 0x4000, −0.25 = 0xE000 |
| Q2.30 product | 32 | Output of one multiply | 0.5 × 0.5 = 0x1000_0000 (0.25) |
| Accumulator | 48 | acc[i] in each DSP48E1 | Holds up to 2^17 products without overflow |
| Scalar | 32 | s-registers | Addresses and counts (integers), or Q17.15 results |

Multiply-type instructions take a 5-bit shift field **sh** that moves the result back to the element format. For Q1.15 data, sh = 15.

```
acc[i] ← acc[i] + a[i] · b[i]
y[i]   = sat16( (acc[i] + 2^(sh−1)) >> sh )
```

- **Rounding:** round half up (add 2^(sh−1) before the shift). No rounding when sh = 0.
- **Saturation:** results that don't fit are clamped to the largest or smallest value, not wrapped. Any clamp sets the sticky STATUS.SAT bit.
- **Scalar used as a vector operand** (`VSMUL`, `VSMAC`, `VSADD`, `VBCAST`, `VSLIDE`): it is saturated to 16 bits, then sent to every lane.

## 4. Instruction formats and encoding

All instructions are 32 bits with a 6-bit opcode in bits [31:26]. Register fields are always 4 bits and sit in the same place in every format, so the decoder can read registers before it knows the instruction type.

| Format | Bit layout | Used by |
|---|---|---|
| R | op[31:26] · d[25:22] · a[21:18] · b[17:14] · c[13:10] · sh[9:5] · m[4:0] | Vector/scalar ALU, MAC, reduction, strided memory, DMA |
| I | op[31:26] · d[25:22] · a[21:18] · imm18[17:0] (signed) | Immediates, LOOP, SOUT, DMAWAIT |
| M | op[31:26] · d[25:22] · a[21:18] · p[17] · off17[16:0] (signed) | VLD, VST, SLD, SST |
| B | op[31:26] · a[25:22] · b[21:18] · off18[17:0] (signed) | BEQ, BNE, BLT, JMP |

**Field meanings**

- **d** is the destination register. For stores (`VST`, `SST`) it is the register being stored.
- **a**, **b** are source registers. For memory and DMA, **a** holds the base address.
- **c** is a third operand: the DMA length register, or the lane index for `VEMAC`.
- **sh** is the right-shift after a multiply (15 for Q1.15).
- **m[0] = Z** ("zero first"): a MAC with Z = 1 starts a new sum (acc = a·b) instead of adding to the old one. The other m bits are reserved and must be 0.
- **p = 1** means post-increment: the base register goes up by N (vector) or 1 (scalar) after the access.
- Branch offsets count instructions, relative to the next instruction (PC + 1).

**Encoding examples**

| Assembly | Hex | Fields |
|---|---|---|
| `VADD v3, v1, v2` | 0x80C48000 | op=0x20, d=3, a=1, b=2 |
| `VLD v1, [s5]+` | 0x60560000 | op=0x18, d=1, a=5, p=1, off=0 |
| `VDOT s11, v1, v2, 15` | 0xC2C481E0 | op=0x30, d=11, a=1, b=2, sh=15 |
| `VEMAC.Z v0, v8, 3` | 0xB0020C01 | op=0x2C, a=0, b=8, c=3, Z=1 |
| `LOOP s9, 4` | 0x50240004 | op=0x14, a=9, imm=4 |

## 5. Instruction set

There are 41 instructions in 8 groups. In the tables, i runs over all lanes 0 to N−1, and sat() means saturate (Section 3).

### 5.1 System and scalar

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `NOP` | 0x00 | — | Nothing |
| `HALT` | 0x01 | — | Stop; set STATUS.DONE; raise interrupt |
| `SOUT sa, k` | 0x02 | I | RESULT[k] ← sa (k = 0–7, readable by the ARM) |
| `SLI sd, imm` | 0x04 | I | sd ← sign-extend(imm18) |
| `SLUI sd, imm` | 0x05 | I | sd[31:16] ← imm[15:0] (low half kept; builds 32-bit addresses) |
| `SADD sd, sa, sb` | 0x06 | R | sd ← sa + sb |
| `SSUB sd, sa, sb` | 0x07 | R | sd ← sa − sb |
| `SMUL sd, sa, sb, sh` | 0x08 | R | sd ← round(sat16(sa) × sat16(sb) ≫ sh) |
| `SADDI sd, sa, imm` | 0x09 | I | sd ← sa + imm18 |
| `SSRA sd, sa, sh` | 0x0A | R | sd ← sa ≫ sh (arithmetic) |
| `SSLL sd, sa, sh` | 0x0B | R | sd ← sa ≪ sh |
| `SLD sd, [sa+off]` | 0x0C | M | sd ← sign-extend(DMEM[sa+off]); if p: sa ← sa + 1 |
| `SST sd, [sa+off]` | 0x0D | M | DMEM[sa+off] ← sat16(sd); if p: sa ← sa + 1 |

### 5.2 Control

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `BEQ sa, sb, off` | 0x10 | B | If sa = sb: PC ← PC + 1 + off |
| `BNE sa, sb, off` | 0x11 | B | If sa ≠ sb: PC ← PC + 1 + off |
| `BLT sa, sb, off` | 0x12 | B | If sa < sb (signed): PC ← PC + 1 + off |
| `JMP off` | 0x13 | B | PC ← PC + 1 + off |
| `LOOP sa, len` | 0x14 | I | Repeat the next len instructions sa times, with no branch cost. Up to 2 nested loops. |

### 5.3 Vector memory

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `VLD vd, [sa+off]` | 0x18 | M | vd[i] ← DMEM[sa+off+i]; if p: sa ← sa + N |
| `VST vd, [sa+off]` | 0x19 | M | DMEM[sa+off+i] ← vd[i]; if p: sa ← sa + N |
| `VLDS vd, [sa], sb` | 0x1A | R | vd[i] ← DMEM[sa + i·sb] (strided load, e.g. a column) |
| `VSTS vd, [sa], sb` | 0x1B | R | DMEM[sa + i·sb] ← vd[i] (strided store, used for transpose) |

### 5.4 Vector arithmetic (element-wise)

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `VADD vd, va, vb` | 0x20 | R | vd[i] ← sat(va[i] + vb[i]) |
| `VSUB vd, va, vb` | 0x21 | R | vd[i] ← sat(va[i] − vb[i]) |
| `VMUL vd, va, vb, sh` | 0x22 | R | vd[i] ← sat(round(va[i] × vb[i] ≫ sh)) |
| `VSADD vd, va, sb` | 0x23 | R | vd[i] ← sat(va[i] + sb) |
| `VSMUL vd, va, sb, sh` | 0x24 | R | vd[i] ← sat(round(va[i] × sb ≫ sh)) (scale a vector) |
| `VBCAST vd, sa` | 0x25 | R | vd[i] ← sa (same value in every lane) |
| `VSLIDE vd, va, sb` | 0x26 | R | vd[0] ← sb; vd[i] ← va[i−1] for i ≥ 1 (filter delay line) |
| `VPERM vd, va, vb` | 0x27 | R | vd[i] ← va[vb[i] mod N] (any lane shuffle) |

### 5.5 Multiply-accumulate (lane accumulators)

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `VACLR` | 0x28 | R | acc[i] ← 0 |
| `VMAC[.Z] va, vb` | 0x29 | R | acc[i] ← acc[i] + va[i] × vb[i] |
| `VMSU[.Z] va, vb` | 0x2A | R | acc[i] ← acc[i] − va[i] × vb[i] |
| `VSMAC[.Z] va, sb` | 0x2B | R | acc[i] ← acc[i] + va[i] × sb |
| `VEMAC[.Z] va, vb, c` | 0x2C | R | acc[i] ← acc[i] + va[i] × vb[c] (lane c of vb sent to all lanes) |
| `VRDACC vd, sh` | 0x2D | R | vd[i] ← sat16(round(acc[i] ≫ sh)) |

With `.Z` (m[0] = 1), the old sum is dropped first, so acc[i] ← the new product.

### 5.6 Reduction (uses the adder tree)

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `VDOT sd, va, vb, sh` | 0x30 | R | sd ← sat32(round(Σ va[i] × vb[i] ≫ sh)) (short dot product) |
| `VRSUM sd, sh` | 0x31 | R | sd ← sat32(round(Σ acc[i] ≫ sh)) (finish a long dot product) |

### 5.7 DMA

| Instruction | Op | Fmt | Operation |
|---|---|---|---|
| `DMARD sa, sb, sc` | 0x38 | R | Start copying sc bytes from DDR[sa] to DMEM[sb]. Does not wait. |
| `DMAWR sa, sb, sc` | 0x39 | R | Start copying sc bytes from DMEM[sb] to DDR[sa]. Does not wait. |
| `DMAWAIT k` | 0x3A | I | Stall until all reads (k bit 0) and/or writes (k bit 1) have finished |

### 5.8 Pseudo-instructions (assembler shortcuts)

| Write | Assembles to |
|---|---|
| `VMOV vd, va` | `VSADD vd, va, s0` |
| `VCLR vd` | `VBCAST vd, s0` |
| `SMOV sd, sa` | `SADD sd, sa, s0` |

## 6. Execution behaviour

The core issues one instruction per clock, in order, through a 5-stage pipeline. The two execute stages map directly onto the DSP48E1's internal multiply register (M) and accumulate register (P).

```mermaid
flowchart LR
  IF["IF<br/>read IMEM"] --> ID["ID<br/>decode, read regs,<br/>check scoreboard"]
  ID --> EX1["EX1<br/>DSP multiply (M reg)<br/>DMEM address"]
  EX1 --> EX2["EX2<br/>DSP add / accumulate (P reg)<br/>DMEM data returns"]
  EX2 --> WB["WB<br/>round, saturate,<br/>write register"]
  EX1 --> RT["Reduction tree<br/>log2 N stages"]
  RT --> WB
```

| Instruction type | Issue rate | Result ready after |
|---|---|---|
| Scalar / vector add, sub, shift, move | 1 per cycle | 3 cycles |
| Multiply (`VMUL`, `VSMUL`, `SMUL`) | 1 per cycle | 3 cycles |
| MAC into the accumulator | 1 per cycle | Back-to-back MACs don't stall (the P register feeds back inside the DSP) |
| `VLD`, `SLD` | 1 per cycle | 3 cycles |
| `VLDS`, `VSTS` (strided) | Up to N cycles each | Lanes can hit the same bank, so accesses are done one at a time |
| `VDOT`, `VRSUM` | 1 per cycle | 3 + log2 N cycles (6 for N = 8) |
| Taken branch | — | 1 bubble (resolved in ID) |
| `LOOP` | — | 0 cycles per iteration |
| `DMARD`, `DMAWR` | 1 per cycle, until the 4-entry queue is full | Runs in the background |

**Hazards**

- **Register hazards:** a scoreboard stalls an instruction in ID until its source registers are ready. Version 1 has no forwarding. Adding forwarding is a planned, measured speed-up.
- **Memory order:** loads and stores go through DMEM in program order, so a load always sees an earlier store.
- **DMA vs compute:** hardware does **not** check this. The program must run `DMAWAIT` before touching a buffer that a DMA is still filling or emptying. This is what makes double buffering possible.

**Exceptions**

On an exception the core stops, sets STATUS.ERROR, records ERR_CODE and ERR_PC, and raises the interrupt (if IRQ_EN = 1).

| Code | Name | Cause |
|---|---|---|
| 1 | ILLEGAL_OP | Unknown opcode or non-zero reserved bits |
| 2 | MISALIGNED | `VLD`/`VST` address not a multiple of N; DMA DDR address not 16-byte aligned; DMA length not a multiple of 2N bytes; DMA local address not a multiple of N |
| 3 | DMEM_RANGE | Local address outside 0–16,383 |
| 4 | IMEM_RANGE | PC runs past the end of Instruction Memory |
| 5 | DMA_ERROR | The AXI bus returned SLVERR or DECERR |
| 6 | LOOP_DEPTH | More than 2 nested `LOOP`s |

Saturation is not an exception. It only sets the sticky STATUS.SAT bit.

## 7. ARM interface

The ARM sees the processor as one AXI-Lite slave on M_AXI_GP0 (base address set in the Vivado Address Editor, for example 0x43C0_0000). Data moves through S_AXI_HP0 (64-bit) using Alex Forencich's `axi_dma_rd` and `axi_dma_wr`.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| 0x000 | CTRL | RW | bit 0 START (write 1, clears itself) · bit 1 SOFT_RESET · bit 2 IRQ_EN |
| 0x004 | STATUS | R / W1C | bit 0 BUSY (read-only) · bit 1 DONE · bit 2 ERROR · bit 3 SAT (write 1 to clear) |
| 0x008 | ERR_CODE | RO | Exception code (Section 6) |
| 0x00C | ERR_PC | RO | PC of the instruction that failed |
| 0x010 | PC_START | RW | First instruction to run |
| 0x014 | CYCLES | RO | Clock cycles from START to HALT (for benchmarks) |
| 0x018 | INSTRS | RO | Instructions completed |
| 0x01C | HW_PARAMS | RO | [7:0] N · [15:8] W · [23:16] log2 DMEM depth · [31:24] log2 IMEM depth |
| 0x044–0x07C | ARG1–ARG15 | RW | Copied into s1–s15 at START (ARGk at 0x040 + 4k) |
| 0x080–0x09C | RESULT0–7 | RO | Written by `SOUT` (RESULTk at 0x080 + 4k) |
| 0x1000–0x1FFF | IMEM | WO | Instruction k at 0x1000 + 4k |

**Run sequence (C driver)**

1. Write the program into the IMEM window. This only needs doing once.
2. Put the input data in DDR, then call `Xil_DCacheFlushRange` on it so the DMA sees it.
3. Write the DDR addresses and sizes into ARG1–ARG15, and set PC_START.
4. Write CTRL = IRQ_EN | START.
5. In the interrupt handler, read STATUS. On DONE, call `Xil_DCacheInvalidateRange` on the output buffer, then read the outputs, RESULT registers and CYCLES. On ERROR, read ERR_CODE and ERR_PC. Write 1 to clear the bit.

**DMA rules**

- Each `DMARD`/`DMAWR` becomes one descriptor (address, length) for the DMA. Up to 4 can wait in each direction's queue.
- The DDR address must be 16-byte aligned, the length a multiple of 2N bytes (one DMEM row), and the local address a multiple of N.
- Each DMA copies one continuous block. The ARM therefore stores large matrices **tile by tile** (each 8×8 tile continuous), so one tile is one DMA.

## 8. Example programs

Four example programs are in [`sw/asm/`](../sw/asm): [vector add](../sw/asm/vector_add.s), [long dot product](../sw/asm/dot_product.s), [8×8 matrix multiply](../sw/asm/matmul_8x8.s) and [LMS noise canceller](../sw/asm/lms_anc.s). All use N = 8 and Q1.15, and each one's arguments arrive in s1–s4 (and s13) from the ARM.

## 9. Coverage of the required operations

| Category | Required operation | How it is done |
|---|---|---|
| Scalar | Add, subtract, multiply | `SADD`, `SSUB`, `SMUL` |
| Vector | Add, subtract | `VADD`, `VSUB` |
| Vector | Scalar multiplication | `VSMUL` |
| Vector | Element-wise multiplication | `VMUL` |
| Vector | Dot product | `VDOT` (8 elements); `VMAC` loop + `VRSUM` (longer) |
| Vector | Cross product (3-D) | 4 × `VPERM` (yzx / zxy shuffles), `VMAC.Z`, `VMSU`, `VRDACC` |
| Matrix | Add, subtract | `VADD` / `VSUB` per row in a `LOOP` |
| Matrix | Scalar multiplication | `VSMUL` per row |
| Matrix | Matrix-vector | `VEMAC` × N + `VRDACC` |
| Matrix | Matrix-matrix | `VEMAC` loop ([matmul_8x8.s](../sw/asm/matmul_8x8.s)) |
| Matrix | Transpose | `VLD` a row, then `VSTS` it as a column (stride = row length) |
| Kernels | LMS / RLS, covariance, correlation | Built from the above ([lms_anc.s](../sw/asm/lms_anc.s)) |

**Spec checklist**

- Two or more processing elements: N = 8 lanes, and N is a parameter.
- Coupled with the application processor: AXI-Lite control through M_AXI_GP0, plus an interrupt.
- ARM programs the instructions and the input data: IMEM window, ARG registers, and data in DDR.
- Data shared through main memory using DMA: `DMARD` / `DMAWR` via S_AXI_HP0.
- Instructions programmed through AXI-GP: IMEM at offset 0x1000.
- Interrupt on completion or exception: `HALT` sets DONE, and exceptions set ERROR (Section 6).

## 10. Open decisions

- **Forwarding:** leave it out of version 1 for simpler RTL, then add it as a measured speed-up.
- **Unaligned loads:** version 1 needs `VLD` addresses to be a multiple of N. A rotate network would remove that rule, but costs more LUTs.
- **Memory sizes:** 1,024 instructions and 32 KB of DMEM use about 9 of the 60 BRAM36 blocks. Both can grow if needed.
- **Longer LMS filters (16–32 taps):** the delay line spans several vector registers, which needs one extra instruction to copy a lane into a scalar register (proposed: `VEXT sd, va, c`).
- **Extra instructions:** min/max, absolute value, compare, and a packed INT8 mode (2 values per lane) are possible later additions.
