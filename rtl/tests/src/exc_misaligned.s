; VLD from an address that is not a multiple of 8 -> ERR_CODE 2, ERR_PC 1
        SLI     s1, 3
        VLD     v1, [s1]
        HALT
