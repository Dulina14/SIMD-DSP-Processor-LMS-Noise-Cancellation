"""Encoding test vectors from docs/ISA_Specification.md section 4."""
import asm
CASES = [
    ("VADD v3, v1, v2",     0x80C48000),
    ("VLD v1, [s5]+",       0x60560000),
    ("VDOT s11, v1, v2, 15", 0xC2C481E0),
    ("VEMAC.Z v0, v8, 3",   0xB0020C01),
    ("LOOP s9, 4",          0x50240004),
]
bad = 0
for src, exp in CASES:
    got = asm.encode(src, 0, {})
    ok = got == exp
    bad += not ok
    print(f"{'ok ' if ok else 'BAD'} {src:24s} {got:08X}  expected {exp:08X}")
print("PASS" if bad == 0 else "FAIL")
