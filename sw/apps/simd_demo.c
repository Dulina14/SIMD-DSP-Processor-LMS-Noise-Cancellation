/*
 * simd_demo.c - on-board tests, benchmarks and the LMS demo for the
 *               EN4021 SIMD processor (Zybo Z7-10, bare metal)
 *
 * Runs, in order (each prints PASS/FAIL):
 *   1. registers      HW_PARAMS, ARG write/read-back
 *   2. isa_test       every instruction the kernels don't use, RESULT0-7
 *   3. exception      a misaligned VLD must stop with ERR_CODE 2 at PC 1
 *   4. vector_add     4,096 elements, against a C loop
 *   5. dot_product    256 elements, RESULT0 against C
 *   6. matmul_8x8     Y = K.X + A, against C
 *   7. lms_anc        4,096 samples, e(n) bit-exact against the ARM version,
 *                     with timings: SIMD processor vs ARM alone
 *   8. dma_copy       DMA bandwidth (32 KB in, 32 KB out)
 *   9. cache lesson   what goes wrong without Xil_DCacheInvalidateRange
 *  10. interrupt      the same run, waiting on IRQ_F2P instead of polling
 * then prints the acceleration summary (ARM alone vs SIMD processor, per
 * kernel), and streams the LMS demo data (noisy / cleaned / clean) over the
 * UART for sw/host/plot_uart.py.
 *
 * Files needed in the Vitis application's src/: this file, simd.c, simd.h,
 * and the program headers from sw/asm/build/ (*.h, made by tools/asm.py).
 */
#include <stdio.h>
#include <string.h>
#include "xparameters.h"
#include "simd.h"

#include "isa_test.h"
#include "exc_misaligned.h"
#include "vector_add.h"
#include "dot_product.h"
#include "matmul_8x8.h"
#include "lms_anc.h"
#include "dma_copy.h"

#define SIMD_CLK_MHZ   50.0            /* FCLK_CLK0 in the block design */
#define LMS_N          4096
#define LMS_FS         8000.0          /* sample rate used for the test signal */
#define VADD_N         4096

/* ARM clock, only for the printed summary */
#if defined(XPAR_CPU_CORE_CLOCK_FREQ_HZ)
#define ARM_MHZ        (XPAR_CPU_CORE_CLOCK_FREQ_HZ / 1000000)      /* SDT flow */
#elif defined(XPAR_CPU_CORTEXA9_0_CPU_CLK_FREQ_HZ)
#define ARM_MHZ        (XPAR_CPU_CORTEXA9_0_CPU_CLK_FREQ_HZ / 1000000)
#else
#define ARM_MHZ        667
#endif

/* ------------------------------------------------------ shared buffers */
static int16_t SIMD_ALIGNED va[VADD_N], vb[VADD_N], vc[VADD_N];
static int16_t SIMD_ALIGNED lu[LMS_N], ld[LMS_N], le[LMS_N];
static int16_t SIMD_ALIGNED mm[192], my[64];
static int16_t SIMD_ALIGNED dsrc[16384], ddst[16384];

static int16_t ls[LMS_N], le_ref[LMS_N];
static int16_t vref[VADD_N], myref[64];
static int passed = 0, failed = 0;

/* --------------------------------------------- acceleration measurements
 * For every kernel, three times in microseconds:
 *   arm_us   the same computation in C on the ARM alone
 *   core_us  the SIMD processor's own cycle counter (DMA in + compute + DMA
 *            out), converted at SIMD_CLK_MHZ
 *   total_us everything the ARM waits for when it uses the SIMD processor:
 *            program load + cache flush + arguments + run + driver polling +
 *            cache invalidate                                             */
typedef struct { const char *name; double arm_us, core_us, total_us; } bench_t;
static bench_t bench[4];
static int nbench = 0;

static double us_since(uint64_t t0) { return simd_ticks_to_us(simd_now() - t0); }

static void add_bench(const char *name, double arm_us, uint32_t cycles, double total_us)
{
    if (nbench >= 4) return;
    bench[nbench].name     = name;
    bench[nbench].arm_us   = arm_us;
    bench[nbench].core_us  = cycles / SIMD_CLK_MHZ;
    bench[nbench].total_us = total_us;
    nbench++;
}

