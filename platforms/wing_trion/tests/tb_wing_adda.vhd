-- SPDX-License-Identifier: GPL-3.0-only
-- Generated B-profile top, local converters against the stock T55 model:
-- 1. Power-up (wing_adda = 0): muted and in reset, F13 low, E15 high, U10
--    driven low, G15 = F13; the ADC/DAC clocks run.
-- 2. wing_adda = 0x1040 (FSYNC + Compact, as stock creg0 in adda-stock.txt):
--    every tick of one 2048-tick frame equals the stock trace (E13/J16/F15/
--    E16, F13, F16, E15, ADC capture and DAC launch edges); A17 = P3 = NOT
--    E15; K8 changes every tick; U10 is an input; frames repeat every 2048.
-- 3. ADC slot capture to DAC slot launch through the router: the ADC lanes
--    are driven as TDM8 slaves (bit changes 2 ns after E13 falls, slot k of a
--    lane = ADC clock indices 32k + 1 .. 32k + 32 after FS rises), LOCAL OUT /
--    AUX OUT are patched from LOCAL IN, and an I2S receiver (MSB one F16 after
--    the LRCK edge, left while low) must decode each patched word with the
--    three bits below Q4.28 cleared; unpatched destinations stay silent.
-- 4. bit 18 stops every converter clock and K8; bits 25/26/8 drive G14/D14/U14.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use work.soc_stub_pkg.all;

entity tb_wing_adda is
    generic (G_TABLE : string := "adda-stock.txt");
end entity;

