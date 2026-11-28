create_clock -name fabric -period 20.345052 [get_ports clk_audio]
# Mode-0 SPI is asynchronous; the bridge oversamples through two flops.
set_false_path -from [get_ports {host_sck host_mosi ctrl_cs_n dsp_cs_n}]
set_false_path -to [get_ports {host_miso_out host_miso_oe}]
# M3 only feeds its own edge counter. The Gray-coded copy crosses into the
# fabric clock through two flops: bound its skew to one RMII period.
create_clock -name rmii -period 20.000 [get_ports clk_rmii]
set_max_delay 20.0 -from [get_clocks rmii] -to [get_clocks fabric]
set_false_path -hold -from [get_clocks rmii] -to [get_clocks fabric]