/* ---------------------------------------------------------- helpers */
static uint32_t rng = 2026;
static int16_t rnd16(void)                     /* xorshift32 */
{
    rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
    return (int16_t)(rng & 0xFFFF);
}
static int32_t sat16(int64_t v) { return v > 32767 ? 32767 : v < -32768 ? -32768 : (int32_t)v; }
static int64_t sat32(int64_t v) { return v > 2147483647LL ? 2147483647LL : v < -2147483648LL ? -2147483648LL : v; }
static int64_t rnd(int64_t v, int sh) { return sh == 0 ? v : (v + (1LL << (sh - 1))) >> sh; }
static int16_t q15(double x)                    /* round to nearest, saturate */
{
    double v = x * 32768.0;
    return (int16_t)sat16((int64_t)(v >= 0 ? v + 0.5 : v - 0.5));
}

/* 10*log10(x) without the maths library (so no linker settings are needed) */
static double db10(double x)
{
    if (x <= 0) return -999.0;
    int e = 0;
    while (x >= 2.0) { x /= 2.0; e++; }
    while (x < 1.0)  { x *= 2.0; e--; }
    double t = (x - 1.0) / (x + 1.0), t2 = t * t, ln = 0, term = t;   /* ln x = 2 atanh t */
    for (int k = 1; k < 40; k += 2) { ln += term / k; term *= t2; }
    ln = 2.0 * ln + e * 0.69314718055994531;
    return 10.0 * ln / 2.30258509299404568;
}

static void report(const char *name, int ok)
{
    printf("  %-14s %s\r\n", name, ok ? "PASS" : "FAIL");
    if (ok) passed++; else failed++;
}

/* run the loaded program and wait; prints an error if one happened */
static uint32_t run_wait(void)
{
    simd_run(0);
    uint32_t st = simd_wait(2000000);
    if (st == SIMD_ST_TIMEOUT)      printf("  (timeout: no DONE / ERROR)\r\n");
    else if (st & SIMD_ST_ERROR)    simd_print_error();
    return st;
}

/* ------------------------------------------------ ARM-only reference code
 * Bit-exact copies of what the programs compute (same rounding, saturation).
 * lms_arm() is also the ARM-only baseline for the speed comparison.        */
static void lms_arm(const int16_t *u, const int16_t *d, int16_t *e, int n, int16_t mu2)
{
    int32_t w[8] = {0}, x[8] = {0};
    for (int k = 0; k < n; k++) {
        for (int i = 7; i > 0; i--) x[i] = x[i - 1];            /* VSLIDE */
        x[0] = u[k];
        int64_t acc = 0;                                       /* VDOT   */
        for (int i = 0; i < 8; i++) acc += (int64_t)w[i] * x[i];
        int32_t y   = (int32_t)sat32(rnd(acc, 15));
        int32_t err = d[k] - y;                                /* SSUB   */
        e[k] = (int16_t)sat16(err);                            /* SST    */
        int32_t g = (int32_t)rnd((int64_t)sat16(err) * mu2, 15);  /* SMUL */
        int32_t g16 = sat16(g);
        for (int i = 0; i < 8; i++)                            /* VSMUL + VADD */
            w[i] = sat16(w[i] + sat16(rnd((int64_t)x[i] * g16, 15)));
    }
}

/* =================================================================== tests */
static void test_registers(void)
{
    int ok = (simd_hw_params() == 0x0A0E1008u);
    for (int k = 1; k <= 15; k++) simd_set_arg(k, 0x1000u * k + 7);
    for (int k = 1; k <= 15; k++) ok &= (simd_read(SIMD_ARG(k)) == 0x1000u * k + 7);
    printf("  HW_PARAMS = 0x%08lX (N = %lu lanes)\r\n",
           (unsigned long)simd_hw_params(), (unsigned long)(simd_hw_params() & 0xFF));
    report("registers", ok);
}

static void test_isa(void)
{
    static const int32_t exp[8] = {0x12345678, 15, 120, -12288, -49152, 33544, 648, 1681092};
    simd_load_program(prog_isa_test, PROG_ISA_TEST_LEN);
    uint32_t st = run_wait();
    int ok = (st & SIMD_ST_DONE) && !(st & SIMD_ST_ERROR) && (st & SIMD_ST_SAT);
    for (int k = 0; k < 8; k++) {
        int32_t r = (int32_t)simd_result(k);
        if (r != exp[k]) { ok = 0; printf("  RESULT%d = %ld, expected %ld\r\n", k, (long)r, (long)exp[k]); }
    }
    report("isa_test", ok);
}

