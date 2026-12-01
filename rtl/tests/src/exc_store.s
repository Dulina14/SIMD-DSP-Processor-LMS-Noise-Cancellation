; SST past the end of Local Data Memory -> ERR_CODE 3 at PC 2.
; The address wraps to 0 inside the hardware, so if the faulting store were
; executed anyway, DMEM[0] would become 1234: the testbench checks it stays 0.
        SLI     s1, 16384
        SLI     s2, 1234
        SST     s2, [s1]
        HALT
