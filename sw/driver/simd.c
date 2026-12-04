/*
 * simd.c - bare-metal driver for the EN4021 SIMD processor. See simd.h.
 *
 * Uses only the standalone BSP basics: xil_io.h (register access),
 * xil_cache.h (flush / invalidate), xiltimer.h or xtime_l.h (global timer), and for
 * interrupt mode xscugic.h + xil_exception.h.
 */
#include "simd.h"

#include <stdio.h>
#include "xil_io.h"
#include "xil_cache.h"
#ifdef SDT
#include "xiltimer.h"   /* Vitis 2023.2+ (SDT): XTime, XTime_GetTime, COUNTS_PER_SECOND */
#else
#include "xtime_l.h"    /* classic flow */
#endif
#include "xparameters.h"
#include "xscugic.h"
#include "xil_exception.h"

static int use_irq = 0;
volatile uint32_t simd_irq_count = 0;
static volatile uint32_t irq_status = 0;
static XScuGic gic;

/* ------------------------------------------------------------- basics */
uint32_t simd_read(uint32_t off)              { return Xil_In32(SIMD_BASE + off); }
void     simd_write(uint32_t off, uint32_t v) { Xil_Out32(SIMD_BASE + off, v); }

uint32_t simd_hw_params(void) { return simd_read(SIMD_HW_PARAMS); }

/* The ARM global timer (used by simd_now) is only started by the FSBL or by the
 * first sleep() call. When the board is initialised by ps7_init over JTAG it is
 * still stopped, so start it here if needed (without clearing the count). */
#define GTIMER_CTRL 0xF8F00208u
static void start_global_timer(void)
{
    if ((Xil_In32(GTIMER_CTRL) & 1u) == 0)
        Xil_Out32(GTIMER_CTRL, 1u);
}

int simd_init(void)
{
    start_global_timer();
    simd_write(SIMD_CTRL, SIMD_CTRL_RESET);                 /* soft reset */
    simd_write(SIMD_STATUS, SIMD_ST_DONE | SIMD_ST_ERROR | SIMD_ST_SAT);
    return (simd_hw_params() == 0x0A0E1008u) ? 0 : -1;      /* N=8 W=16 DMEM 2^14 IMEM 2^10 */
}

void simd_load_program(const uint32_t *words, uint32_t n)
{
    for (uint32_t k = 0; k < n && k < SIMD_IMEM_WORDS; k++)
        simd_write(SIMD_IMEM(k), words[k]);
}

void     simd_set_arg(int k, uint32_t v) { simd_write(SIMD_ARG(k), v); }
uint32_t simd_result(int k)              { return simd_read(SIMD_RESULT(k)); }
uint32_t simd_cycles(void)               { return simd_read(SIMD_CYCLES); }
uint32_t simd_instrs(void)               { return simd_read(SIMD_INSTRS); }

void simd_run(uint32_t pc)
{
    irq_status = 0;
    simd_write(SIMD_PC_START, pc);
    simd_write(SIMD_CTRL, (use_irq ? SIMD_CTRL_IRQ_EN : 0u) | SIMD_CTRL_START);
}

uint32_t simd_wait(uint32_t timeout_us)
{
    uint64_t t0 = simd_now();
    uint32_t st;
    for (;;) {
        if (use_irq) {
            st = irq_status;                 /* set by the handler */
            if (st) return st;
        } else {
            st = simd_read(SIMD_STATUS);
            if (st & (SIMD_ST_DONE | SIMD_ST_ERROR)) {
                simd_write(SIMD_STATUS, st & (SIMD_ST_DONE | SIMD_ST_ERROR | SIMD_ST_SAT));
                return st;
            }
        }
        if (simd_ticks_to_us(simd_now() - t0) > (double)timeout_us)
            return SIMD_ST_TIMEOUT;
    }
}

const char *simd_err_name(uint32_t code)
{
    switch (code) {
    case 1:  return "ILLEGAL_OP";
    case 2:  return "MISALIGNED";
    case 3:  return "DMEM_RANGE";
    case 4:  return "IMEM_RANGE";
    case 5:  return "DMA_ERROR";
    case 6:  return "LOOP_DEPTH";
    default: return "none";
    }
}

void simd_print_error(void)
{
    uint32_t c = simd_read(SIMD_ERR_CODE);
    printf("  SIMD ERROR: code %lu (%s) at PC %lu\r\n",
           (unsigned long)c, simd_err_name(c), (unsigned long)simd_read(SIMD_ERR_PC));
}

/* ------------------------------------------------------------ interrupts */
static void simd_isr(void *ref)
{
    (void)ref;
    uint32_t st = simd_read(SIMD_STATUS);
    /* clearing DONE / ERROR drops the level-high irq line */
    simd_write(SIMD_STATUS, st & (SIMD_ST_DONE | SIMD_ST_ERROR | SIMD_ST_SAT));
    irq_status = st;                         /* simd_wait() returns these bits */
    simd_irq_count++;
}

int simd_irq_init(void)
{
    XScuGic_Config *cfg;
#ifdef SDT
    cfg = XScuGic_LookupConfig(XPAR_XSCUGIC_0_BASEADDR);     /* Vitis 2023.2+ (SDT flow) */
#else
    cfg = XScuGic_LookupConfig(XPAR_SCUGIC_SINGLE_DEVICE_ID); /* classic flow */
#endif
    if (!cfg) return -1;
    if (XScuGic_CfgInitialize(&gic, cfg, cfg->CpuBaseAddress) != XST_SUCCESS) return -1;

    Xil_ExceptionInit();
    Xil_ExceptionRegisterHandler(XIL_EXCEPTION_ID_INT,
                                 (Xil_ExceptionHandler)XScuGic_InterruptHandler, &gic);
    Xil_ExceptionEnable();

    /* priority 0xA0, trigger type 1 = active-high level */
    XScuGic_SetPriorityTriggerType(&gic, SIMD_IRQ_ID, 0xA0, 0x1);
    if (XScuGic_Connect(&gic, SIMD_IRQ_ID, (Xil_InterruptHandler)simd_isr, NULL) != XST_SUCCESS)
        return -1;
    XScuGic_Enable(&gic, SIMD_IRQ_ID);
    use_irq = 1;
    return 0;
}

/* --------------------------------------------------------------- cache */
void simd_flush(const void *p, uint32_t bytes)  { Xil_DCacheFlushRange((INTPTR)p, bytes); }
void simd_invalidate(void *p, uint32_t bytes)   { Xil_DCacheInvalidateRange((INTPTR)p, bytes); }

/* --------------------------------------------------------------- timing */
uint64_t simd_now(void)
{
    XTime t;
    XTime_GetTime(&t);
    return (uint64_t)t;
}

double simd_ticks_to_us(uint64_t ticks)
{
    /* brackets matter: the BSP defines COUNTS_PER_SECOND as "FREQ/2" without them */
    return (double)ticks * 1.0e6 / (double)(COUNTS_PER_SECOND);
}
