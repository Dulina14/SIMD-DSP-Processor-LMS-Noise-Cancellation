; lms_anc.s  -  LMS adaptive noise canceller, 8 taps (Q1.15)
; Args (from ARM): s1 = DDR address of u(n) (reference noise)
;                  s2 = DDR address of d(n) (signal + noise)
;                  s3 = DDR address of e(n) (output = cleaned signal)
;                  s4 = number of samples n (multiple of 8, up to 4096)
;                  s13 = 2*mu (step size, Q1.15)
; Registers kept for the whole run: v1 = weights w0..w7, v2 = delay line

; ---- 1. Load the sample blocks: DDR -> Local Data Memory ----
        SLI     s5, 0            ; DMEM address of the u block   (Buffer A)
        SLI     s6, 4096         ; DMEM address of the d block   (Buffer A)
        SLI     s7, 8192         ; DMEM address of the e block   (Buffer B)
        SADD    s8, s4, s4       ; bytes = 2 * n
        DMARD   s1, s5, s8       ; u(n): DDR -> DMEM
        DMARD   s2, s6, s8       ; d(n): DDR -> DMEM
        VBCAST  v1, s0           ; weights w = 0
        VBCAST  v2, s0           ; delay line x = 0
        DMAWAIT 1                ; wait until both blocks have arrived

; ---- 2. LMS loop: 9 instructions per sample, no branch cost ----
        LOOP    s4, 9
          SLD    s10, [s5]+        ; u(n)
          VSLIDE v2, v2, s10       ; x = [u(n) ... u(n-7)]
          VDOT   s11, v1, v2, 15   ; y(n) = w . x   (8 PEs + adder tree)
          SLD    s12, [s6]+        ; d(n)
          SSUB   s12, s12, s11     ; e(n) = d(n) - y(n)
          SST    s12, [s7]+        ; store e(n)
          SMUL   s14, s12, s13, 15 ; g = 2mu * e(n)
          VSMUL  v3, v2, s14, 15   ; g * x
          VADD   v1, v1, v3        ; w = w + g * x

; ---- 3. Send the result back: Local Data Memory -> DDR ----
        SLI     s7, 8192
        DMAWR   s3, s7, s8       ; e(n): DMEM -> DDR
        DMAWAIT 2
        HALT                     ; DONE + interrupt to the ARM
