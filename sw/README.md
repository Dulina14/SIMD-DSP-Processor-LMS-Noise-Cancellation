# Software

| Folder | Contents |
|---|---|
| `asm/` | Assembly programs. `asm/build/` = machine code made by `tools/asm.py` (`.hex` for testbenches, `.h` for C, `.lst` listing). |
| `driver/` | `simd.h`, `simd.c`: bare-metal driver (registers, program load, run/wait, interrupt, cache, timing). `simd_regs.h` is the older register-only draft. |
| `apps/` | `simd_demo.c`: on-board tests, benchmarks and the LMS demo. |
| `host/` | `plot_uart.py`: captures the demo from the UART, plots it, writes WAV files. |

Rebuild the program headers after changing any `.s` file (from the repository root):

```
python tools/asm.py sw/asm/lms_anc.s -o sw/asm/build/lms_anc
```

## Running on the Zybo Z7-10 (Vitis 2026.1)

> **Full guide (hardware + software together, Vivado/Vitis 2025): [hw/README.md](../hw/README.md).** The short version below covers only the Vitis part.

1. **Platform:** File → New Component → Platform. Select the `.xsa` exported from the block design (with bitstream), OS *standalone*, processor *ps7_cortexa9_0*. Build it.
2. **Application:** File → New Component → Application, name `simd_demo`, on that platform, starting from *Empty Application (C)*.
3. **Sources:** import into the application's `src/`:
   - `sw/apps/simd_demo.c`
   - `sw/driver/simd.c`, `sw/driver/simd.h`
   - every `.h` in `sw/asm/build/`
4. **Clock:** `SIMD_CLK_MHZ` at the top of `simd_demo.c` must equal FCLK_CLK0 in the block design (50 for now). It only affects the printed times.
5. **Board:** jumper JP5 on **JTAG**, USB cable in the PROG/UART port, power on.
6. **Run:** build, then Run (hardware). Vitis programs the FPGA and starts the program.
7. **See the output:** either a serial terminal at 115200 baud on the Zybo's COM port, or close any terminal and run
   `python sw/host/plot_uart.py COM5` (your COM number; `pip install pyserial matplotlib` once). Start the script first, then run the program. Plot and WAV files go to `results/lms/`.

Expected output (numbers will differ slightly):

```
==== EN4021 SIMD processor: board test (50 MHz) ====
  HW_PARAMS = 0x0A0E1008 (N = 8 lanes)
  registers      PASS
  isa_test       PASS
  ...
  lms_anc        PASS
  dma_copy       PASS
  cache lesson   PASS
  interrupt      PASS
==== 10 passed, 0 failed ====
BEGIN_LMS 4096 8000
...
```

## If something fails

| Symptom | Likely cause |
|---|---|
| HW_PARAMS is 0 or 0xFFFFFFFF, or the program hangs on the first register access | Bitstream not loaded, or `s_axil` not at 0x43C0_0000 (Address Editor) |
| Every test after `registers` times out | `rstn` or `clk` of `simd_top` not connected, or FCLK_CLK0 not enabled |
| `exception` passes but the DMA tests give ERROR code 5 (DMA_ERROR) | `m_axi` cannot reach DDR: check the HP0 address segment in the Address Editor |
| Results wrong only for DMA tests, right in `isa_test` | Missing cache flush / invalidate, or HP0 data width not 64 bits |
| `interrupt` fails but everything else passes | `irq` not connected to IRQ_F2P, or the GIC lookup macro differs in your BSP (see `simd_irq_init` in `simd.c`). Polling still works. |
| Compile error about `XPAR_...` in `simd.c` | GIC macro name differs in your BSP: open `xparameters.h`, find the SCUGIC entry and use it in `simd_irq_init`. |
