# ISA Presentation: Slide Content

Six slides (plus a title slide). Instructions used by the LMS noise canceller are marked ★.

## Slide 1: Target application, LMS Adaptive Noise Cancellation

*(Fig. 1 of the IJERT paper.)*

| Signal | Meaning |
|---|---|
| d(n) = s(n) + noise | Primary input: the wanted signal plus noise |
| u(n) | Reference noise (related to the noise in d(n)) |
| y(n) | Adaptive filter output, an estimate of the noise |
| e(n) = d(n) − y(n) | Error = the system output ≈ the clean signal s(n) |

Per sample (L = 8 taps): x(n) = [u(n) … u(n−7)] · y(n) = wᵀx(n) · e(n) = d(n) − y(n) · w(n+1) = w(n) + 2μ·e(n)·x(n)

Why SIMD fits: about 33 operations per sample; with 8 lanes all 8 weights sit in one vector register, so this becomes 9 instructions per sample.

## Slide 2: ISA at a glance

| Feature | Value |
|---|---|
| Lanes (N) | 8 (a parameter: 2–16) |
| Number format | 16-bit Q1.15, 48-bit accumulators |
| Instructions | 41, 32 bits, 4 formats (R, I, M, B) |
| Vector registers | v0–v15, 8 elements each |
| Scalar registers | s0–s15, 32-bit (s0 = 0) |
| Instruction Memory | 1,024 instructions (1 BRAM) |
| Local Data Memory | 16,384 elements = 32 KB (8 BRAMs), Buffer A / Buffer B |

Responses to feedback: no separate accumulator (inside each DSP48E1); no separate DMA controller (the program issues `DMARD` / `DMAWR`).

## Slide 3: Complete instruction set

| Group | Instructions |
|---|---|
| System and scalar (13) | NOP, HALT★, SOUT, SLI★, SLUI, SADD★, SSUB★, SMUL★, SADDI, SSRA, SSLL, SLD★, SST★ |
| Control (5) | BEQ, BNE, BLT, JMP, LOOP★ |
| Vector memory (4) | VLD, VST, VLDS, VSTS |
| Vector arithmetic (8) | VADD★, VSUB, VMUL, VSADD, VSMUL★, VBCAST★, VSLIDE★, VPERM |
| Multiply-accumulate (6) | VACLR, VMAC, VMSU, VSMAC, VEMAC, VRDACC (filters longer than 8 taps) |
| Reduction (2) | VDOT★, VRSUM (filters longer than 8 taps) |
| DMA (3) | DMARD★, DMAWR★, DMAWAIT★ |

16 of the 41 instructions run the whole noise canceller; the rest cover the other operations in the brief.

## Slide 4: Mapping LMS onto the ISA

See the table in [Application_LMS_Noise_Cancellation.md](Application_LMS_Noise_Cancellation.md#3-mapping-onto-the-isa-one-sample).

## Slide 5: The complete program

See [../sw/asm/lms_anc.s](../sw/asm/lms_anc.s) and the DMEM layout in the application document.

## Slide 6: System flow and performance

1. ARM writes the program, puts u(n) and d(n) in DDR, flushes the cache.
2. ARM writes ARG1–4 and ARG13 (2μ), sets START.
3. `DMARD`: DDR → Local Data Memory via HP0.
4. LMS loop over all samples.
5. `DMAWR`: e(n) → DDR; `HALT` → interrupt.
6. ARM invalidates the cache and reads e(n) and CYCLES.

Estimates (not measured): 9 instructions and about 20–25 cycles per sample, about 4 million samples/s at 100 MHz, compared with 48,000 samples/s needed for audio.
