# Third-party RTL

`axis-systolic-array/ext/` contains modules from **Alex Forencich's** open-source libraries, under the **MIT licence** (the licence text is kept at the top of every file):

- [verilog-axi](https://github.com/alexforencich/verilog-axi): `axi_dma_rd`, `axi_dma_wr`, `axil_*` register interface, `axi_crossbar*`, `axi_register_*`, `arbiter`, `priority_encoder`
- [verilog-axis](https://github.com/alexforencich/verilog-axis): `axis_adapter`

These copies come from the *axis-systolic-array* reference project, which modified them (active-low `rstn` reset, packed descriptor `tdata` ports). Because the port names differ from Alex Forencich's originals, do not mix these files with files taken directly from his repositories.

In this design they provide the **DMA Read** and **DMA Write** blocks (with `axis_adapter` for 64-bit ↔ N×16-bit width conversion) and the AXI-Lite register interface.
