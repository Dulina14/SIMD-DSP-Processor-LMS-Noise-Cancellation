#!/usr/bin/env python3
"""
asm.py - assembler for the EN4021 SIMD processor (ISA spec v0.1)

    python asm.py prog.s                 -> prog.hex, prog.h, prog.lst
    python asm.py prog.s -o out/prog     -> out/prog.hex, .h, .lst

Syntax (as in sw/asm/*.s):
    ; comment          label:             registers v0-v15, s0-s15
    [sX]  [sX+off]  [sX-off]  [sX]+  [sX+off]+   (+ = post-increment)
    VMAC.Z ...  (.Z sets m[0])           immediates: 12, -3, 0x1F
    Pseudo: VMOV vd, va   VCLR vd   SMOV sd, sa
    Branch targets may be labels or numbers (offset in instructions).

Outputs:
    .hex  one 32-bit word per line (for $readmemh in testbenches)
    .h    C array  static const uint32_t prog_<name>[] + length
    .lst  address, hex word, source line
"""
import re
import sys
import os

# ----------------------------------------------------------------- opcodes
# name: (opcode, format, operand pattern)
#   patterns: letters = operand kinds in order
#     d/a/b/c = register into field d/a/b/c (v or s, checked by kind letter case)
#     V = vector reg, S = scalar reg, sh = shift, imm = I-format immediate
OPS = {
    # system / scalar
    'NOP':    (0x00, 'N', []),
    'HALT':   (0x01, 'N', []),
    'SOUT':   (0x02, 'I', [('S', 'a'), ('imm', None)]),
    'SLI':    (0x04, 'I', [('S', 'd'), ('imm', None)]),
    'SLUI':   (0x05, 'I', [('S', 'd'), ('imm', None)]),
    'SADD':   (0x06, 'R', [('S', 'd'), ('S', 'a'), ('S', 'b')]),
    'SSUB':   (0x07, 'R', [('S', 'd'), ('S', 'a'), ('S', 'b')]),
    'SMUL':   (0x08, 'R', [('S', 'd'), ('S', 'a'), ('S', 'b'), ('sh', None)]),
    'SADDI':  (0x09, 'I', [('S', 'd'), ('S', 'a'), ('imm', None)]),
    'SSRA':   (0x0A, 'R', [('S', 'd'), ('S', 'a'), ('sh', None)]),
    'SSLL':   (0x0B, 'R', [('S', 'd'), ('S', 'a'), ('sh', None)]),
    'SLD':    (0x0C, 'M', [('S', 'd'), ('mem', None)]),
    'SST':    (0x0D, 'M', [('S', 'd'), ('mem', None)]),
    # control
    'BEQ':    (0x10, 'B', [('S', 'ba'), ('S', 'bb'), ('off', None)]),
    'BNE':    (0x11, 'B', [('S', 'ba'), ('S', 'bb'), ('off', None)]),
    'BLT':    (0x12, 'B', [('S', 'ba'), ('S', 'bb'), ('off', None)]),
    'JMP':    (0x13, 'B', [('off', None)]),
    'LOOP':   (0x14, 'I', [('S', 'a'), ('imm', None)]),
    # vector memory
    'VLD':    (0x18, 'M', [('V', 'd'), ('mem', None)]),
    'VST':    (0x19, 'M', [('V', 'd'), ('mem', None)]),
    'VLDS':   (0x1A, 'R', [('V', 'd'), ('memr', None), ('S', 'b')]),
    'VSTS':   (0x1B, 'R', [('V', 'd'), ('memr', None), ('S', 'b')]),
    # vector arithmetic
    'VADD':   (0x20, 'R', [('V', 'd'), ('V', 'a'), ('V', 'b')]),
    'VSUB':   (0x21, 'R', [('V', 'd'), ('V', 'a'), ('V', 'b')]),
    'VMUL':   (0x22, 'R', [('V', 'd'), ('V', 'a'), ('V', 'b'), ('sh', None)]),
    'VSADD':  (0x23, 'R', [('V', 'd'), ('V', 'a'), ('S', 'b')]),
    'VSMUL':  (0x24, 'R', [('V', 'd'), ('V', 'a'), ('S', 'b'), ('sh', None)]),
    'VBCAST': (0x25, 'R', [('V', 'd'), ('S', 'a')]),
    'VSLIDE': (0x26, 'R', [('V', 'd'), ('V', 'a'), ('S', 'b')]),
    'VPERM':  (0x27, 'R', [('V', 'd'), ('V', 'a'), ('V', 'b')]),
    # multiply-accumulate
    'VACLR':  (0x28, 'R', []),
    'VMAC':   (0x29, 'R', [('V', 'a'), ('V', 'b')]),
    'VMSU':   (0x2A, 'R', [('V', 'a'), ('V', 'b')]),
    'VSMAC':  (0x2B, 'R', [('V', 'a'), ('S', 'b')]),
    'VEMAC':  (0x2C, 'R', [('V', 'a'), ('V', 'b'), ('lane', None)]),
    'VRDACC': (0x2D, 'R', [('V', 'd'), ('sh', None)]),
    # reduction
    'VDOT':   (0x30, 'R', [('S', 'd'), ('V', 'a'), ('V', 'b'), ('sh', None)]),
    'VRSUM':  (0x31, 'R', [('S', 'd'), ('sh', None)]),
    # DMA
    'DMARD':  (0x38, 'R', [('S', 'a'), ('S', 'b'), ('S', 'c')]),
    'DMAWR':  (0x39, 'R', [('S', 'a'), ('S', 'b'), ('S', 'c')]),
    'DMAWAIT': (0x3A, 'I', [('imm', None)]),
}
Z_OK = {'VMAC', 'VMSU', 'VSMAC', 'VEMAC'}
PSEUDO = {
    'VMOV': lambda o: ('VSADD', [o[0], o[1], 's0']),
    'VCLR': lambda o: ('VBCAST', [o[0], 's0']),
    'SMOV': lambda o: ('SADD', [o[0], o[1], 's0']),
}
FIELD_SHIFT = {'d': 22, 'a': 18, 'b': 14, 'c': 10, 'ba': 22, 'bb': 18}


