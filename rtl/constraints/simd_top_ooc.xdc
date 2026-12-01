# Clock for building simd_top on its own (out-of-context): 100 MHz.
# In the block design the clock comes from FCLK_CLK0 and Vivado derives it.
create_clock -name clk -period 10.000 [get_ports clk]
