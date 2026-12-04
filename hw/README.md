# Running the SIMD processor on the Zybo (PL + PS)

This guide takes the repository from source code to the SIMD processor running on the board, with the ARM
driving it and printing test results. It is written for **Vivado and Vitis 2025.x** and works for both the
**Zybo Z7-10** and the **original Zybo**: both use the same chip (xc7z010clg400-1), and only the board
preset differs.

> **Status:** nothing in this guide has been run on a board yet. The RTL passes every simulation test, the
> C code compiles on a PC (not yet in Vitis), and `hw/create_soc.tcl` follows the steps in Part A3, but none of it has been run in
> Vivado 2025 yet. If a step behaves differently from what is written here, use Part E, and please update
> this file.

---

## How the PL and PS fit together

```
           Zynq-7010 chip
 ┌───────────────────────────────────────────────────────────────┐
 │  PS (ARM Cortex-A9)                PL (FPGA fabric)            │
 │  runs simd_demo.elf                runs the bitstream          │
 │                                                               │
 │  M_AXI_GP0 ──── SmartConnect ────► simd_top: s_axil           │   registers + program, at 0x43C0_0000
 │  S_AXI_HP0 ◄─── SmartConnect ◄──── simd_top: m_axi            │   DMA to and from DDR
 │  IRQ_F2P[0] ◄───────────────────── simd_top: irq              │   DONE / ERROR interrupt (GIC ID 61)
 │  FCLK_CLK0 (50 MHz) ─────────────► simd_top: clk              │   the PL clock comes FROM the PS
 │  DDR controller ◄──► DDR3                                     │
 └───────────────────────────────────────────────────────────────┘
```

| Part | Tool | Input | Output |
|---|---|---|---|
| **A. Hardware (PL)** | Vivado | `rtl/src/*.sv`, `hw/create_soc.tcl` | `hw/simd_soc.xsa` (bitstream, PS settings, address map) |
| **B. Software (PS)** | Vitis | `simd_soc.xsa`, `sw/` | `simd_demo.elf` (the ARM program) |
| **C. Run** | Vitis + board | both | test results on the serial port |

