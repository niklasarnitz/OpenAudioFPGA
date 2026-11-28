# PLL output clocks enter the core as ports (Interface Designer convention):
# PLL_TL0 CLKOUT0 = E3 (1024 fs), PLL_BL0 CLKOUT0 = 2 x R2 and CLKOUT1 = R2.
# The two BL0 outputs share one VCO and are phase-aligned.
create_clock -name audio -period 20.345052 [get_ports clk_audio]
# PLL_TL0 CLKOUT1 = 2 x CLKOUT0, same VCO, phase-aligned: synchronous with audio.
create_clock -name adda -period 10.172526 [get_ports clk_adda]
create_clock -name rmii -period 20.000 [get_ports clk_rmii]
create_clock -name ref -period 40.000 [get_ports clk_ref]
# SPORT sockets use two phase-aligned copies of the same divided fabric clock.
# Provisional external budget (ns): rising-edge SHARC launch and board flight
# plus return input skew, and DSP receive setup/hold. Signoff needs measured
# skew and the actual SHARC tCO/setup/hold across the board operating range.
create_clock -name sport_ext -period 40.690104
set_input_delay -clock sport_ext -max 22.0 [get_ports dsp*_tx_data*]
set_input_delay -clock sport_ext -min 5.0 [get_ports dsp*_tx_data*]
set_output_delay -clock sport_ext -clock_fall -max 4.0 [get_ports {dsp*_rx_data* dsp*_rx_fs dsp*_tx_fs}]
set_output_delay -clock sport_ext -clock_fall -min -2.5 [get_ports {dsp*_rx_data* dsp*_rx_fs dsp*_tx_fs}]
# Explicit half-bit window: the two clock enables are disjoint, but STA
# otherwise analyzes the coincident audio edge, or 40.69 ns with -multicycle 2.
set_max_delay 20.345 -from [get_clocks audio] -to [get_clocks sport_ext]
set_max_delay 20.345 -from [get_clocks sport_ext] -to [get_clocks audio]
# Asynchronous buffered SPI and forwarded DSP debug port.
set_false_path -from [get_ports {host_sck host_mosi dsp_cs_n ctrl_cs_n dsp*_dpi_miso}]
set_false_path -to [get_ports {host_miso_out host_miso_oe dsp*_dpi_sck dsp*_dpi_sel dsp*_dpi_mosi}]
# SS3 passthrough (G1/W1/V2 -> T12/H13, K15/R12) is combinational as in stock.
set_false_path -from [get_ports ss3_cs_n]
set_false_path -to [get_ports {ss3_sck ss3_mosi adc_cs_n dac_cs_n}]
# Local converter pads are registered on clk_adda as in stock. Converter
# setup/hold and board skew are unknown (localio RESULTS.md section 4); the
# ADC lanes are sampled one 98.304 MHz tick after the ADC clock edge, like
# stock, and K8 is only read back as a start condition. No I/O budget yet.
set_false_path -from [get_ports {adc_data0 adc_data1 adc_data2_in adda_clk_k8_in}]
set_false_path -to [get_ports {adda_mclk_* adda_fsync dac_bclk dac_lrck dac_lrck_n_* dac_data* adc_data2_oe adda_clk_k8_*}]
# Clock counters: the registered Gray-coded RMII and R2 counts cross into the
# E3 domain through two flops. Bound the bus skew to one source period; no
# hold relationship.
set_max_delay 20.0 -from [get_clocks rmii] -to [get_pins {console/rmii_gray_meta[*]~FF|D}]
set_false_path -hold -from [get_clocks rmii] -to [get_pins {console/rmii_gray_meta[*]~FF|D}]
set_max_delay 40.0 -from [get_clocks ref] -to [get_pins {console/ref_gray_meta[*]~FF|D}]
set_false_path -hold -from [get_clocks ref] -to [get_pins {console/ref_gray_meta[*]~FF|D}]
