#!/usr/bin/env python3
"""
gen_core_tests.py - build the test cases for rtl/tb/tb_simd_core.sv

For every test it writes rtl/tests/<name>/:
    prog.hex     machine code (from tools/asm.py)
    args.hex     ARG1..ARG15 (15 lines, 32-bit)
    ddr_in.hex   initial DDR contents, 16-bit words from DDR_BASE
    ddr_exp.hex  expected DDR contents after the run (same length)
    res_exp.hex  expected RESULT0..7
    meta.hex     err_code, err_pc, result mask, DDR words to compare, SAT expected
Expected values come from tools/simd_ref.py (bit-exact models).

    python tools/gen_core_tests.py          (run from the repository root)
"""
import math
import os
import random
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import asm          # noqa: E402
import simd_ref as R  # noqa: E402

DDR_BASE = 0x1000_0000
DDR_WORDS = 1 << 15                # 64 KB model in the testbench
TESTS = os.path.join(ROOT, 'rtl', 'tests')
ASM_DIRS = [os.path.join(ROOT, 'sw', 'asm'), os.path.join(TESTS, 'src')]


def assemble(name):
    for d in ASM_DIRS:
        p = os.path.join(d, name + '.s')
        if os.path.exists(p):
            with open(p) as f:
                words, _ = asm.assemble(f.readlines())
            return words
    raise FileNotFoundError(name)


def addr(word):
    return DDR_BASE + 2 * word


def write_test(name, prog, args, ddr_in, ddr_exp, res=None, mask=0,
               err_code=0, err_pc=0, sat=2):
    d = os.path.join(TESTS, name)
    os.makedirs(d, exist_ok=True)
    res = (res or []) + [0] * (8 - len(res or []))
    args = args + [0] * (15 - len(args))
    with open(os.path.join(d, 'prog.hex'), 'w') as f:
        f.writelines(f'{w:08X}\n' for w in prog)
    with open(os.path.join(d, 'args.hex'), 'w') as f:
        f.writelines(f'{a & 0xFFFFFFFF:08X}\n' for a in args)
    for fn, img in (('ddr_in.hex', ddr_in), ('ddr_exp.hex', ddr_exp)):
        with open(os.path.join(d, fn), 'w') as f:
            f.writelines(f'{v & 0xFFFF:04X}\n' for v in img)
    with open(os.path.join(d, 'res_exp.hex'), 'w') as f:
        f.writelines(f'{v & 0xFFFFFFFF:08X}\n' for v in res)
    with open(os.path.join(d, 'meta.hex'), 'w') as f:
        for v in (err_code, err_pc, mask, len(ddr_exp), sat, len(prog)):
            f.write(f'{v:08X}\n')
    print(f'  {name:16s} {len(prog):3d} instructions, {len(ddr_exp):5d} DDR words checked')


def rnd16(lo=-32768, hi=32767):
    return random.randint(lo, hi)


