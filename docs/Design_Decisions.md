# Design Decisions and History

## 1. Version 1: fixed-function matrix accelerator

The first concept ([../diagrams/archive/SIMD_Processor_Architecture_v1.png](../diagrams/archive/SIMD_Processor_Architecture_v1.png)) was a hardware accelerator for one operation:

**Y = K · X + A**, with K and X as INT8, and A and Y as INT32.

- 8 INT8 multipliers, an adder tree and a separate accumulator block
- Four DMAs (K, X, A, Y), one per Zynq HP port (HP0–HP3)
- Ping-pong BRAMs for K and X, FIFOs for A and Y, skid buffers and width adapters
- A "DMA Controller" block that walked through the tiles of a large matrix (for example a 256×256 matrix as 8×8 tiles)

It was a good accelerator, but the course brief asks for a **programmable SIMD processor with its own ISA**: instruction memory, scalar/vector/matrix operations, and an application demo such as an LMS filter.

## 2. Lecturer feedback and how it was addressed

| Feedback | Response in version 2 |
|---|---|
| **"Remove the accumulator; the SIMD processor itself can add the matrices."** | The bias add A is just a matrix addition, which the processor must support anyway, so it is now an ordinary `VADD` instruction. The running sum of a multiply-accumulate lives in the accumulator register that is already inside each lane's DSP48E1 slice, so there is no separate accumulator block. This also removed FIFO A, ADPT A, DMA A and one HP port. |
| **"There is no separate thing called a DMA controller."** | Alex Forencich's `axi_dma_rd` / `axi_dma_wr` are complete DMA engines: given an address and a length, they perform the whole AXI transfer. The v1 "DMA Controller" was really a tiling loop, and in a processor that loop belongs to the **program**. The ISA now has `DMARD`, `DMAWR` and `DMAWAIT`, and the Control Unit turns them into DMA descriptors. |

In the reference code (`rtl/third_party/axis-systolic-array/sys/dma_controller.sv`, not published here), the "DMA controller" is only a register bank that passes CPU-written addresses to the DMAs, which supports the lecturer's point.

## 3. Other corrections made during the review

| v1 assumption | Correction |
|---|---|
| Zynq-7010 has 60 DSP48E1 slices | It has **80** (60 is the number of 36-Kb BRAMs) |
| Four HP ports give zero contention | HP0/HP1 share one DDR port and HP2/HP3 share another. AXI read and write channels already run in parallel, so **one 64-bit HP port** (about 800 MB/s each way at 100 MHz) is plenty for 8 lanes. |
| Skid buffers needed before the BRAMs | A BRAM accepts a write every cycle and never back-pressures, so they are not needed |
| DMA can fetch an 8×8 tile of a large matrix | Alex's DMA copies one continuous block per descriptor. An 8×8 tile of a 256×256 matrix is 8 separate short rows, so the ARM stores matrices **tile by tile** (tile-major). |
| INT8 data | Too coarse for LMS weights and step size. Changed to **16-bit Q1.15** with 48-bit accumulators (still one DSP48E1 per lane, since it multiplies 25×18 bits). |
| Hardware ping-pong swap bit | Double buffering is done by the program: `DMARD` into Buffer B, compute on Buffer A, `DMAWAIT`, then swap addresses |

## 4. Version 2: programmable SIMD processor

Added: Instruction Memory, Control Unit (fetch → decode → issue), Scalar Register File + Scalar ALU, Vector Register File, 8 general PEs with accumulators, a reduction adder tree used only by `VDOT` / `VRSUM`, and a banked Local Data Memory with Buffer A / Buffer B. Removed: Accumulator, FIFO A, FIFO Y, DMA A, ADPT A, skid buffers, HP1–HP3, and the separate "DMA Controller".

Diagram versions:

- [archive/SIMD_Processor_Architecture_v2.drawio](../diagrams/archive/SIMD_Processor_Architecture_v2.drawio): first v2 draft, with an added Scalar ALU and the SLD/SST path
- [SIMD_Processor_Architecture_v2_2.drawio](../diagrams/SIMD_Processor_Architecture_v2_2.drawio): current version, with the reduction tree drawn as part of the SIMD Lanes block

## 5. Key ISA choices

| Choice | Reason |
|---|---|
| 8 lanes, parameterised | 8 × 16-bit = 128-bit rows; LMS with 8 taps fits one register; the lane-count sweep (2/4/8/16) gives a speed vs resource study |
| 16 vector registers | Matrix multiply needs 11; 4-bit fields fit the 32-bit format; only 2,048 bits |
| Q1.15 + 48-bit accumulators | Fractions for DSP; the accumulator holds 2^17 products without overflow |
| Saturation instead of wrap-around | A wrap turns a large positive value into a large negative one (for example an audible click) |
| `VEMAC` (multiply by one lane of another register) | Matrix multiply takes a whole row of K with one `VLD` instead of 8 scalar loads |
| `VSLIDE` | One-instruction delay line for FIR / LMS filters |
| Zero-overhead `LOOP`, post-increment addressing | Throughput: no branch or pointer-update instructions in inner loops |
| `SOUT` + RESULT registers | Single results (such as a dot product) go to the ARM without a DMA |
| No forwarding in version 1 | Simpler RTL first; forwarding is a planned, measured optimisation |
