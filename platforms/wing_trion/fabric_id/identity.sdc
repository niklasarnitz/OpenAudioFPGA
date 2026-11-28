# PLL_TL0 CLKOUT0 = E3 and PLL_BL0 CLKOUT1 = R2, as in the product image.
create_clock -name fabric -period 20.345052 [get_ports clk_audio]
create_clock -name ref -period 40.000 [get_ports clk_ref]
# Mode-0 SPI is asynchronous; the bridge oversamples through two flops.
set_false_path -from [get_ports {host_sck host_mosi ctrl_cs_n dsp_cs_n}]
set_false_path -to [get_ports {host_miso_out host_miso_oe}]
# R2 feeds its own edge counter and the DSP CLKIN pads. The Gray-coded count
# crosses into the fabric clock through two flops: bound its skew to one R2
# period.
set_max_delay 40.0 -from [get_clocks ref] -to [get_clocks fabric]
set_false_path -hold -from [get_clocks ref] -to [get_clocks fabric]
