-- SPDX-License-Identifier: GPL-3.0-only
-- Generated B-profile top: W9, L5 and the four Port B sync D/DE pads are
-- plain outputs that stay '0' (driven, never high-Z) from power-up until the
-- host sets their wing_io_enable bit, as the stock image holds them low until
-- its control-register bits are set, and return to '0' when it clears the CSR.
library ieee;
use ieee.std_logic_1164.all;
use work.soc_stub_pkg.all;

entity tb_wing_pads is
end entity;

architecture sim of tb_wing_pads is
    signal clk_audio, clk_adda, clk_rmii, clk_ref : std_logic := '0';
    signal w9, l5, a_d, a_de, b_d, b_de, mdc, mdio_pad, ab12, aa13 : std_logic;
    signal done : boolean := false;
    signal k8 : std_logic;
    -- Rises at the first CSR write; check_stock_pads.py reads every pad before it.
    signal idle_done : std_logic := '0';
begin
    -- PLL_TL0 CLKOUT1 (98.304 MHz) and CLKOUT0 (its half), phase-aligned.
    clk_adda <= not clk_adda after 5.086263 ns when not done;
    clk_audio <= not clk_audio when rising_edge(clk_adda);
    clk_rmii <= not clk_rmii after 10 ns when not done;
    clk_ref <= not clk_ref when rising_edge(clk_rmii);

    dut : entity work.wing_fpga
        port map (
            clk_audio => clk_audio, clk_adda => clk_adda, clk_rmii => clk_rmii, clk_ref => clk_ref, host_sck => '0', host_mosi => '0', host_miso_in => '0',
            ctrl_cs_n => '1', dsp_cs_n => '1',
            dsp1_dpi_miso => '0', dsp1_tx_data0 => '0', dsp1_tx_data1 => '0', dsp1_tx_data2 => '0',
            dsp1_tx_data3 => '0', dsp1_tx_data4 => '0', dsp1_tx_data5 => '0', dsp1_tx_data6 => '0',
            dsp2_dpi_miso => '0', dsp2_tx_data0 => '0', dsp2_tx_data1 => '0', dsp2_tx_data2 => '0',
            dsp2_tx_data3 => '0', dsp3_dpi_miso => '0', dsp3_tx_data0 => '0', dsp3_tx_data1 => '0',
            dsp4_dpi_miso => '0', dsp4_tx_data0 => '0', dsp4_tx_data1 => '0',
            phy_b_dv => '0', phy_b_rxd0 => '0', phy_b_rxd1 => '0',
            sync_b_a_observe => '0', sync_b_b_observe => '0',
            ss3_cs_n => '1', adc_data0 => '0', adc_data1 => '0', adc_data2_in => '0', adda_clk_k8_in => k8,
            adda_clk_k8_out => k8,
            phy_ab_reset_n => w9, phy_l5_reset_n => l5, sync_b_a_d => a_d, sync_b_a_de => a_de,
            sync_b_b_d => b_d, sync_b_b_de => b_de, sync_b_b_re_n => ab12, sync_b_a_re_n => aa13,
            phy_mdc => mdc, phy_mdio => mdio_pad);

    process
        procedure expect(w9_on, sync_on, l5_on : boolean; what : string) is
        begin
            -- Disabled pads must be a driven '0'. Enabled pads must be driven
            -- (0/1) by the core; W9 is the core's PHY reset, L5 a plain level.
            assert (w9_on and (w9 = '0' or w9 = '1')) or (not w9_on and w9 = '0')
                report what & ": W9 " & std_logic'image(w9) severity failure;
            assert (l5_on and l5 = '1') or (not l5_on and l5 = '0')
                report what & ": L5 " & std_logic'image(l5) severity failure;
            assert (sync_on and (a_d = '0' or a_d = '1')) or (not sync_on and a_d = '0') report what & ": L6" severity failure;
            assert (sync_on and (a_de = '0' or a_de = '1')) or (not sync_on and a_de = '0') report what & ": T4" severity failure;
            assert (sync_on and (b_d = '0' or b_d = '1')) or (not sync_on and b_d = '0') report what & ": K7" severity failure;
            assert (sync_on and (b_de = '0' or b_de = '1')) or (not sync_on and b_de = '0') report what & ": AA12" severity failure;
            -- Stock: AB12 low exactly while T4 (side A) transmits, AA13 while AA12 (side B) does.
            assert ab12 = not a_de and aa13 = not b_de report what & ": AB12/AA13 do not mirror T4/AA12" severity failure;
        end;
        alias core_phy_reset is <<signal .tb_wing_pads.dut.phy_reset : std_logic_vector(0 downto 0)>>;
        alias core_a_de is <<signal .tb_wing_pads.dut.sync_a_de : std_logic_vector(0 downto 0)>>;
        alias core_b_de is <<signal .tb_wing_pads.dut.sync_b_de : std_logic_vector(0 downto 0)>>;
    begin
        -- Power-up, fabric/route reset release and running AES50 framing.
        for i in 1 to 2000 loop
            wait until falling_edge(clk_audio);
            expect(false, false, false, "before wing_io_enable");
            assert mdc = '0' and mdio_pad = '0' report "MDC/MDIO not low before the host writes" severity failure;
        end loop;
        idle_done <= '1';
        -- MDC (AA10) and MDIO (AB10) follow wing_mdio bits 0 and 1.
        mdio <= "01";
        wait until falling_edge(clk_audio);
        assert mdc = '1' and mdio_pad = '0' report "wing_mdio bit 0 must drive MDC only" severity failure;
        mdio <= "10";
        wait until falling_edge(clk_audio);
        assert mdc = '0' and mdio_pad = '1' report "wing_mdio bit 1 must drive MDIO only" severity failure;
        mdio <= "00";
        wait until falling_edge(clk_audio);
        -- The AES50 core holds its PHY reset for 1 ms; force its release to
        -- see that W9 follows it only once enabled.
        core_phy_reset <= force "1";
        wait until falling_edge(clk_audio);
        expect(false, false, false, "core PHY reset released, W9 not enabled");
        io_enable <= "001";
        wait until falling_edge(clk_audio);
        assert w9 = '1' report "enabled W9 does not follow the core PHY reset" severity failure;
        core_phy_reset <= release;
        wait until falling_edge(clk_audio);
        expect(true, false, false, "W9 enabled");
        io_enable <= "010";
        wait until falling_edge(clk_audio);
        expect(false, true, false, "sync enabled");
        -- Force each side's core DE: its receiver-enable pad goes low only
        -- while that side transmits, and only once the sync pads are enabled.
        core_a_de <= force "1";
        core_b_de <= force "0";
        wait until falling_edge(clk_audio);
        assert a_de = '1' and ab12 = '0' and aa13 = '1' report "side A transmits: T4 1, AB12 0, AA13 1" severity failure;
        core_a_de <= force "0";
        core_b_de <= force "1";
        wait until falling_edge(clk_audio);
        assert b_de = '1' and ab12 = '1' and aa13 = '0' report "side B transmits: AA12 1, AB12 1, AA13 0" severity failure;
        io_enable <= "000";
        wait until falling_edge(clk_audio);
        assert b_de = '0' and ab12 = '1' and aa13 = '1' report "AB12/AA13 must stay high until wing_io_enable" severity failure;
        core_a_de <= release;
        core_b_de <= release;
        io_enable <= "010";
        wait until falling_edge(clk_audio);
        io_enable <= "100";
        wait until falling_edge(clk_audio);
        expect(false, false, true, "L5 enabled");
        io_enable <= "111";
        wait until falling_edge(clk_audio);
        expect(true, true, true, "all enabled");
        io_enable <= "000";
        wait until falling_edge(clk_audio);
        expect(false, false, false, "cleared");
        report "W9, L5 and Port B sync pads driven low until wing_io_enable, independent bits, low after clear; AB12/AA13 mirror T4/AA12; MDC/MDIO follow wing_mdio";
        done <= true;
        wait;
    end process;
end architecture;