class AsmError(Exception):
    pass


def parse_int(t):
    t = t.strip()
    try:
        return int(t, 0)
    except ValueError:
        raise AsmError(f"bad number '{t}'")


def parse_reg(t, kind):
    t = t.strip().lower()
    m = re.fullmatch(r'([vs])(\d+)', t)
    if not m or int(m.group(2)) > 15:
        raise AsmError(f"bad register '{t}'")
    if m.group(1).upper() != kind:
        want = 'vector (v0-v15)' if kind == 'V' else 'scalar (s0-s15)'
        raise AsmError(f"'{t}' should be a {want} register")
    return int(m.group(2))


def check_range(v, bits, signed, what):
    lo, hi = (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)
    if not lo <= v <= hi:
        raise AsmError(f"{what} {v} out of range [{lo}, {hi}]")
    return v & ((1 << bits) - 1)


def split_operands(s):
    out, depth, cur = [], 0, ''
    for ch in s:
        if ch == '[':
            depth += 1
        elif ch == ']':
            depth -= 1
        if ch == ',' and depth == 0:
            out.append(cur.strip())
            cur = ''
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def parse_mem(t):
    """[sX], [sX+off], [sX-off], with optional trailing + -> (reg, off, post)"""
    m = re.fullmatch(r'\[\s*(s\d+)\s*(?:([+-])\s*([^\]]+))?\]\s*(\+)?', t.strip(), re.I)
    if not m:
        raise AsmError(f"bad memory operand '{t}'")
    reg = parse_reg(m.group(1), 'S')
    off = 0
    if m.group(3):
        off = parse_int(m.group(3)) * (-1 if m.group(2) == '-' else 1)
    return reg, off, m.group(4) is not None


def assemble(src_lines):
    # pass 1: labels and instruction list
    items, labels = [], {}
    for lineno, raw in enumerate(src_lines, 1):
        line = raw.split(';', 1)[0].strip()
        while True:
            m = re.match(r'^([A-Za-z_]\w*)\s*:\s*(.*)$', line)
            if not m:
                break
            if m.group(1) in labels:
                raise AsmError(f"line {lineno}: label '{m.group(1)}' defined twice")
            labels[m.group(1)] = len(items)
            line = m.group(2).strip()
        if line:
            items.append((lineno, raw.rstrip('\n'), line))

    # pass 2: encode
    words = []
    for pc, (lineno, raw, line) in enumerate(items):
        try:
            words.append(encode(line, pc, labels))
        except AsmError as e:
            raise AsmError(f"line {lineno}: {e}\n    {raw.strip()}")
    return words, items