static void test_exception(void)
{
    simd_load_program(prog_exc_misaligned, PROG_EXC_MISALIGNED_LEN);
    simd_run(0);
    uint32_t st = simd_wait(100000);
    int ok = (st & SIMD_ST_ERROR) && simd_read(SIMD_ERR_CODE) == 2 && simd_read(SIMD_ERR_PC) == 1;
    printf("  expected MISALIGNED at PC 1, got %s at PC %lu\r\n",
           simd_err_name(simd_read(SIMD_ERR_CODE)), (unsigned long)simd_read(SIMD_ERR_PC));
    report("exception", ok);
}

static double vadd_total_us;            /* last vadd_once(): program load .. invalidate */

static int vadd_once(int do_invalidate)
{
    memset(vc, 0, sizeof vc);
    uint64_t t0 = simd_now();
    simd_load_program(prog_vector_add, PROG_VECTOR_ADD_LEN);
    simd_flush(va, sizeof va);  simd_flush(vb, sizeof vb);  simd_flush(vc, sizeof vc);
    if (!do_invalidate) {                 /* pull vc (zeros) into the cache on purpose */
        volatile int16_t sink = 0;
        for (int i = 0; i < VADD_N; i++) sink += vc[i];
        (void)sink;
    }
    simd_set_arg(1, (uint32_t)va);  simd_set_arg(2, (uint32_t)vb);
    simd_set_arg(3, (uint32_t)vc);  simd_set_arg(4, VADD_N);
    uint32_t st = run_wait();
    if (do_invalidate) simd_invalidate(vc, sizeof vc);
    vadd_total_us = us_since(t0);
    int bad = 0;
    for (int i = 0; i < VADD_N; i++) if (vc[i] != sat16((int32_t)va[i] + vb[i])) bad++;
    return (st & SIMD_ST_DONE) && !(st & SIMD_ST_ERROR) ? bad : -1;
}

static void test_vector_add(void)
{
    for (int i = 0; i < VADD_N; i++) { va[i] = rnd16(); vb[i] = rnd16(); }

    uint64_t t0 = simd_now();                              /* ARM alone */
    for (int i = 0; i < VADD_N; i++) vref[i] = (int16_t)sat16((int32_t)va[i] + vb[i]);
    double arm_us = us_since(t0);

    int bad = vadd_once(1);                                /* SIMD processor */
    if (bad == 0 && memcmp(vc, vref, sizeof vc) != 0) bad = -1;   /* also uses vref, so -O2 keeps the ARM loop */
    printf("  %d elements, %d wrong, %lu cycles\r\n", VADD_N, bad, (unsigned long)simd_cycles());
    add_bench("vector_add", arm_us, simd_cycles(), vadd_total_us);
    report("vector_add", bad == 0);
}

static void test_dot(void)
{
    for (int i = 0; i < 256; i++) { va[i] = rnd16(); vb[i] = rnd16(); }

    uint64_t t0 = simd_now();                              /* ARM alone */
    int64_t acc = 0;
    for (int i = 0; i < 256; i++) acc += (int64_t)va[i] * vb[i];
    int32_t ref = (int32_t)sat32(rnd(acc, 15));
    double arm_us = us_since(t0);

    t0 = simd_now();                                       /* SIMD processor */
    simd_load_program(prog_dot_product, PROG_DOT_PRODUCT_LEN);
    simd_flush(va, 512);  simd_flush(vb, 512);
    simd_set_arg(1, (uint32_t)va);  simd_set_arg(2, (uint32_t)vb);  simd_set_arg(4, 256);
    uint32_t st = run_wait();
    int32_t r = (int32_t)simd_result(0);
    double total_us = us_since(t0);

    printf("  RESULT0 = %ld, C = %ld, %lu cycles\r\n", (long)r, (long)ref, (unsigned long)simd_cycles());
    add_bench("dot_product", arm_us, simd_cycles(), total_us);
    report("dot_product", (st & SIMD_ST_DONE) && r == ref);
}

static void matmul_arm(void)                 /* Y = K.X + A, the same as matmul_8x8.s */
{
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) {
            int64_t acc = 0;
            for (int k = 0; k < 8; k++) acc += (int64_t)mm[i * 8 + k] * mm[64 + k * 8 + j];
            myref[i * 8 + j] = (int16_t)sat16(sat16(rnd(acc, 15)) + mm[128 + i * 8 + j]);
        }
}

