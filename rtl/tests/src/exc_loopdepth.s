; A third nested LOOP -> ERR_CODE 6 (LOOP_DEPTH), ERR_PC 3
        SLI     s1, 2
        LOOP    s1, 3
        LOOP    s1, 2
        LOOP    s1, 1
        NOP
        HALT
