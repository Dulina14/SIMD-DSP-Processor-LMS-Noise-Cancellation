; vector_add.s  -  c = a + b
; Args (from ARM): s1 = DDR address of a, s2 = DDR address of b,
;                  s3 = DDR address of c, s4 = n (multiple of 8, up to 4096)

        SLI     s5, 0            ; DMEM address of a
        SLI     s6, 4096         ; DMEM address of b
        SLI     s7, 8192         ; DMEM address of c
        SADD    s8, s4, s4       ; bytes = 2 * n
        DMARD   s1, s5, s8       ; a: DDR -> DMEM
        DMARD   s2, s6, s8       ; b: DDR -> DMEM
        SSRA    s9, s4, 3        ; rows = n / 8
        DMAWAIT 1                ; wait for both reads
        LOOP    s9, 4
          VLD   v1, [s5]+        ; 8 elements of a
          VLD   v2, [s6]+        ; 8 elements of b
          VADD  v3, v1, v2       ; 8 additions at once
          VST   v3, [s7]+
        SLI     s7, 8192         ; reset pointer
        DMAWR   s3, s7, s8       ; c: DMEM -> DDR
        DMAWAIT 2
        HALT