static void test_matmul(void)
{
    for (int i = 0; i < 192; i++) mm[i] = (int16_t)(rnd16() / (i < 128 ? 2 : 4));

    uint64_t t0 = simd_now();                              /* ARM alone */
    matmul_arm();
    double arm_us = us_since(t0);

    t0 = simd_now();                                       /* SIMD processor */
    simd_load_program(prog_matmul_8x8, PROG_MATMUL_8X8_LEN);
    simd_flush(mm, sizeof mm);  simd_flush(my, sizeof my);
    simd_set_arg(1, (uint32_t)mm);  simd_set_arg(3, (uint32_t)my);
    uint32_t st = run_wait();
    simd_invalidate(my, sizeof my);
    double total_us = us_since(t0);

    int bad = 0;
    for (int i = 0; i < 64; i++) if (my[i] != myref[i]) bad++;
    printf("  64 outputs, %d wrong, %lu cycles\r\n", bad, (unsigned long)simd_cycles());
    add_bench("matmul_8x8", arm_us, simd_cycles(), total_us);
    report("matmul_8x8", (st & SIMD_ST_DONE) && bad == 0);
}

/* test signal: 440 Hz tone + noise that reaches the "microphone" through a
 * short path h; u = the noise alone (reference microphone) */
static void make_lms_signal(void)
{
    const double h[4] = {0.6, -0.3, 0.15, 0.05};
    /* 440 Hz at 8 kHz by rotating a phasor: cos/sin of 2*pi*440/8000 */
    const double cw = 0.94088076895422545, sw = 0.33873792024529137;
    double re = 1.0, im = 0.0;
    static double un[LMS_N];
    for (int k = 0; k < LMS_N; k++) un[k] = (double)rnd16() / 65536.0;   /* +-0.5 */
    for (int k = 0; k < LMS_N; k++) {
        double s = 0.3 * im, noise = 0.0;
        double nre = re * cw - im * sw;  im = re * sw + im * cw;  re = nre;
        for (int j = 0; j < 4; j++) if (k >= j) noise += h[j] * un[k - j];
        ls[k] = q15(s);
        lu[k] = q15(un[k]);
        ld[k] = q15(s + noise);
    }
}

static void test_lms(void)
{
    const int16_t mu2 = q15(0.05);
    make_lms_signal();

    /* ARM alone (also the bit-exact reference) */
    uint64_t t0 = simd_now();
    lms_arm(lu, ld, le_ref, LMS_N, mu2);
    double arm_us = simd_ticks_to_us(simd_now() - t0);

    /* SIMD processor */
    uint64_t t_all = simd_now();
    simd_load_program(prog_lms_anc, PROG_LMS_ANC_LEN);
    simd_flush(lu, sizeof lu);  simd_flush(ld, sizeof ld);  simd_flush(le, sizeof le);
    simd_set_arg(1, (uint32_t)lu);  simd_set_arg(2, (uint32_t)ld);
    simd_set_arg(3, (uint32_t)le);  simd_set_arg(4, LMS_N);  simd_set_arg(13, (uint32_t)mu2);
    t0 = simd_now();
    uint32_t st = run_wait();
    double simd_wall_us = simd_ticks_to_us(simd_now() - t0);
    simd_invalidate(le, sizeof le);
    double total_us = us_since(t_all);

    int bad = 0;
    for (int k = 0; k < LMS_N; k++) if (le[k] != le_ref[k]) bad++;

    double p_in = 0, p_out = 0;                     /* noise power, 2nd half */
    for (int k = LMS_N / 2; k < LMS_N; k++) {
        double a = (ld[k] - ls[k]) / 32768.0, b = (le[k] - ls[k]) / 32768.0;
        p_in += a * a;  p_out += b * b;
    }
    uint32_t cyc = simd_cycles();
    double simd_us = cyc / SIMD_CLK_MHZ;
    printf("  %d samples, %d differ from the ARM result\r\n", LMS_N, bad);
    printf("  noise: %.1f dB -> %.1f dB  (%.1f dB removed)\r\n",
           db10(p_in / (LMS_N / 2)), db10(p_out / (LMS_N / 2)), db10(p_in / p_out));
    printf("  SIMD : %lu cycles = %.2f cycles/sample, %.1f us at %.0f MHz (%.1f us incl. driver)\r\n",
           (unsigned long)cyc, (double)cyc / LMS_N, simd_us, SIMD_CLK_MHZ, simd_wall_us);
    printf("  ARM  : %.1f us  ->  ARM / SIMD time = %.2f\r\n", arm_us, arm_us / simd_us);
    add_bench("lms_anc", arm_us, cyc, total_us);
    report("lms_anc", (st & SIMD_ST_DONE) && bad == 0);
}

