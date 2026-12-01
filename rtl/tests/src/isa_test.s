; isa_test.s - exercises the instructions the four kernels don't use.
; Every result is worked out by hand and checked through RESULT0-7.

; RESULT0: SLI + SLUI build a 32-bit constant                 -> 0x12345678
        SLI     s1, 0x5678
        SLUI    s1, 0x1234
        SOUT    s1, 0

; RESULT1: nested LOOPs that END ON THE SAME instruction       -> 15
        SLI     s3, 3
        SLI     s4, 5
        SLI     s2, 0
        LOOP    s3, 2            ; outer body: the next 2 instructions
        LOOP    s4, 1            ; inner body: the next 1 instruction
        SADDI   s2, s2, 1        ; last instruction of BOTH loops
        LOOP    s0, 1            ; count 0: the body must be SKIPPED
        SADDI   s2, s2, 100
        SOUT    s2, 1

; RESULT2: BNE loop (10 x 2 = 20), BLT taken (+100), JMP over a bad SLI -> 120
        SLI     s5, 10
        SLI     s6, 0
again:  SADDI   s6, s6, 2
        SADDI   s5, s5, -1
        BNE     s5, s0, again
        SLI     s7, -5
        BLT     s7, s0, neg      ; -5 < 0: taken
        SLI     s6, 999          ; skipped
neg:    SADDI   s6, s6, 100
        JMP     over
        SLI     s6, 777          ; skipped
over:   BEQ     s6, s0, over     ; not taken (s6 != 0)
        SOUT    s6, 2

; RESULT3: SMUL 0.5 x -0.75 in Q1.15                          -> -12288
; RESULT4: (-12288 >>> 2) << 4                                -> -49152
        SLI     s8, 16384
        SLI     s9, -24576
        SMUL    s10, s8, s9, 15
        SOUT    s10, 3
        SSRA    s11, s10, 2
        SSLL    s11, s11, 4
        SOUT    s11, 4

; RESULT5: SST saturates 40000 -> 32767, plus 777 through SST/SLD with
;          offsets and post-increment                         -> 33544
        SLI     s12, 40000
        SLI     s13, 100         ; DMEM address 100
        SST     s12, [s13]+      ; DMEM[100] = 32767 (sets STATUS.SAT), s13 = 101
        SLI     s12, 777
        SST     s12, [s13+4]     ; DMEM[105] = 777
        SLD     s14, [s13-1]     ; DMEM[100] -> 32767
        SLD     s15, [s13+4]     ; DMEM[105] -> 777
        SADD    s14, s14, s15
        SOUT    s14, 5

; Vectors. Build v2 = [8,7,...,1] and v4 = [7,6,...,0] with VSLIDE, then
; v3 = VPERM(v2, v4) = [1,2,...,8]: lane i holds k = i + 1.
        SLI     s1, 1
        SLI     s2, 2
        SLI     s3, 3
        VBCAST  v2, s0
        VBCAST  v4, s0
        SLI     s5, 1
        SLI     s9, 8
        LOOP    s9, 4
          SADDI   s6, s5, -1
          VSLIDE  v4, v4, s6     ; v4 = [k-1, older ...]
          VSLIDE  v2, v2, s5     ; v2 = [k,   older ...]
          SADDI   s5, s5, 1
        VPERM   v3, v2, v4       ; v3[i] = v2[7-i] = i+1
        VBCAST  v1, s3           ; v1 = 3 in every lane
        VMUL    v5, v3, v1, 0    ; 3k
        VSUB    v6, v5, v3       ; 2k
        VSADD   v6, v6, s1       ; 2k+1

; RESULT6: sum (2k+1)k = 444, plus sum k^2 = 204 through VST/VLD -> 648
        VDOT    s7, v6, v3, 0
        SLI     s13, 200
        VST     v3, [s13]+       ; DMEM[200..207] = v3, s13 = 208
        VLD     v8, [s13-8]      ; v8 = v3
        VDOT    s8, v8, v8, 0
        SADD    s7, s7, s8
        SOUT    s7, 6

; RESULT7: acc = k^2 - 3k + 2k = k^2 - k (VMAC.Z, VMSU, VSMAC)
;          VRSUM = 168, then VRDACC and VDOT with v3: sum k^3 - k^2 = 1092
;          RESULT7 = 168 x 10000 + 1092                     -> 1681092
        VMAC.Z  v3, v3
        VMSU    v3, v1
        VSMAC   v3, s2
        VRSUM   s9, 0
        VRDACC  v7, 0
        VDOT    s10, v7, v3, 0
        SLI     s11, 10000
        SMUL    s12, s9, s11, 0
        SADD    s12, s12, s10
        SOUT    s12, 7
        VDOT    s15, v3, v3, 0   ; result nobody reads: HALT must wait for it (DRAIN)
        HALT
