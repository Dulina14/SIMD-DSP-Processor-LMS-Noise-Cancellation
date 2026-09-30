# RTL

The RTL has not been written yet. Planned modules (SystemVerilog, parameterised by N lanes and W bits):

| Module | Contents |
|---|---|
| `simd_top` | Top level: AXI-Lite slave, DMA interfaces, IRQ |
| `simd_csr` | Control / Status Registers, ARG and RESULT registers, IMEM write window |
| `simd_imem` | Instruction Memory (1 BRAM) |
| `simd_ctrl` | Control Unit: fetch, decode, scoreboard, `LOOP` stack, DMA descriptor issue, exceptions |
| `simd_srf`, `simd_salu` | Scalar Register File and Scalar ALU |
| `simd_vrf` | Vector Register File (2 read + 1 write ports) |
| `simd_pe` | One lane: DSP48E1-based add / sub / mul / MAC with 48-bit accumulator, round and saturate |
| `simd_redtree` | Pipelined reduction adder tree (log2 N stages) for `VDOT` / `VRSUM` |
| `simd_dmem` | Local Data Memory: N BRAM banks, dual-port (lanes + DMA) |

Third-party modules used for the AXI side are in [third_party/](third_party/).
