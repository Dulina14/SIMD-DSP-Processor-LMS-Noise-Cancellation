; matmul_8x8.s  -  Y = K . X + A   (8 x 8, Q1.15)
; DMEM layout: K at 0, X at 64, A at 128, Y at 192
; (load K, X, A with DMARD + DMAWAIT first, as in vector_add.s)

        SLI     s5, 64
        VLD     v0, [s5]+        ; X row 0   (rows of X stay in v0-v7)
        VLD     v1, [s5]+
        VLD     v2, [s5]+
        VLD     v3, [s5]+
        VLD     v4, [s5]+
        VLD     v5, [s5]+
        VLD     v6, [s5]+
        VLD     v7, [s5]+        ; X row 7
        SLI     s6, 0            ; K row pointer
        SLI     s7, 128          ; A row pointer
        SLI     s8, 192          ; Y row pointer
        SLI     s9, 8
        LOOP    s9, 13           ; one pass per row i of Y
          VLD     v8, [s6]+      ; K row i
          VLD     v10, [s7]+     ; A row i (bias)
          VEMAC.Z v0, v8, 0      ; acc  = K[i][0] * X row 0
          VEMAC   v1, v8, 1      ; acc += K[i][1] * X row 1
          VEMAC   v2, v8, 2
          VEMAC   v3, v8, 3
          VEMAC   v4, v8, 4
          VEMAC   v5, v8, 5
          VEMAC   v6, v8, 6
          VEMAC   v7, v8, 7
          VRDACC  v9, 15         ; v9 = row i of K * X
          VADD    v9, v9, v10    ; + bias row i (no separate accumulator block)
          VST     v9, [s8]+      ; store row i of Y
        HALT