static void test_dma(void)
{
    for (int i = 0; i < 16384; i++) { dsrc[i] = rnd16(); ddst[i] = 0; }
    simd_load_program(prog_dma_copy, PROG_DMA_COPY_LEN);
    simd_flush(dsrc, sizeof dsrc);  simd_flush(ddst, sizeof ddst);
    simd_set_arg(1, (uint32_t)dsrc);  simd_set_arg(3, (uint32_t)ddst);  simd_set_arg(4, sizeof dsrc);
    uint32_t st = run_wait();
    simd_invalidate(ddst, sizeof ddst);
    int ok = (st & SIMD_ST_DONE) && memcmp(dsrc, ddst, sizeof dsrc) == 0;
    double us = simd_cycles() / SIMD_CLK_MHZ;
    printf("  2 x %u bytes in %lu cycles = %.1f MB/s (both directions together)\r\n",
           (unsigned)sizeof dsrc, (unsigned long)simd_cycles(), 2.0 * sizeof dsrc / us);
    uint64_t t0 = simd_now();
    memcpy(ddst, dsrc, sizeof dsrc);
    printf("  (ARM memcpy of the same 32 KB: %.1f us)\r\n", simd_ticks_to_us(simd_now() - t0));
    report("dma_copy", ok);
}

static void test_cache_lesson(void)
{
    for (int i = 0; i < VADD_N; i++) { va[i] = rnd16(); vb[i] = rnd16(); }
    int bad_without = vadd_once(0);       /* old, cached zeros are read back */
    int bad_with    = vadd_once(1);
    printf("  without invalidate: %d of %d wrong;  with invalidate: %d wrong\r\n",
           bad_without, VADD_N, bad_with);
    report("cache lesson", bad_without > 0 && bad_with == 0);
}

static void test_irq(void)
{
    if (simd_irq_init() != 0) { printf("  GIC set-up failed\r\n"); report("interrupt", 0); return; }
    uint32_t before = simd_irq_count;
    int bad = vadd_once(1);
    printf("  interrupts seen: %lu\r\n", (unsigned long)(simd_irq_count - before));
    report("interrupt", bad == 0 && simd_irq_count == before + 1);
}

/* --------------------------------------------- acceleration summary */
static void print_summary(void)
{
    printf("\r\n==== Acceleration: ARM Cortex-A9 alone (%d MHz) vs SIMD processor (%.0f MHz) ====\r\n",
           (int)ARM_MHZ, SIMD_CLK_MHZ);
#ifdef __OPTIMIZE__
    printf("  ARM code compiled with optimisation (-O1 or higher)\r\n");
#else
    printf("  ARM code compiled with -O0 (no optimisation): the ARM times are slow, so the\r\n"
           "  speed-ups are too high. Build with -O2 for the numbers in the report.\r\n");
#endif
    printf("  %-12s %11s %11s %9s %11s %9s\r\n",
           "kernel", "ARM (us)", "SIMD (us)", "speed-up", "total (us)", "speed-up");
    for (int k = 0; k < nbench; k++) {
        const bench_t *b = &bench[k];
        printf("  %-12s %11.1f %11.1f %8.2fx %11.1f %8.2fx\r\n", b->name, b->arm_us,
               b->core_us,  b->core_us  > 0 ? b->arm_us / b->core_us  : 0.0,
               b->total_us, b->total_us > 0 ? b->arm_us / b->total_us : 0.0);
    }
    printf("  SIMD  = the processor's cycle counter: DMA in + compute + DMA out\r\n");
    printf("  total = all the ARM waits for: program load + cache flush/invalidate + run + driver\r\n");
    printf("  speed-up = ARM time / SIMD time (above 1 = the SIMD processor is faster)\r\n");
}

/* ---------------------------------------------- demo data to the PC */
static void stream_lms_demo(void)
{
    printf("\r\nBEGIN_LMS %d %.0f\r\n", LMS_N, LMS_FS);
    for (int k = 0; k < LMS_N; k++) printf("%d,%d,%d\r\n", ld[k], le[k], ls[k]);
    printf("END_LMS\r\n");
}

int main(void)
{
    printf("\r\n==== EN4021 SIMD processor: board test (%.0f MHz) ====\r\n", SIMD_CLK_MHZ);
    if (simd_init() != 0)
        printf("  WARNING: HW_PARAMS = 0x%08lX, expected 0x0A0E1008\r\n", (unsigned long)simd_hw_params());

    test_registers();
    test_isa();
    test_exception();
    test_vector_add();
    test_dot();
    test_matmul();
    test_lms();
    test_dma();
    test_cache_lesson();
    test_irq();

    printf("==== %d passed, %d failed ====\r\n", passed, failed);
    print_summary();
    stream_lms_demo();
    return 0;
}
