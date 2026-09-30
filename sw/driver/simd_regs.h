/*
 * simd_regs.h - ARM-side register map for the SIMD processor (draft, untested)
 *
 * Matches docs/ISA_Specification.md, Section 7. The base address is assigned
 * in the Vivado Address Editor; 0x43C00000 is only an example.
 */
#ifndef SIMD_REGS_H
#define SIMD_REGS_H

#include <stdint.h>

#define SIMD_BASE          0x43C00000u
#define SIMD_REG(off)      (*(volatile uint32_t *)(SIMD_BASE + (off)))

/* Register offsets */
#define SIMD_CTRL          0x000u   /* bit0 START, bit1 SOFT_RESET, bit2 IRQ_EN */
#define SIMD_STATUS        0x004u   /* bit0 BUSY, bit1 DONE, bit2 ERROR, bit3 SAT (W1C) */
#define SIMD_ERR_CODE      0x008u
#define SIMD_ERR_PC        0x00Cu
#define SIMD_PC_START      0x010u
#define SIMD_CYCLES        0x014u
#define SIMD_INSTRS        0x018u
#define SIMD_HW_PARAMS     0x01Cu   /* [7:0] N, [15:8] W, [23:16] log2 DMEM, [31:24] log2 IMEM */
#define SIMD_ARG(k)        (0x040u + 4u * (k))   /* k = 1..15, copied into s1..s15 */
#define SIMD_RESULT(k)     (0x080u + 4u * (k))   /* k = 0..7, written by SOUT */
#define SIMD_IMEM(k)       (0x1000u + 4u * (k))  /* instruction k */

/* CTRL bits */
#define SIMD_CTRL_START    (1u << 0)
#define SIMD_CTRL_RESET    (1u << 1)
#define SIMD_CTRL_IRQ_EN   (1u << 2)

/* STATUS bits */
#define SIMD_STATUS_BUSY   (1u << 0)
#define SIMD_STATUS_DONE   (1u << 1)
#define SIMD_STATUS_ERROR  (1u << 2)
#define SIMD_STATUS_SAT    (1u << 3)

/* Copy a program into Instruction Memory (only needed once). */
static inline void simd_load_program(const uint32_t *prog, int n)
{
    for (int k = 0; k < n; k++)
        SIMD_REG(SIMD_IMEM(k)) = prog[k];
}

/* Set an argument register (ARGk -> sk at START). */
static inline void simd_set_arg(int k, uint32_t value)
{
    SIMD_REG(SIMD_ARG(k)) = value;
}

/* Start the program at instruction pc, with the completion interrupt enabled.
 * Flush the data cache over the input buffers (Xil_DCacheFlushRange) first. */
static inline void simd_start(uint32_t pc)
{
    SIMD_REG(SIMD_PC_START) = pc;
    SIMD_REG(SIMD_CTRL)     = SIMD_CTRL_IRQ_EN | SIMD_CTRL_START;
}

/* In the interrupt handler: read the status, then clear DONE / ERROR / SAT.
 * Invalidate the data cache over the output buffers (Xil_DCacheInvalidateRange)
 * before reading results. */
static inline uint32_t simd_ack(void)
{
    uint32_t st = SIMD_REG(SIMD_STATUS);
    SIMD_REG(SIMD_STATUS) = st & (SIMD_STATUS_DONE | SIMD_STATUS_ERROR | SIMD_STATUS_SAT);
    return st;
}

#endif /* SIMD_REGS_H */