architecture sim of tb_wing_adda is
    signal clk_audio, clk_adda, clk_rmii, clk_ref : std_logic := '0';
    signal done : boolean := false;
    signal k8, k8_oe, e13, j16, f15, e16, f13, f16, e15, a17, p3, g15, u10_oe : std_logic;
    signal d14, g14, u14 : std_logic;
    signal dac : std_logic_vector(4 downto 0);
    signal adc : std_logic_vector(2 downto 0) := "000";
    type word_array is array (natural range <>) of std_logic_vector(31 downto 0);
    -- 24 distinct ADC words, lane * 8 + slot.
    function pattern return word_array is
        variable v : word_array(0 to 23);
        variable x : unsigned(31 downto 0) := x"1D872B41";
    begin
        for i in v'range loop
            x := x(30 downto 0) & (x(31) xor x(21) xor x(1) xor x(0));
            x := x xor shift_left(x, 7) xor to_unsigned(i * 16#01010101#, 32);
            v(i) := std_logic_vector(x);
        end loop;
        return v;
    end;
    constant ADC_WORDS : word_array(0 to 23) := pattern;
    signal adc_index : natural := 0;
    signal decoded : word_array(0 to 9) := (others => (others => '0'));
    signal decoded_frames : natural := 0;
begin
    process
    begin
        wait until done for 2 ms;
        assert done report "ADDA bench timed out waiting for a clock, frame or route acknowledgement" severity failure;
        wait;
    end process;
    clk_adda <= not clk_adda after 5.086263 ns when not done;
    clk_audio <= not clk_audio when rising_edge(clk_adda);
    clk_rmii <= not clk_rmii after 10 ns when not done;
    clk_ref <= not clk_ref when rising_edge(clk_rmii);

    dut : entity work.wing_fpga
        port map (
            clk_audio => clk_audio, clk_adda => clk_adda, clk_rmii => clk_rmii, clk_ref => clk_ref,
            host_sck => '0', host_mosi => '0', host_miso_in => '0', ctrl_cs_n => '1', dsp_cs_n => '1',
            dsp1_dpi_miso => '0', dsp1_tx_data0 => '0', dsp1_tx_data1 => '0', dsp1_tx_data2 => '0',
            dsp1_tx_data3 => '0', dsp1_tx_data4 => '0', dsp1_tx_data5 => '0', dsp1_tx_data6 => '0',
            dsp2_dpi_miso => '0', dsp2_tx_data0 => '0', dsp2_tx_data1 => '0', dsp2_tx_data2 => '0',
            dsp2_tx_data3 => '0', dsp3_dpi_miso => '0', dsp3_tx_data0 => '0', dsp3_tx_data1 => '0',
            dsp4_dpi_miso => '0', dsp4_tx_data0 => '0', dsp4_tx_data1 => '0',
            phy_b_dv => '0', phy_b_rxd0 => '0', phy_b_rxd1 => '0',
            sync_b_a_observe => '0', sync_b_b_observe => '0', ss3_cs_n => '1',
            adc_data0 => adc(0), adc_data1 => adc(1), adc_data2_in => adc(2), adc_data2_oe => u10_oe,
            adda_clk_k8_in => k8, adda_clk_k8_out => k8, adda_clk_k8_oe => k8_oe,
            adda_mclk_e13 => e13, adda_mclk_j16 => j16, adda_mclk_f15 => f15, adda_mclk_e16 => e16,
            adda_fsync => f13, dac_bclk => f16, dac_lrck => e15, dac_lrck_n_a17 => a17, dac_lrck_n_p3 => p3,
            dac_data0 => dac(0), dac_data1 => dac(1), dac_data2 => dac(2), dac_data3 => dac(3),
            dac_data4_g15 => g15, ad_reset_n => d14, da_reset_n => g14, dac_muteoff => u14);
    dac(4) <= g15;

    -- TDM8 slave ADCs: ADC clock index i counts E13 rising edges from the one
    -- that sees FS high; the bit for index i + 1 changes 2 ns after E13 falls.
    process(e13)
        variable next_index, a : natural;
    begin
        if rising_edge(e13) then
            if f13 = '1' then adc_index <= 0; else adc_index <= adc_index + 1; end if;
        elsif falling_edge(e13) then
            next_index := adc_index + 1;
            a := (next_index - 1) mod 256;
            for lane in 0 to 2 loop
                adc(lane) <= ADC_WORDS(8 * lane + a / 32)(31 - a mod 32) after 2 ns;
            end loop;
        end if;
    end process;

    -- I2S receivers on F16 rising: position p since LRCK fell; left word =
    -- p 1 .. 32, right word = p 33 .. 63 and p 0 of the next frame.
    process(f16)
        variable p : natural := 0;
        variable last_lrck : std_logic := '1';
        type shift_array is array (0 to 4) of std_logic_vector(31 downto 0);
        variable sr : shift_array := (others => (others => '0'));
    begin
        if rising_edge(f16) then
            if last_lrck = '1' and e15 = '0' then p := 0; else p := p + 1; end if;
            last_lrck := e15;
            for lane in 0 to 4 loop
                sr(lane) := sr(lane)(30 downto 0) & dac(lane);
                if p = 32 then decoded(2 * lane) <= sr(lane); end if;
                if p = 0 then decoded(2 * lane + 1) <= sr(lane); end if;
            end loop;
            if p = 0 then decoded_frames <= decoded_frames + 1; end if;
        end if;
    end process;

    process
        file table : text;
        variable l : line;
        variable row_tick, e, f, b, lr, cap, lau, next_tick, want_addr, next_addr : integer;
        variable c : character;
        variable ok : boolean;
        variable want, next_want, got : std_logic_vector(5 downto 0);
        variable rows : natural := 0;
        variable last_k8 : std_logic;
        variable start : time;
        variable source : natural;
        alias capture is <<signal .tb_wing_adda.dut.console.adda.capture : std_logic>>;
        alias launch is <<signal .tb_wing_adda.dut.console.adda.launch : std_logic>>;
        alias capture_addr is <<signal .tb_wing_adda.dut.console.adda.capture_addr : unsigned(7 downto 0)>>;
        alias published is <<signal .tb_wing_adda.dut.console.local_adc : std_logic_vector(24 * 32 - 1 downto 0)>>;

        function bit_of(n : integer) return std_logic is
        begin
            if n = 1 then return '1'; else return '0'; end if;
        end;
        procedure route(dest, src : natural) is
        begin
            route_dest <= dest; route_source <= src; route_req <= not route_req;
            wait until route_ack = route_req;
        end;
        procedure frame_start is
        begin
            -- The rising clk_adda edge that first sees F13 high, as in the table.
            loop
                wait until rising_edge(clk_adda);
                exit when f13 = '1';
            end loop;
        end;
    begin
        -- 1. Power-up.
        wait for 60 us;
        assert d14 = '0' and g14 = '0' and u14 = '0' report "converters must power up reset and muted" severity failure;
        assert f13 = '0' and e15 = '1' and a17 = '0' and p3 = '0' report "frame sync must stay off" severity failure;
        assert unsigned(published) = 0 report "unframed ADC data must not reach the matrix" severity failure;
        assert u10_oe = '1' and g15 = f13 and k8_oe = '1' report "power-up U10/G15/K8 not as stock" severity failure;
        wait until rising_edge(e13);
        wait until rising_edge(f16);

        -- 2. Stock pad timing, tick by tick.
        adda <= (6 => '1', 12 => '1', others => '0');
        wait for 50 us;
        frame_start;
        file_open(table, G_TABLE, read_mode);
        next_tick := -1;
        want := "000000";
        want_addr := -1;
        for tick in 0 to 2047 loop
            if tick > 0 then wait until rising_edge(clk_adda); end if;
            -- Rows list only ticks where something changes: read ahead by one.
            if next_tick < tick then
                next_tick := 4096;
                while not endfile(table) loop
                    readline(table, l);
                    next when l'length = 0 or l(l'left) = '#';
                    read(l, row_tick); read(l, e); read(l, f); read(l, b); read(l, lr); read(l, cap);
                    -- addr: a number, or '-' when there is no capture.
                    read(l, c);
                    while c = ' ' loop read(l, c); end loop;
                    next_addr := -1;
                    if c /= '-' then
                        next_addr := character'pos(c) - character'pos('0');
                        loop
                            read(l, c, ok);
                            exit when not ok or c = ' ';
                            next_addr := next_addr * 10 + character'pos(c) - character'pos('0');
                        end loop;
                    end if;
                    read(l, lau);
                    next_want := bit_of(e) & bit_of(f) & bit_of(b) & bit_of(lr) & bit_of(cap) & bit_of(lau);
                    next_tick := row_tick;
                    rows := rows + 1;
                    exit;
                end loop;
            end if;
            if next_tick = tick then
                want := next_want; want_addr := next_addr;
            else
                want(1) := '0'; want(0) := '0';
            end if;
            got := e13 & f13 & f16 & e15 & capture & launch;
            assert got = want and j16 = e13 and f15 = e13 and e16 = e13
                report "tick " & integer'image(tick) & ": E13 F13 F16 E15 capture launch = " &
                       to_string(got) & ", stock " & to_string(want)
                severity failure;
            assert capture = '0' or to_integer(capture_addr) = want_addr
                report "tick " & integer'image(tick) & ": capture address " & integer'image(to_integer(capture_addr)) &
                       ", stock " & integer'image(want_addr) severity failure;
            assert a17 = not e15 and p3 = not e15 report "A17/P3 must be NOT E15" severity failure;
            assert tick = 0 or k8 /= last_k8 report "K8 must change on every 98.304 MHz tick" severity failure;
            assert u10_oe = '0' report "Compact mode must release U10" severity failure;
            last_k8 := k8;
        end loop;
        file_close(table);
        assert rows > 500 report "stock table not read" severity failure;
        start := now;
        wait until rising_edge(clk_adda);
        assert f13 = '1' report "frame is not 2048 ticks" severity failure;

        -- 3. ADC -> router -> DAC. Destination 468 + n from source 469 + (7n + 3) mod 24.
        for n in 0 to 9 loop
            if n /= 5 then route(468 + n, 469 + (7 * n + 3) mod 24); end if;
        end loop;
        wait on decoded_frames;
        for i in 1 to 6 loop wait on decoded_frames; end loop;
        for n in 0 to 9 loop
            source := (7 * n + 3) mod 24;
            if n = 5 then
                assert decoded(n) = x"00000000" report "unpatched DAC slot 5 not silent" severity failure;
            else
                assert decoded(n) = ADC_WORDS(source)(31 downto 3) & "000"
                    report "DAC slot " & integer'image(n) & ": " & to_hstring(decoded(n)) & ", LOCAL IN " &
                           integer'image(source + 1) & " is " & to_hstring(ADC_WORDS(source)) severity failure;
            end if;
        end loop;
        -- No local source beyond LOCAL IN 24, no local destination beyond AUX OUT 8.
        route(468, 493);
        for i in 1 to 4 loop wait on decoded_frames; end loop;
        assert decoded(0) = x"00000000" report "source 493 is not a local source" severity failure;

        -- Walk all 24 physical inputs across all ten destinations, including
        -- both phones slots. The preceding sparse patch tested OFF separately.
        for bank in 0 to 2 loop
            for n in 0 to 9 loop
                route(468 + n, 469 + (10 * bank + n) mod 24);
            end loop;
            for i in 1 to 5 loop wait on decoded_frames; end loop;
            for n in 0 to 9 loop
                source := (10 * bank + n) mod 24;
                assert decoded(n) = ADC_WORDS(source)(31 downto 3) & "000"
                    report "LOCAL IN " & integer'image(source + 1) & " failed on DAC slot " & integer'image(n)
                    severity failure;
            end loop;
        end loop;

        -- Compact off: G15 copies F13, U10 is driven.
        adda <= (6 => '1', others => '0');
        wait until rising_edge(f13);
        wait until rising_edge(clk_adda);
        assert g15 = '1' and u10_oe = '1' report "without Compact G15 = F13 and U10 is driven" severity failure;

        -- 4. Hold and codec control bits.
        adda <= (6 => '1', 12 => '1', 18 => '1', others => '0');
        wait for 1 us;
        last_k8 := k8;
        assert unsigned(published) = 0 report "clock hold must invalidate the ADC frame" severity failure;
        for i in 1 to 64 loop
            wait until rising_edge(clk_adda);
            assert e13 = '0' and f16 = '0' and f13 = '0' and e15 = '1' and k8 = last_k8 and dac = "00000"
                report "bit 18 must stop the converter clocks and K8" severity failure;
        end loop;
        adda <= (6 => '1', 12 => '1', others => '0');
        wait for 2 us;
        wait until rising_edge(e13);
        adda <= (26 => '1', others => '0');
        wait for 100 ns;
        assert d14 = '1' and g14 = '0' and u14 = '0' report "bit 26 must release D14 only" severity failure;
        assert u10_oe = '0' report "must not drive U10 against a released ADC" severity failure;
        adda <= (25 => '1', others => '0');
        wait for 100 ns;
        assert d14 = '0' and g14 = '1' and u14 = '0' report "bit 25 must release G14 only" severity failure;
        adda <= (8 => '1', others => '0');
        wait for 100 ns;
        assert d14 = '0' and g14 = '0' and u14 = '1' report "bit 8 must drive MUTEOFF only" severity failure;
        report "ADDA pads match the stock trace tick by tick; ADC slots routed to I2S DAC slots; hold, " &
               "Compact and codec control bits as stock";
        done <= true;
        wait;
    end process;
end architecture;
