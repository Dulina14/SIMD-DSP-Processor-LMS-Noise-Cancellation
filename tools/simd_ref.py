"""
simd_ref.py - bit-exact reference models of the SIMD processor's kernels.

Every function follows the ISA arithmetic exactly (ISA spec section 3):
round half up before a right shift, saturate (never wrap) when a value is
written into a 16-bit element. Used to make expected results for the RTL
testbenches and for the board demo.
"""


def sat16(v):
    return max(-32768, min(32767, v))


def sat32(v):
    return max(-(1 << 31), min((1 << 31) - 1, v))


def rnd(v, sh):
    """round half up, then arithmetic shift right"""
    return v if sh == 0 else (v + (1 << (sh - 1))) >> sh


def wrap32(v):
    v &= 0xFFFFFFFF
    return v - (1 << 32) if v & 0x80000000 else v


def vector_add(a, b):
    return [sat16(x + y) for x, y in zip(a, b)]


def dot_product(a, b, sh=15, lanes=8):
    """VACLR; loop: VMAC; VRSUM sh"""
    acc = [0] * lanes
    for k in range(0, len(a), lanes):
        for i in range(lanes):
            acc[i] += a[k + i] * b[k + i]
    return sat32(rnd(sum(acc), sh))


def matmul_bias(K, X, A, sh=15):
    """Y = K.X + A, 8x8, as matmul_8x8.s: VEMAC chain, VRDACC sh, VADD"""
    n = len(K)
    Y = []
    for i in range(n):
        row = []
        for j in range(n):
            acc = sum(K[i][k] * X[k][j] for k in range(n))
            row.append(sat16(sat16(rnd(acc, sh)) + A[i][j]))
        Y.append(row)
    return Y


def lms_anc(u, d, mu2, taps=8):
    """
    Bit-exact model of lms_anc.s (one instruction at a time).
    u, d: lists of int16 (Q1.15). mu2: 2*mu in Q1.15.
    Returns (e, w, sat_flag): e = stored outputs, w = final weights.
    """
    w = [0] * taps
    x = [0] * taps
    e_out = []
    sat_flag = False
    mu2_16 = sat16(mu2)
    for n in range(len(u)):
        s10 = u[n]                                   # SLD (sign-extended)
        x = [sat16(s10)] + x[:-1]                    # VSLIDE
        y = sum(wi * xi for wi, xi in zip(w, x))     # VDOT: products, tree sum
        s11 = sat32(rnd(y, 15))
        if s11 != rnd(y, 15):
            sat_flag = True
        s12 = wrap32(d[n] - s11)                     # SSUB (32-bit)
        st = sat16(s12)                              # SST
        if st != s12:
            sat_flag = True
        e_out.append(st)
        g = wrap32(rnd(sat16(s12) * mu2_16, 15))     # SMUL sh = 15
        g16 = sat16(g)
        v3 = []
        for xi in x:                                 # VSMUL sh = 15
            r = rnd(xi * g16, 15)
            v3.append(sat16(r))
            if sat16(r) != r:
                sat_flag = True
        nw = []
        for wi, vi in zip(w, v3):                    # VADD
            nw.append(sat16(wi + vi))
            if sat16(wi + vi) != wi + vi:
                sat_flag = True
        w = nw
    return e_out, w, sat_flag


def lms_float(u, d, mu2, taps=8):
    """Floating-point LMS (same algorithm, no rounding) for comparison."""
    w = [0.0] * taps
    x = [0.0] * taps
    e_out = []
    for n in range(len(u)):
        x = [u[n]] + x[:-1]
        y = sum(a * b for a, b in zip(w, x))
        e = d[n] - y
        e_out.append(e)
        w = [wi + mu2 * e * xi for wi, xi in zip(w, x)]
    return e_out, w
