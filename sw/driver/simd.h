/*
 * simd.h - bare-metal driver for the EN4021 SIMD processor (Zynq-7010, Zybo Z7-10)
 *
 * The processor is an AXI4-Lite slave at SIMD_BASE (set in the Vivado Address
 * Editor) and an AXI4 master on S_AXI_HP0. Register map: docs/ISA_Specification.md
 * section 7 (also rtl/src/simd_csr.sv).
 *
 * Typical use:
 *     simd_init();
 *     simd_load_program(prog_lms_anc, PROG_LMS_ANC_LEN);
 *     simd_flush(u, sizeof u);  simd_flush(d, sizeof d);   // inputs -> DDR
 *     simd_set_arg(1, (uint32_t)u); ...
 *     simd_run(0);                                         // START
 *     st = simd_wait(1000000);                             // poll or IRQ
 *     simd_invalidate(e, sizeof e);                        // outputs <- DDR
 *
 * Buffers shared with the processor must be 64-byte aligned (SIMD_ALIGNED),
 * and their sizes a multiple of 16 bytes (one DMEM row).
 */
#ifndef SIMD_H
#define SIMD_H

#include <stdint.h>

#ifndef SIMD_BASE
#define SIMD_BASE          0x43C00000u      /* Address Editor: s_axil */
#endif
#define SIMD_IRQ_ID        61u              /* IRQ_F2P[0] on the Zynq-7000 GIC */

/* Register offsets */
#define SIMD_CTRL          0x000u   /* [0] START  [1] SOFT_RESET  [2] IRQ_EN       */
#define SIMD_STATUS        0x004u   /* [0] BUSY [1] DONE [2] ERROR [3] SAT (W1C)    */
#define SIMD_ERR_CODE      0x008u
#define SIMD_ERR_PC        0x00Cu
#define SIMD_PC_START      0x010u
#define SIMD_CYCLES        0x014u
#define SIMD_INSTRS        0x018u
#define SIMD_HW_PARAMS     0x01Cu   /* [7:0] N [15:8] W [23:16] log2 DMEM [31:24] log2 IMEM */
#define SIMD_ARG(k)        (0x040u + 4u * (k))     /* k = 1..15 -> s1..s15 */
#define SIMD_RESULT(k)     (0x080u + 4u * (k))     /* k = 0..7, written by SOUT */
#define SIMD_IMEM(k)       (0x1000u + 4u * (k))    /* instruction k */
#define SIMD_IMEM_WORDS    1024u

#define SIMD_CTRL_START    (1u << 0)
#define SIMD_CTRL_RESET    (1u << 1)
#define SIMD_CTRL_IRQ_EN   (1u << 2)

#define SIMD_ST_BUSY       (1u << 0)
#define SIMD_ST_DONE       (1u << 1)
#define SIMD_ST_ERROR      (1u << 2)
#define SIMD_ST_SAT        (1u << 3)
#define SIMD_ST_TIMEOUT    (1u << 31)       /* driver only: simd_wait gave up */

#define SIMD_ALIGNED       __attribute__((aligned(64)))

/* ------------------------------------------------------------- basics */
uint32_t simd_read(uint32_t off);
void     simd_write(uint32_t off, uint32_t val);

/* Soft reset, then check the hardware parameters. Returns 0 if the block
 * answers with the expected HW_PARAMS (N = 8, W = 16, ...), -1 otherwise. */
int      simd_init(void);
uint32_t simd_hw_params(void);

/* Copy a program into Instruction Memory (only needed when it changes). */
void     simd_load_program(const uint32_t *words, uint32_t n);

void     simd_set_arg(int k, uint32_t value);      /* ARGk -> sk at START */
uint32_t simd_result(int k);                       /* RESULTk (SOUT)      */
uint32_t simd_cycles(void);                        /* clocks of the last run */
uint32_t simd_instrs(void);

/* Start at instruction pc. If use_irq, the interrupt is enabled and
 * simd_wait() sleeps until the handler sees it; otherwise it polls STATUS. */
void     simd_run(uint32_t pc);

/* Wait for DONE or ERROR, at most timeout_us microseconds. Clears the
 * STATUS bits it returns (W1C). Returns the STATUS value seen, or
 * SIMD_ST_TIMEOUT. */
uint32_t simd_wait(uint32_t timeout_us);

/* Print ERR_CODE / ERR_PC as text. */
void     simd_print_error(void);
const char *simd_err_name(uint32_t code);

/* ------------------------------------------------------------ interrupts */
/* Set up the GIC for IRQ_F2P[0] (ID 61, level high). After this, simd_run
 * enables the interrupt and simd_wait sleeps on it. Returns 0 on success. */
int      simd_irq_init(void);
extern volatile uint32_t simd_irq_count;

/* --------------------------------------------------------------- cache */
/* The HP0 port is NOT cache-coherent with the ARM:
 *   before START : flush every buffer the processor will READ
 *   after DONE   : invalidate every buffer the processor WROTE           */
void     simd_flush(const void *p, uint32_t bytes);
void     simd_invalidate(void *p, uint32_t bytes);

/* --------------------------------------------------------------- timing */
uint64_t simd_now(void);                   /* global timer ticks */
double   simd_ticks_to_us(uint64_t ticks);

#endif /* SIMD_H */
