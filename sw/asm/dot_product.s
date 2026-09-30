; dot_product.s  -  s10 = a . b  (long vectors, e.g. n = 256)
; Args: s1 = DDR address of a, s2 = DDR address of b, s4 = n (multiple of 8)
; Result: RESULT0 (Q17.15)

        SLI     s5, 0
        SLI     s6, 4096
        SADD    s8, s4, s4       ; bytes = 2 * n
        DMARD   s1, s5, s8
        DMARD   s2, s6, s8
        SSRA    s9, s4, 3        ; 32 rounds for n = 256
        DMAWAIT 1
        VACLR                    ; acc[0..7] = 0
        LOOP    s9, 3
          VLD   v1, [s5]+
          VLD   v2, [s6]+
          VMAC  v1, v2           ; acc[i] += a[i] * b[i]   (each lane sums its share)
        VRSUM   s10, 15          ; adder tree adds the 8 partial sums
        SOUT    s10, 0           ; ARM reads it from RESULT0
        HALT
