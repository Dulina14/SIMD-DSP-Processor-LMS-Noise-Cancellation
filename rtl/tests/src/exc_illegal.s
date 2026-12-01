; VLDS is not in version 1 -> ERROR, ERR_CODE 1 (ILLEGAL_OP), ERR_PC 2
        SLI     s1, 1
        NOP
        VLDS    v1, [s1], s2
        HALT
