; SLD past the end of Local Data Memory -> ERR_CODE 3, ERR_PC 2
        SLI     s1, 16383
        SLD     s2, [s1]         ; last element: fine
        SLD     s2, [s1+1]       ; 16384: out of range
        HALT