def main():
    random.seed(2026)
    print('generating core tests in', TESTS)

    # ---------------------------------------------------------- vector_add
    n = 1024
    a = [rnd16() for _ in range(n)]
    b = [rnd16() for _ in range(n)]
    img = [0] * 12288
    img[0:n] = a
    img[4096:4096 + n] = b
    exp = list(img)
    exp[8192:8192 + n] = R.vector_add(a, b)
    write_test('vector_add', assemble('vector_add'),
               [addr(0), addr(4096), addr(8192), n], img, exp, sat=2)

    # ------------------------------ vector_add with buffers near 4 KB edges
    # 0xFD0 bytes = 48 bytes before a 4 KB boundary: every DMA must split its
    # bursts there (an AXI rule), and the buffers are only 16-byte aligned.
    n = 1000
    pa, pb, pc = 0x7E8, 0x17F0, 0x27F8          # word offsets (byte 0xFD0, 0x2FE0, 0x4FF0)
    a = [rnd16() for _ in range(n)]
    b = [rnd16() for _ in range(n)]
    img = [0] * (pc + 1024)
    img[pa:pa + n] = a
    img[pb:pb + n] = b
    exp = list(img)
    exp[pc:pc + n] = R.vector_add(a, b)
    write_test('vector_add_4k', assemble('vector_add'),
               [addr(pa), addr(pb), addr(pc), n], img, exp, sat=2)

    # --------------------------------------------------------- dot_product
    n = 256
    a = [rnd16() for _ in range(n)]
    b = [rnd16() for _ in range(n)]
    img = [0] * 8192
    img[0:n] = a
    img[4096:4096 + n] = b
    write_test('dot_product', assemble('dot_product'),
               [addr(0), addr(4096), 0, n], img, list(img),
               res=[R.dot_product(a, b)], mask=0x01, sat=0)

    # ---------------------------------------------------------- matmul_8x8
    K = [[rnd16(-20000, 20000) for _ in range(8)] for _ in range(8)]
    X = [[rnd16(-20000, 20000) for _ in range(8)] for _ in range(8)]
    A = [[rnd16(-8000, 8000) for _ in range(8)] for _ in range(8)]
    Y = R.matmul_bias(K, X, A)
    img = [0] * 1088
    flat = [v for M in (K, X, A) for row in M for v in row]
    img[0:192] = flat
    exp = list(img)
    exp[1024:1088] = [v for row in Y for v in row]
    write_test('matmul_8x8', assemble('matmul_8x8'),
               [addr(0), 0, addr(1024)], img, exp, sat=2)

    # ------------------------------------------------------------- lms_anc
    n = 1024
    fs = 8000.0
    s = [0.3 * math.sin(2 * math.pi * 440 * k / fs) for k in range(n)]
    u = [random.uniform(-0.5, 0.5) for _ in range(n)]
    h = [0.6, -0.3, 0.15, 0.05]
    noise = [sum(h[j] * (u[k - j] if k >= j else 0.0) for j in range(len(h))) for k in range(n)]
    q = lambda v: R.sat16(int(round(v * 32768)))
    uq = [q(v) for v in u]
    dq = [q(s[k] + noise[k]) for k in range(n)]
    mu2 = q(0.05)
    e, w, satf = R.lms_anc(uq, dq, mu2)
    img = [0] * 12288
    img[0:n] = uq
    img[4096:4096 + n] = dq
    exp = list(img)
    exp[8192:8192 + n] = e
    args = [addr(0), addr(4096), addr(8192), n] + [0] * 8 + [mu2]
    write_test('lms_anc', assemble('lms_anc'), args, img, exp, sat=int(satf))
    err_in = sum(((dq[k] - q(s[k])) / 32768) ** 2 for k in range(n // 2, n))
    err_out = sum(((e[k] - q(s[k])) / 32768) ** 2 for k in range(n // 2, n))
    print(f'    LMS: noise power {10 * math.log10(err_in / (n / 2)):.1f} dB -> '
          f'{10 * math.log10(err_out / (n / 2)):.1f} dB after cancelling (2nd half)')
    print(f'    LMS: final weights {[round(v / 32768, 3) for v in w[:4]]} vs h = {h}')

    # ------------------------------------------------------------ dma_copy
    nbytes = 32768                                # the whole Local Data Memory
    src = [rnd16() for _ in range(nbytes // 2)]
    img = [0] * (2 * len(src))
    img[0:len(src)] = src
    exp = list(img)
    exp[len(src):] = src
    write_test('dma_copy', assemble('dma_copy'),
               [addr(0), 0, addr(len(src)), nbytes], img, exp, sat=0)

    # ------------------------------------------------------------ isa_test
    res = [0x12345678, 15, 120, -12288, -49152, 33544, 648, 1681092]
    write_test('isa_test', assemble('isa_test'), [], [0] * 8, [0] * 8,
               res=res, mask=0xFF, sat=1)

    # ---------------------------------------------------------- exceptions
    for name, code, pc in (('exc_illegal', 1, 2), ('exc_misaligned', 2, 1),
                           ('exc_range', 3, 2), ('exc_loopdepth', 6, 3),
                           ('exc_dma', 2, 3), ('exc_store', 3, 2)):
        write_test(name, assemble(name), [], [0] * 8, [0] * 8,
                   err_code=code, err_pc=pc, sat=2)


if __name__ == '__main__':
    main()
