# Example programs

Programs in the SIMD processor's assembly language (see [../../docs/ISA_Specification.md](../../docs/ISA_Specification.md)). All use N = 8 lanes and Q1.15 data. Arguments arrive in scalar registers from the ARM's ARG registers (ARGk → sk at START).

| File | What it does |
|---|---|
| [vector_add.s](vector_add.s) | c = a + b for n elements |
| [dot_product.s](dot_product.s) | a · b for long vectors (VMAC loop + VRSUM) |
| [matmul_8x8.s](matmul_8x8.s) | Y = K · X + A for 8×8 matrices |
| [lms_anc.s](lms_anc.s) | LMS adaptive noise canceller, 8 taps |

> These programs have not been assembled or run yet. The assembler and golden-model simulator are the next step of the project.