**The `.xsa` file connects the two sides.** Vivado writes into it the bitstream, the PS configuration (clocks,
DDR settings) and the address of every PL block. Vitis builds the ARM's board support package from it.
When you press **Run** in Vitis, it does all of this in one step:
1. programs the PL with the bitstream,
2. runs `ps7_init`, which sets up DDR and switches on FCLK_CLK0 (the PL's clock),
3. loads the ELF into DDR and starts the ARM.

Until step 2 has run, the PL has no clock. A programmed bitstream on its own does nothing until the ARM
software starts.

> **Do Parts A and B before the board arrives.** Neither needs the board. When it arrives, only Part C is
> left, which takes about 10 minutes.

---

## 0. Before you start

- [ ] **Which board do you have?**
  - **Zybo Z7-10** has "ZYBO Z7" printed on it, two HDMI ports and no VGA port.
  - The **original Zybo** has "ZYBO" printed on it and a blue **VGA** port.

  Use `z7-10` or `zybo` below to match.
- [ ] Vivado 2025.x and Vitis 2025.x installed, including the **cable drivers**. The Vivado installer
      offers them; Part E says how to add them afterwards.
- [ ] **Board files** for your Zybo installed in Vivado (step A1).
- [ ] A micro-USB cable that carries data (some charging cables don't).
- [ ] For the LMS plot (optional): Python 3 and `pip install pyserial matplotlib`.
- [ ] **A folder path without spaces.** The Vitis build tools fail on paths with spaces, and
      `E:\UoM\Sem 7\...` has one. Copy or clone the repository to something like `C:\work\simd`, and put the
      Vitis workspace in a folder like `C:\work\vitis_ws`.

---

## Part A: Build the hardware (Vivado, about 15–30 minutes)

### A1. Install the board files (once)

1. Open Vivado 2025.
2. Go to **Tools → Vivado Store… → Boards** tab and search for **Zybo**.
3. Install **Zybo Z7-10** or **Zybo**, whichever matches your board. This needs internet.
4. Restart Vivado.

To check that it worked: **File → Project → New… → Next… → Default Part → Boards** should list your Zybo.
Cancel the wizard afterwards.

### A2. Option 1: the build script (recommended)

In Vivado's **Tcl Console** (bottom of the window), with no project open, type:

```tcl
set BOARD z7-10
source {C:/work/simd/hw/create_soc.tcl}
```

- Use `set BOARD zybo` for the original Zybo.
- Use forward slashes in the path, and keep the braces `{ }` around it.

The script then does everything:
1. creates the project in `hw/build/`,
2. builds the block design and wires it,
3. sets the addresses and validates the design,
4. runs synthesis, implementation and bitstream generation,
5. writes **`hw/simd_soc.xsa`**.

The build stages take most of the time. When it finishes, the end of the console output looks like this:

```
==================================================================
 Done. Board z7-10, PL clock 50 MHz
 Worst setup slack (WNS): 4.1 ns   TIMING MET
 Hardware for Vitis:  C:/work/simd/hw/simd_soc.xsa
==================================================================
```

Your WNS number will be different. What matters is that it is **positive**. Now go to A4.

If the script stops with an error, read the first `ERROR:` line and look it up in Part E. You can
also open `hw/build/simd_soc.xpr` to see how far it got, and continue by hand from A3.

### A3. Option 2: the same steps by hand (if the script fails, or to learn the flow)

1. **New project:** RTL Project, location `C:\work\simd\hw\build`. On the **Boards** tab pick your Zybo.
2. **Add sources:** every file in `rtl/src/` **except** `simd_top_stub.v`. **Do not** add
   `rtl/constraints/simd_top_ooc.xdc`; it is only for the standalone timing build. No pin constraints
   (XDC) are needed, because the SIMD processor connects only to the PS and not to any board pins.
3. **Flow Navigator → Create Block Design**, name it `simd_soc`.
4. **Add the Zynq:** **+** → *ZYNQ7 Processing System*. Click the green **Run Block Automation** banner
   and keep *Apply Board Preset* ticked.
5. **Double-click the ZYNQ block** and change these settings:
   - *PS-PL Configuration → AXI Non Secure Enablement → GP Master AXI Interface*: tick **M AXI GP0**
     (usually already on). **Don't** tick *S AXI GP0* under *GP Slave AXI Interface*. That is a different,
     32-bit port, and Connection Automation would wire the DMA to it as well as to HP0.
   - *PS-PL Configuration → HP Slave AXI Interface*: tick **S AXI HP0**, and set its data width to **64**.
   - *Clock Configuration → PL Fabric Clocks*: **FCLK_CLK0** ticked, requested frequency **50** MHz.
   - *Interrupts*: tick **Fabric Interrupts**, then **PL-PS Interrupt Ports → IRQ_F2P[15:0]**.
6. **Add the SIMD processor:** right-click the empty canvas → **Add Module…** → `simd_top`.
7. **Connect it.** The green **Run Connection Automation** banner does most of this:
   - tick `simd_top_0/s_axil` (master = `/processing_system7_0/M_AXI_GP0`);
   - tick `processing_system7_0/S_AXI_HP0` (master = `/simd_top_0/m_axi`);
   - leave all clocks on *Auto*.

   Then check by hand, and add whatever is missing:
   - `simd_top_0/clk` ← `FCLK_CLK0`
   - `simd_top_0/rstn` ← `rst_ps7_0_50M/peripheral_aresetn`
   - `simd_top_0/irq` → `processing_system7_0/IRQ_F2P` (drag a wire from one to the other)
   - `M_AXI_GP0_ACLK` and `S_AXI_HP0_ACLK` on the Zynq ← `FCLK_CLK0`
8. **Address Editor** tab:
   - `simd_top_0/s_axil` must be at **0x43C0_0000**, range **8K**. The driver expects this address
     (`SIMD_BASE` in `sw/driver/simd.h`).
   - Under `simd_top_0/m_axi`, the `S_AXI_HP0` DDR segment must be assigned. If anything says
     *unassigned*, right-click → **Assign All**.
9. **Validate Design** (F6, or the ✓ icon). It must finish with no errors.
10. **Sources** tab → right-click `simd_soc.bd` → **Create HDL Wrapper** → *Let Vivado manage*.
    Then right-click **`simd_soc_wrapper` → Set as Top**, and check that it is the **bold** entry in Design
    Sources. If `simd_top` is still the top, Vivado builds the processor on its own, as if every AXI
    signal were an FPGA pin, and placement fails with *"362 I/O ports ... only 230 available"*.
11. **Generate Bitstream.** Answer Yes to running synthesis and implementation. In the *Launch Runs*
    dialog set **Number of jobs = 2** on a 16 GB PC, and close Vitis and browsers while it builds.
12. **File → Export → Export Hardware** → **Include bitstream** → save as `hw/simd_soc.xsa`.

### A4. Check the hardware before moving on

- **Timing:** *Open Implemented Design → Report Timing Summary*. WNS (worst negative slack) must be **≥ 0**.
  The script also writes `hw/build/timing_summary.rpt`. The design was measured at about 72 MHz on its own,
  so 50 MHz should pass comfortably.
- **Addresses:** in the Address Editor, `s_axil` is at `0x43C0_0000`.
- **Resources (rough guide):** about 8,000 LUTs, 9 BRAM36 and 9 DSPs for the SIMD processor, plus the
  SmartConnects.
- **Save the numbers** from the timing and utilisation reports. They go in the report.

---

## Part B: Build the software (Vitis, about 10 minutes)

### B1. Start Vitis

Open **Vitis 2025** and choose a workspace folder **without spaces**, for example `C:\work\vitis_ws`.

### B2. Create the platform from the .xsa

1. Go to **File → New Component → Platform**.
2. Name it `simd_platform`.
3. Choose **Hardware Design** and browse to `hw/simd_soc.xsa`.
4. Set Operating system to **standalone** and Processor to **ps7_cortexa9_0**.
5. Leave **Generate Boot artifacts** ticked. It creates the FSBL, which you only need for Part D.
6. Click **Finish**.
7. In the **Flow** panel (bottom left), select `simd_platform` and click **Build**.

### B3. Create the application and add the code

1. Go to **File → New Component → Application**.
2. Name it `simd_demo`, select platform `simd_platform` and domain `standalone_ps7_cortexa9_0`, then click
   **Finish**.
3. In the **Vitis Explorer**, right-click `simd_demo → src` → **Import → Files…**, and add:
   - `sw/apps/simd_demo.c`
   - `sw/driver/simd.c`
   - `sw/driver/simd.h`
   - **every** `.h` in `sw/asm/build/`: `dma_copy.h`, `dot_product.h`, `exc_misaligned.h`, `isa_test.h`,
     `lms_anc.h`, `matmul_8x8.h` and `vector_add.h`.

   These headers are the SIMD programs, already assembled into arrays of instruction words.

### B4. Build

In the **Flow** panel, select `simd_demo` and click **Build**. It must end with no errors and produce
`simd_demo.elf`.

`simd.c` sets up interrupts for both kinds of Vitis BSP (`#ifdef SDT`). Vitis 2025 uses the SDT kind, so the
`XPAR_XSCUGIC_0_BASEADDR` branch is the one compiled. If you get a compile error about an `XPAR_...` name,
see Part E.

---

## Part C: Run on the board

### C1. Set up the board

1. **Boot-mode jumper JP5 → JTAG.** The positions are printed on the board (JTAG / QSPI / SD).
2. **Power:** set the power-source jumper (marked USB / WALL) to **USB**. If the board resets by itself
   or USB power is weak, use a 5 V wall adapter with the jumper on *WALL*.
3. Plug the micro-USB cable into the port marked **PROG/UART**. That single cable carries both JTAG
   and the serial port.
4. Switch the board on. The power LED lights up.
5. In Windows **Device Manager → Ports (COM & LPT)**, find the board's **USB Serial Port (COMx)** and
   note the number.

### C2. Open the serial output first

The program prints everything once, right after it starts, so start listening **before** you press Run.
Use one of these, not both (only one program can hold the COM port):

- **Python capture (recommended; it also makes the plot and the WAV files):**
  ```
  cd C:\work\simd
  python sw/host/plot_uart.py COM5
  ```
  Use your own COM number. Wait until it prints `listening on COM5 ...`.
- **A plain terminal:** PuTTY, Tera Term, or the Vitis Serial Monitor. Settings: **115200 baud, 8 data
  bits, no parity, 1 stop bit, no flow control**.

### C3. Run

1. In the Vitis **Flow** panel, select `simd_demo` and click **Run**.
2. Vitis programs the FPGA, initialises the PS and starts the program. The **DONE** LED on the board
   lights up when the FPGA is programmed.

If Vitis runs the program but doesn't program the FPGA, open the launch settings (the gear icon next to
Run) and tick **Program Device**. Check that the bitstream path points at the one from your platform.

### C4. What you should see

```
==== EN4021 SIMD processor: board test (50 MHz) ====
  HW_PARAMS = 0x0A0E1008 (N = 8 lanes)
  registers      PASS
  isa_test       PASS
  expected MISALIGNED at PC 1, got MISALIGNED at PC 1
  exception      PASS
  4096 elements, 0 wrong, ... cycles
  vector_add     PASS
  RESULT0 = ..., C = ..., ... cycles
  dot_product    PASS
  64 outputs, 0 wrong, ... cycles
  matmul_8x8     PASS
  4096 samples, 0 differ from the ARM result
  noise: ... dB -> ... dB  (... dB removed)
  SIMD : ... cycles = ... cycles/sample, ... us at 50 MHz (... us incl. driver)
  ARM  : ... us  ->  ARM / SIMD time = ...
  lms_anc        PASS
  2 x 32768 bytes in ... cycles = ... MB/s (both directions together)
  (ARM memcpy of the same 32 KB: ... us)
  dma_copy       PASS
  without invalidate: ... of 4096 wrong;  with invalidate: 0 wrong
  cache lesson   PASS
  interrupts seen: 1
  interrupt      PASS
==== 10 passed, 0 failed ====

BEGIN_LMS 4096 8000
...                      (4,096 lines of numbers, about 6 seconds at 115200 baud)
END_LMS
```

What each test proves:

| Test | Proves that |
|---|---|
| registers | the ARM reaches the PL over GP0, and the address 0x43C0_0000 is right |
| isa_test, exception | the core executes instructions and reports errors |
| vector_add, dot_product, matmul_8x8 | DMA over HP0 into DDR works, and the vector unit computes correctly |
| lms_anc | the full application matches the ARM's own result bit for bit |
| dma_copy | DMA bandwidth |
| cache lesson | why the driver flushes and invalidates the cache (a demonstration, not a hardware check) |
| interrupt | IRQ_F2P → GIC → the driver's interrupt handler |

`plot_uart.py` saves its output to `results/lms/`:
- `lms_demo.png`: noisy input, cleaned output, and the noise level over time
- `noisy.wav`, `cleaned.wav`, `clean.wav`: listen to the difference
- `board_log.txt`: everything the board printed

### C5. Keep for the report and the demo

- `results/lms/board_log.txt`, which holds the cycle counts, the SIMD vs ARM time, DMA MB/s and the noise
  reduction in dB
- `results/lms/lms_demo.png`
- `hw/build/timing_summary.rpt` and `utilization.rpt`
- A short phone **video** of a working run, in case the live demo fails on the day

To run it again, press **Run** again. It resets and reloads everything.

---

## Part D (optional): boot from an SD card, without the PC

Use this if the demo has to run without Vitis.

1. In Vitis, open **Vitis → Create Boot Image → Zynq** and add, in this order:
   1. the **FSBL** ELF from the platform (`zynq_fsbl.elf` under the platform's export folder), as the
      *bootloader*;
   2. the **bitstream** (`.bit`, in the platform's `hw` folder);
   3. **`simd_demo.elf`**.
2. Create `BOOT.BIN`.
3. Copy `BOOT.BIN` to the root of a **FAT32** micro-SD card.
4. Set JP5 to **SD** and insert the card.
5. Open the serial terminal or `plot_uart.py`, then switch the board on. Press **PS-SRST** to run it again.

---

## Part E: If something goes wrong

### Vivado (Part A)

| Symptom | Cause / fix |
|---|---|
| `Board files for 'z7-10' are not installed` | Do A1, then restart Vivado. If you have the original Zybo, use `set BOARD zybo`. |
| Validate: `FREQ_HZ does not match ... s_axil` or `m_axi` | The clock frequency declared in `rtl/src/simd_top.v` (line with `FREQ_HZ`, now 50000000) must equal FCLK_CLK0. If you changed the clock, change that line too. |
| Validate: segment *unassigned* or *excluded* | Address Editor → right-click → **Assign All**, then check that `s_axil` is at 0x43C0_0000. |
| Add Module doesn't list `simd_top` | Not all `rtl/src` files are in the project, or `simd_top.v` isn't there. Add them and wait for the compile order to update. |
| Synthesis error in an `.sv` file | Check that the file type of the `.sv` files is *SystemVerilog* (Source File Properties). |
| Place: *"IO Placement failed due to overutilization ... 362 I/O ports"*, `clk_IBUF_BUFG is not placed` | The wrong top level: `simd_top` was built on its own instead of the block design. Sources → right-click `simd_soc_wrapper` → **Set as Top** (create the wrapper first if it's missing, step 10), then Generate Bitstream again. |
| Many IP runs fail (`..._processing_system7_0_..._synth_1`, `..._xbar_...`, `..._auto_pc_...`); their `runme.log` says *"The application has run out of memory"* | Too many synthesis processes ran in parallel. Close other programs. Right-click `simd_soc.bd` → **Reset Output Products**, then **Generate Output Products** → *Synthesis Options:* **Global** (one synthesis run instead of one per IP). Run again with **jobs = 2**. Each failed run's log is in `<project>.runs/<run name>/runme.log`. |
| The interconnect in front of HP0 has an `xbar` and `auto_ds`, or two master ports | The DMA is also wired to `S_AXI_GP0`. Untick *S AXI GP0* in the Zynq settings, set the interconnect to 1 master interface, and keep only `M00_AXI → S_AXI_HP0`. |
| Warnings `[PSU-1]`…`[PSU-4]`: *DQS_TO_CLK_DELAY has negative value* | Harmless. These are the DDR trace delays from the Zybo board preset. Ignore them. |
| WNS is negative (timing failed) | Lower the clock to 40 MHz in three places: `set FCLK_MHZ 40` before running the script (or in the ZYNQ dialog), `FREQ_HZ 40000000` in `rtl/src/simd_top.v`, and `SIMD_CLK_MHZ 40.0` in `sw/apps/simd_demo.c`. Rebuild everything. |
| An error that mentions a path, or a file that can't be found | There is a space in the path. Move the repository to `C:\work\simd`. |

### Vitis (Part B)

| Symptom | Cause / fix |
|---|---|
| Platform or application build fails with odd path errors | The workspace path contains a space. Use `C:\work\vitis_ws`. |
| `XPAR_... undeclared` in `simd.c` (`simd_irq_init`) | The GIC macro name differs in your BSP. Open `xparameters.h` in the platform's BSP, search for `SCUGIC`, and use that name in `simd_irq_init`. Polling still works without it; only the *interrupt* test needs it. |
| `prog_..._LEN undeclared` / `isa_test.h: No such file` | Not all headers from `sw/asm/build/` were imported (B3). |
| Numbers with `%f` print as blank | The C library was built without float printing. Add the linker flag `-u _printf_float` (application settings → linker → miscellaneous). |

### On the board (Part C)

| Symptom | Cause / fix |
|---|---|
| Vitis: *No targets found* / cannot connect to the board | Board off, JP5 not on JTAG, cable in the wrong port or charge-only, or cable drivers missing. To add the drivers, close Vivado and Vitis, then run `install_drivers_wrapper.bat` (or `install_drivers`) from `<Vivado install>\data\xicom\cable_drivers\nt64\` as administrator. |
| Nothing at all on the terminal | Wrong COM port, the terminal was opened after the program had already printed (open it first, then Run), or the baud rate isn't 115200. In the platform's BSP settings, *stdout* must be `ps7_uart_1`. |
| The header prints, then it hangs at `registers` | The PL isn't programmed, or `s_axil` isn't at 0x43C0_0000. Reading an empty PL address freezes the ARM. Check *Program Device* (C3) and the Address Editor. |
| `HW_PARAMS = 0x00000000` or `0xFFFFFFFF` | Same as above. |
| `registers` passes, every later test prints `timeout` | The core has no clock or is held in reset: `simd_top/clk` or `rstn` isn't connected, or FCLK_CLK0 isn't enabled. |
| `exception` passes, the DMA tests give `ERROR code 5 (DMA_ERROR)` | `m_axi` can't reach DDR. In the Address Editor, the HP0 DDR segment under `m_axi` must be assigned. |
| Wrong results only in the DMA tests, `isa_test` passes | HP0 data width isn't 64, or the cache flush/invalidate is missing (it's in the code). |
| Only `interrupt` fails | `irq` isn't wired to `IRQ_F2P`, or *Fabric Interrupts* isn't enabled in the ZYNQ settings. |
| `cache lesson` FAIL with `without invalidate: 0 ... wrong` | Not a hardware fault. This test is only a demonstration of what goes wrong without cache handling. |
| `plot_uart.py`: *could not open port* | Another terminal (PuTTY, the Vitis Serial Monitor) has the port open. Close it. |

---

## Part F: After changing something

| You changed | Redo |
|---|---|
| Any RTL file in `rtl/src/` | Part A (run the script again) to get a new `.xsa`. Then in Vitis, recreate `simd_platform` from the new `.xsa` with the same name, and rebuild `simd_demo`. |
| An assembly program in `sw/asm/*.s` | `python tools/asm.py sw/asm/<name>.s -o sw/asm/build/<name>`, then import the new `.h` into `src/` again and rebuild. No Vivado run is needed. |
| Only C code | Rebuild `simd_demo` and Run. |
| The PL clock | All three places listed under *WNS is negative* in Part E. |

**Commit:** `hw/create_soc.tcl` and any source changes. **Don't commit:** `hw/build/` (the Vivado project,
already in `.gitignore`) or the Vitis workspace. `hw/simd_soc.xsa` can be committed so that teammates can
skip Part A.
