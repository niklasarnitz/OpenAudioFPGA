-- SPDX-License-Identifier: GPL-3.0-only
-- Generated B-profile top: the SS3 passthrough and bank-3 pads (T12, H13,
-- K15, R12, M15, L15) replay the stock vectors of ss3-stock.txt (the stock
-- AD/DA cone: HA write W(3,0,0x14), 27-byte SS3 burst, W(3,0,0x18), then two
-- codec frames and one SS3 byte with no select bit). W1/V2/G1 are applied
-- at the stock times; each 'B xx' sets wing_ha to the stock bank-3 value. Every pad must equal stock at every
-- vector outside stock's own SS0 frames (J2 low, where stock commits the
-- bank mid-frame and ours is a separate CSR write); inside them T12/H13 must
-- still be low. The bits seen on H13 at T12 rising edges must be stock's,
-- 216 + 2 x 24 of them.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.soc_stub_pkg.all;

entity tb_wing_ss3 is
    generic (G_TABLE : string := "ss3-stock.txt");
end entity;

architecture sim of tb_wing_ss3 is
    signal clk_audio, clk_adda, clk_rmii, clk_ref : std_logic := '0';
    signal done : boolean := false;
    signal sck, mosi, g1 : std_logic := '0';
    signal t12, h13, k15, r12, m15, l15, k8 : std_logic;
    signal edges : natural := 0;
    signal stream, stock_stream : std_logic_vector(263 downto 0) := (others => '0');
begin
    clk_adda <= not clk_adda after 5.086263 ns when not done;
    clk_audio <= not clk_audio when rising_edge(clk_adda);
    clk_rmii <= not clk_rmii after 10 ns when not done;
    clk_ref <= not clk_ref when rising_edge(clk_rmii);

    dut : entity work.wing_fpga
        port map (
            clk_audio => clk_audio, clk_adda => clk_adda, clk_rmii => clk_rmii, clk_ref => clk_ref,
            host_sck => sck, host_mosi => mosi, host_miso_in => '0', ctrl_cs_n => '1', dsp_cs_n => '1',
            dsp1_dpi_miso => '0', dsp1_tx_data0 => '0', dsp1_tx_data1 => '0', dsp1_tx_data2 => '0',
            dsp1_tx_data3 => '0', dsp1_tx_data4 => '0', dsp1_tx_data5 => '0', dsp1_tx_data6 => '0',
            dsp2_dpi_miso => '0', dsp2_tx_data0 => '0', dsp2_tx_data1 => '0', dsp2_tx_data2 => '0',
            dsp2_tx_data3 => '0', dsp3_dpi_miso => '0', dsp3_tx_data0 => '0', dsp3_tx_data1 => '0',
            dsp4_dpi_miso => '0', dsp4_tx_data0 => '0', dsp4_tx_data1 => '0',
            phy_b_dv => '0', phy_b_rxd0 => '0', phy_b_rxd1 => '0',
            sync_b_a_observe => '0', sync_b_b_observe => '0', ss3_cs_n => g1,
            adc_data0 => '0', adc_data1 => '0', adc_data2_in => '0', adda_clk_k8_in => k8, adda_clk_k8_out => k8,
            ss3_sck => t12, ss3_mosi => h13, adc_cs_n => k15, dac_cs_n => r12, ha_latch => m15, ha_l15 => l15);

    process(t12)
    begin
        if rising_edge(t12) then
            edges <= edges + 1;
            stream <= stream(262 downto 0) & h13;
        end if;
    end process;

    process
        file table : text;
        variable l : line;
        variable stamp : integer;
        variable ins, outs : string(1 to 6);
        variable c : character;
        variable vectors, compared, stock_edges : natural := 0;
        variable last_t12 : character := '0';
        variable hex : std_logic_vector(7 downto 0);
        variable start : time;
        function sl(ch : character) return std_logic is
        begin
            if ch = '1' then return '1'; else return '0'; end if;
        end;
    begin
        g1 <= '1';
        wait for 30 us;
        file_open(table, G_TABLE, read_mode);
        start := now;
        while not endfile(table) loop
            readline(table, l);
            next when l'length = 0 or l(l'left) = '#';
            if l(l'left) = 'B' then
                read(l, c); read(l, c);
                hread(l, hex);
                ha <= hex(4 downto 0);
                wait for 1 ns;
                next;
            end if;
            read(l, stamp); read(l, c); read(l, ins(1 to 4)); read(l, c); read(l, outs);
            -- Stock times (ps) are relative to its bank-0 write; ours to start.
            if vectors = 0 then start := now - stamp * 1 ps; end if;
            wait for start + stamp * 1 ps - now;
            sck <= sl(ins(1)); mosi <= sl(ins(2)); g1 <= sl(ins(4));
            wait for 1 ns;
            vectors := vectors + 1;
            if outs(1) = '1' and last_t12 = '0' then
                stock_edges := stock_edges + 1;
                stock_stream <= stock_stream(262 downto 0) & sl(outs(2));
            end if;
            last_t12 := outs(1);
            if ins(3) = '1' then
                compared := compared + 1;
                assert t12 = sl(outs(1)) and h13 = sl(outs(2)) and k15 = sl(outs(3)) and r12 = sl(outs(4)) and
                       m15 = sl(outs(5)) and l15 = sl(outs(6))
                    report "vector " & integer'image(vectors) & " at " & integer'image(stamp) & " ps: T12 H13 K15 R12 M15 L15 = " &
                           to_string(std_logic_vector'(t12 & h13 & k15 & r12 & m15 & l15)) & ", stock " & outs
                    severity failure;
            else
                assert t12 = '0' and h13 = '0' report "SS3 pads must stay low during an SS0 frame" severity failure;
            end if;
        end loop;
        file_close(table);
        wait for 10 ns;
        assert vectors = 1211 and compared = 560 report "stock vectors not read: " & integer'image(vectors) severity failure;
        assert stock_edges = 264 and edges = 264
            report "T12 rising edges: " & integer'image(edges) & ", stock " & integer'image(stock_edges) severity failure;
        assert stream = stock_stream report "bits on H13 at T12 rising differ from stock" severity failure;
        report "SS3 passthrough and bank-3 pads equal the stock cone at " & integer'image(compared) &
               " vectors; 264 SS3 bits (27-byte HA image + two 3-byte codec frames) bit-exact";
        done <= true;
        wait;
    end process;
end architecture;
