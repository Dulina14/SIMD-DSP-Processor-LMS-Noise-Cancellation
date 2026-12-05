#!/usr/bin/env python3
"""
run_sims.py - run every RTL simulation of the SIMD processor and print a summary.

Needs Icarus Verilog 12 (iverilog + vvp on the PATH) and Python 3.
Run from the repository root:

    python tools/run_sims.py            all testbenches, all programs (about 30 s - 2 min)
    python tools/run_sims.py --quick    unit testbenches + 3 programs only
    python tools/run_sims.py --keep     keep the .vvp files and logs in rtl/sim_out/

What it does:
  1. python tools/gen_core_tests.py   assembles the test programs and writes the
                                      expected results into rtl/tests/<name>/
  2. compiles and runs each block-level testbench (PE, vector datapath,
     load/store unit, register block)
  3. runs every program on the core alone (tb_simd_core) and on the full system
     with the DMA engine and the AXI memory model (tb_simd_top), plus the
     injected-DMA-error case
Each testbench prints PASS or FAIL; this script collects them.
"""
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
SRC = os.path.join(ROOT, 'rtl', 'src')
TB = os.path.join(ROOT, 'rtl', 'tb')
TESTS = os.path.join(ROOT, 'rtl', 'tests')
OUT = os.path.join(ROOT, 'rtl', 'sim_out')

CORE = ['simd_pkg.sv', 'simd_pe.sv', 'simd_vrf.sv', 'simd_redtree.sv', 'simd_vdp.sv',
        'simd_imem.sv', 'simd_lsu.sv', 'simd_core.sv']

# name: (rtl sources, testbench files)
BENCHES = {
    'pe':   (['simd_pkg.sv', 'simd_pe.sv'], ['tb_simd_pe.sv']),
    'vdp':  (['simd_pkg.sv', 'simd_pe.sv', 'simd_vrf.sv', 'simd_redtree.sv', 'simd_vdp.sv'],
             ['tb_simd_vdp.sv']),
    'lsu':  (['simd_pkg.sv', 'simd_lsu.sv'], ['tb_simd_lsu.sv']),
    'stub': (['simd_csr.sv', 'simd_top_stub.v'], ['tb_simd_top_stub.sv']),
    'core': (CORE, ['tb_simd_core.sv']),
    'top':  (CORE + ['simd_csr.sv', 'simd_dma.sv', 'simd_top.v'],
             ['axi_mem_model.sv', 'tb_simd_top.sv']),
}
UNIT = ['pe', 'vdp', 'lsu', 'stub']
QUICK_PROGRAMS = ['vector_add', 'dot_product', 'lms_anc']


def programs():
    return sorted(d for d in os.listdir(TESTS)
                  if os.path.isfile(os.path.join(TESTS, d, 'meta.hex')))


def compile_bench(name):
    rtl, tbs = BENCHES[name]
    vvp = os.path.join(OUT, name + '.vvp')
    cmd = ['iverilog', '-g2012', '-o', vvp] + [os.path.join(SRC, f) for f in rtl] \
        + [os.path.join(TB, f) for f in tbs]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print(f'  compile {name}: FAILED\n{r.stderr}')
        return None
    return vvp


def run(vvp, args, log):
    t0 = time.time()
    r = subprocess.run(['vvp', '-n', vvp] + args, capture_output=True, text=True, cwd=TB)
    with open(log, 'w') as f:
        f.write(r.stdout + r.stderr)
    lines = r.stdout.splitlines()
    passed = any(l.strip().endswith('PASS') for l in lines) and \
        not any(l.strip().endswith('FAIL') for l in lines)
    cycles = next((l.split(':', 1)[1].split()[0] for l in lines if l.strip().startswith('CYCLES')), '')
    return passed, cycles, time.time() - t0


def main(argv):
    quick = '--quick' in argv
    keep = '--keep' in argv
    for tool in ('iverilog', 'vvp'):
        if shutil.which(tool) is None:
            print(f'{tool} not found: install Icarus Verilog 12 and put it on the PATH')
            return 2
    os.makedirs(OUT, exist_ok=True)

    print('1. Generating test programs and expected results ...')
    r = subprocess.run([sys.executable, os.path.join(ROOT, 'tools', 'gen_core_tests.py')],
                       capture_output=True, text=True, cwd=ROOT)
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        return 1

    results = []
    print('2. Block-level testbenches ...')
    for name in UNIT:
        vvp = compile_bench(name)
        ok, _, dt = run(vvp, [], os.path.join(OUT, name + '.log')) if vvp else (False, '', 0)
        results.append((f'tb_simd_{name if name != "stub" else "top_stub"}', ok, '', dt))
        print(f'   {results[-1][0]:<34} {"PASS" if ok else "FAIL"}   ({dt:.0f} s)')

    progs = QUICK_PROGRAMS if quick else programs()
    for step, bench, label in ((3, 'core', 'core alone'), (4, 'top', 'full system with DMA')):
        print(f'{step}. Programs on the {label} (tb_simd_{bench}) ...')
        vvp = compile_bench(bench)
        runs = [(p, []) for p in progs]
        if bench == 'top' and not quick:
            runs.append(('lms_anc', ['+DMAERR']))            # DDR answers SLVERR
        for p, extra in runs:
            tag = p + (' +DMAERR' if extra else '')
            if vvp:
                ok, cyc, dt = run(vvp, ['+TEST=' + os.path.join(TESTS, p)] + extra,
                                  os.path.join(OUT, f'{bench}_{p}{"_dmaerr" if extra else ""}.log'))
            else:
                ok, cyc, dt = False, '', 0
            results.append((f'tb_simd_{bench}: {tag}', ok, cyc, dt))
            print(f'   {tag:<34} {"PASS" if ok else "FAIL"}   cycles {cyc:<8} ({dt:.0f} s)')

    n_pass = sum(1 for r in results if r[1])
    print('=' * 60)
    print(f' {n_pass} of {len(results)} simulations passed'
          + ('' if n_pass == len(results) else '   <-- see rtl/sim_out/*.log'))
    print('=' * 60)
    if not keep and n_pass == len(results):
        shutil.rmtree(OUT, ignore_errors=True)
    return 0 if n_pass == len(results) else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
