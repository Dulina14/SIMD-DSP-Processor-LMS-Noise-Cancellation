; dma_copy.s  -  DMA bandwidth test: DDR -> DMEM -> DDR, no computing
; Args: s1 = DDR source, s3 = DDR destination, s4 = bytes (multiple of 16, <= 32768)
; CYCLES (read by the ARM) covers both transfers.

        SLI     s5, 0            ; DMEM address 0
        DMARD   s1, s5, s4       ; DDR -> DMEM
        DMAWAIT 1
        DMAWR   s3, s5, s4       ; DMEM -> DDR
        DMAWAIT 2
        HALT
