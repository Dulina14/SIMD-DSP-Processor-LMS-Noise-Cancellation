; DMARD with a DDR address that is not 16-byte aligned -> ERR_CODE 2, ERR_PC 3
        SLI     s1, 8
        SLI     s2, 0
        SLI     s3, 16
        DMARD   s1, s2, s3
        HALT
