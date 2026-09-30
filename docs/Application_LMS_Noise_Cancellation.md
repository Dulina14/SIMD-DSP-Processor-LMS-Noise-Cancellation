# Application: LMS Adaptive Noise Cancellation

Based on D. Jain and P. Beniwal, "Review Paper on Noise Cancellation using Adaptive Filters", IJERT vol. 11 no. 01, Jan. 2022 (paper ID IJERTV11IS010103).

## 1. The problem

A wanted signal s(n), such as speech, reaches us mixed with noise: **d(n) = s(n) + noise**. A second sensor picks up a **reference noise u(n)** that is related to that noise but contains no speech. An adaptive FIR filter shapes u(n) into **y(n)**, an estimate of the noise, and subtracts it:

**e(n) = d(n) − y(n) ≈ s(n)**

The error e(n) is both the cleaned output and the signal that drives the adaptation. Minimising the power of e(n) minimises the remaining noise, because s(n) is uncorrelated with the noise.

## 2. The LMS algorithm (per sample, L = 8 taps)

| Step | Equation |
|---|---|
| Delay line | x(n) = [u(n), u(n−1), …, u(n−7)] |
| Filter output | y(n) = wᵀ · x(n) = Σ w_k · u(n−k) |
| Error / output | e(n) = d(n) − y(n) |
| Weight update | w(n+1) = w(n) + 2μ · e(n) · x(n) |

The step size μ controls the trade-off: too small converges slowly, too large becomes unstable. In this design the ARM passes **2μ** directly (the factor 2 is folded in), as a Q1.15 value in ARG13. For example μ = 0.01 gives 2μ = 0.02, stored as 655.

## 3. Mapping onto the ISA (one sample)

| Step | Maths | Instruction | Data moves (from → to) | Blocks |
|---|---|---|---|---|
| 1 | Read u(n) | `SLD s10, [s5]+` | Local Data Memory location → s10 | Local Data Memory, Scalar RF |
| 2 | Shift the delay line | `VSLIDE v2, v2, s10` | s10 enters v2[0]; the old elements move up one lane | Scalar RF, Vector RF |
| 3 | y(n) = wᵀx | `VDOT s11, v1, v2, 15` | v1, v2 → 8 PEs multiply → reduction adder tree → s11 | Vector RF, PEs, reduction tree, Scalar RF |
| 4 | Read d(n) | `SLD s12, [s6]+` | Local Data Memory location → s12 | Local Data Memory, Scalar RF |
| 5 | e(n) = d(n) − y(n) | `SSUB s12, s12, s11` | s12, s11 → Scalar ALU → s12 | Scalar RF, Scalar ALU |
| 6 | Save e(n) | `SST s12, [s7]+` | s12 → Local Data Memory location | Scalar RF, Local Data Memory |
| 7 | g = 2μ·e(n) | `SMUL s14, s12, s13, 15` | s12, s13 → Scalar ALU → s14 | Scalar RF, Scalar ALU |
| 8 | g·x | `VSMUL v3, v2, s14, 15` | v2, and s14 sent to all lanes → PEs → v3 | Vector RF, Scalar RF, PEs |
| 9 | w = w + g·x | `VADD v1, v1, v3` | v1, v3 → PEs → v1 | Vector RF, PEs |

What stays in the registers for the whole run: **v1** = the 8 weights, **v2** = the delay line, **s13** = 2μ.

**Delay line with `VSLIDE`:**

```
before:  v2 = [u(n−1), u(n−2), …, u(n−8)]
VSLIDE:  u(n) enters lane 0, u(n−8) falls off the end
after:   v2 = [u(n),   u(n−1), …, u(n−7)]
```

## 4. Local Data Memory layout

| DMEM addresses | Holds |
|---|---|
| 0 – 4,095 | u(n) block (Buffer A) |
| 4,096 – 8,191 | d(n) block (Buffer A) |
| 8,192 – 12,287 | e(n) output (Buffer B) |

The complete program is [../sw/asm/lms_anc.s](../sw/asm/lms_anc.s). It uses 16 of the 41 instructions: `SLI`, `SADD`, `SSUB`, `SMUL`, `SLD`, `SST`, `HALT`, `LOOP`, `VADD`, `VSMUL`, `VBCAST`, `VSLIDE`, `VDOT`, `DMARD`, `DMAWR`, `DMAWAIT`.

## 5. Performance estimate (not yet measured)

| Item | Value |
|---|---|
| Instructions per sample | 9 |
| Cycles per sample, version 1 (no forwarding) | about 20–25, because each step waits for the previous result |
| Samples per second at 100 MHz | about 4 million |
| Needed for 48 kHz audio | 48,000 per second |

Forwarding, and processing two independent channels at once, would reduce the waiting.

## 6. Scaling

- **Longer filters (16 or 32 taps):** the weights take 2–4 vector registers, and the filter output uses `VMAC` + `VRSUM` instead of `VDOT`. The delay line then spans several registers, which needs a lane-to-scalar copy (proposed `VEXT sd, va, c`, not yet in the ISA).
- **Longer signals:** process block by block with double buffering. The DMA fills Buffer B while the loop works on Buffer A.

## 7. Verification plan

1. A MATLAB / Python floating-point LMS model gives the reference e(n) and w(n).
2. A Python Q1.15 golden model of the ISA runs `lms_anc.s` and is compared with the reference.
3. RTL simulation is compared with the golden model sample by sample.
4. On the Zybo, the ARM runs the same data on its own and on the SIMD processor, and compares the outputs and the CYCLES counts.