def encode(line, pc, labels):
    parts = line.split(None, 1)
    mnem = parts[0].upper()
    ops = split_operands(parts[1]) if len(parts) > 1 else []
    z = False
    if mnem.endswith('.Z'):
        mnem, z = mnem[:-2], True
        if mnem not in Z_OK:
            raise AsmError(f".Z is only allowed on {', '.join(sorted(Z_OK))}")
    if mnem in PSEUDO:
        mnem, ops = PSEUDO[mnem](ops)
    if mnem not in OPS:
        raise AsmError(f"unknown instruction '{mnem}'")
    opcode, fmt, pattern = OPS[mnem]
    if len(ops) != len(pattern):
        raise AsmError(f"{mnem} takes {len(pattern)} operand(s), got {len(ops)}")

    w = opcode << 26
    for (kind, field), tok in zip(pattern, ops):
        if kind in ('V', 'S'):
            w |= parse_reg(tok, kind) << FIELD_SHIFT[field]
        elif kind == 'sh':
            w |= check_range(parse_int(tok), 5, False, 'shift') << 5
        elif kind == 'lane':
            w |= check_range(parse_int(tok), 4, False, 'lane') << 10
        elif kind == 'imm':
            v = parse_int(tok)
            if mnem == 'SLUI':
                w |= check_range(v, 16, False, 'upper half')
            elif mnem == 'LOOP':
                if v < 1:
                    raise AsmError("LOOP length must be at least 1")
                w |= check_range(v, 18, False, 'loop length')
            else:
                w |= check_range(v, 18, True, 'immediate')
        elif kind == 'mem':
            reg, off, post = parse_mem(tok)
            w |= reg << 18
            w |= (1 << 17) if post else 0
            w |= check_range(off, 17, True, 'offset')
        elif kind == 'memr':
            reg, off, post = parse_mem(tok)
            if off or post:
                raise AsmError(f"{mnem} takes a plain [sX] base")
            w |= reg << 18
        elif kind == 'off':
            if re.fullmatch(r'[A-Za-z_]\w*', tok):
                if tok not in labels:
                    raise AsmError(f"unknown label '{tok}'")
                off = labels[tok] - (pc + 1)
            else:
                off = parse_int(tok)
            w |= check_range(off, 18, True, 'branch offset')
    if z:
        w |= 1
    return w


def write_outputs(words, items, base):
    name = re.sub(r'\W', '_', os.path.basename(base))
    with open(base + '.hex', 'w') as f:
        for w in words:
            f.write(f'{w:08X}\n')
    with open(base + '.lst', 'w') as f:
        for pc, (w, (lineno, raw, _)) in enumerate(zip(words, items)):
            f.write(f'{pc:03X}  {w:08X}  {raw.strip()}\n')
    with open(base + '.h', 'w') as f:
        f.write(f'/* Generated by tools/asm.py from {name}.s - do not edit */\n')
        f.write('#include <stdint.h>\n\n')
        f.write(f'static const uint32_t prog_{name}[] = {{\n')
        for pc, (w, (lineno, raw, _)) in enumerate(zip(words, items)):
            f.write(f'    0x{w:08X},  /* {pc:3d}: {raw.strip()[:60]} */\n')
        f.write('};\n')
        f.write(f'#define PROG_{name.upper()}_LEN {len(words)}u\n')


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 1
    src = argv[1]
    base = os.path.splitext(src)[0]
    if '-o' in argv:
        base = argv[argv.index('-o') + 1]
    with open(src) as f:
        lines = f.readlines()
    try:
        words, items = assemble(lines)
    except AsmError as e:
        print(f"{src}: error: {e}", file=sys.stderr)
        return 1
    d = os.path.dirname(base)
    if d:
        os.makedirs(d, exist_ok=True)
    write_outputs(words, items, base)
    print(f"{src}: {len(words)} instructions -> {base}.hex / .h / .lst")
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
