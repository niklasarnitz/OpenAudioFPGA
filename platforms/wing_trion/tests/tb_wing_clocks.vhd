-- SPDX-License-Identifier: GPL-3.0-only
-- Generated B-profile top: the four wing_*_count CSR inputs count R2, M3 and
-- the derived DSP CLKIN/BCLK. RMII runs 500 ppm fast to prove it is measured
-- independently; its Gray-coded crossing must never step back or jump.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.soc_stub_pkg.all;

entity tb_wing_clocks is
end entity;

architecture sim of tb_wing_clocks is
    constant AUDIO_HALF : time := 10172526 fs;             -- 49.152 MHz
    constant RMII_HALF : time := 9995002 fs;               -- 50.025 MHz (+500 ppm)
    constant WINDOW : time := 100 us;
    signal clk_audio, clk_rmii : std_logic := '0';
    signal done : boolean := false;

    function count(n : natural) return unsigned is
    begin
        return unsigned(clock_counts(32*n + 31 downto 32*n));
    end;
begin
    clk_audio <= not clk_audio after AUDIO_HALF when not done;
    clk_rmii <= not clk_rmii after RMII_HALF when not done;

    dut : entity work.wing_fpga
        port map (
            clk_audio => clk_audio, clk_rmii => clk_rmii, host_sck => '0', host_mosi => '0', host_miso_in => '0',
            ctrl_cs_n => '1', dsp_cs_n => '1',
            dsp1_dpi_miso => '0', dsp1_tx_data0 => '0', dsp1_tx_data1 => '0', dsp1_tx_data2 => '0',
            dsp1_tx_data3 => '0', dsp1_tx_data4 => '0', dsp1_tx_data5 => '0', dsp1_tx_data6 => '0',
            dsp2_dpi_miso => '0', dsp2_tx_data0 => '0', dsp2_tx_data1 => '0', dsp2_tx_data2 => '0',
            dsp2_tx_data3 => '0', dsp3_dpi_miso => '0', dsp3_tx_data0 => '0', dsp3_tx_data1 => '0',
            dsp4_dpi_miso => '0', dsp4_tx_data0 => '0', dsp4_tx_data1 => '0',
            phy_b_dv => '0', phy_b_rxd0 => '0', phy_b_rxd1 => '0',
            sync_b_a_observe => '0', sync_b_b_observe => '0');

    process
        type counts is array (0 to 3) of unsigned(31 downto 0);
        variable first, last, sample : counts;
        variable t0 : time;
        -- Expected edges in WINDOW: audio, RMII, CLKIN = audio/4, BCLK = audio/2.
        constant expected : real_vector(0 to 3) := (4915.2, 5002.5, 1228.8, 2457.6);
        variable delta : real;
    begin
        -- Let the routing table initialise so the DSP frame (CLKIN/BCLK) runs.
        wait for 60 us;
        wait until falling_edge(clk_audio);
        for n in 0 to 3 loop first(n) := count(n); last(n) := first(n); end loop;
        t0 := now;
        while now - t0 < WINDOW loop
            wait until falling_edge(clk_audio);
            for n in 0 to 3 loop sample(n) := count(n); end loop;
            assert sample(0) - last(0) = 1 report "audio counter must step once per R2 edge" severity failure;
            -- 50.025/49.152 MHz: zero, one or two RMII edges per audio cycle.
            assert sample(1) - last(1) <= 2 report "RMII count stepped back or jumped" severity failure;
            assert sample(2) - last(2) <= 1 and sample(3) - last(3) <= 1 report "DSP clock count jumped" severity failure;
            last := sample;
        end loop;
        for n in 0 to 3 loop
            delta := real(to_integer(last(n) - first(n)));
            assert abs (delta - expected(n)) <= 2.0
                report "counter " & integer'image(n) & ": " & real'image(delta) & " edges, expected " &
                       real'image(expected(n)) severity failure;
        end loop;
        report "clk_audio, clk_rmii (+500 ppm), DSP CLKIN and BCLK counters within 2 edges per 100 us; " &
               "RMII Gray crossing monotonic";
        done <= true;
        wait;
    end process;
end architecture;
