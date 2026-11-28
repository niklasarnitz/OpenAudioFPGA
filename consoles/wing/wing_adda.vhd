-- SPDX-License-Identifier: GPL-3.0-only
-- WING Compact local converters, timed as the stock T55 image times them
-- (localio RESULTS.md section 4; tick-level stock-model trace in
-- platforms/wing_trion/tests/adda-stock.txt). Everything runs on clk_adda,
-- PLL_TL0 CLKOUT1 = 2 x clk_audio = 98.304 MHz, 2048 ticks per 48 kHz frame,
-- aligned to the matrix frame: tick t = 2 * phase + (second half of the
-- clk_audio cycle). Registered pads, during tick t:
--   E13/J16/F15/E16 (ADC clock, 256 fs) = t(2)    F16 (DAC BCLK, 64 fs) = t(4)
--   F13 (frame sync)  = 1 for t < 8 while FSYNC is enabled, else 0
--   E15 (DAC LRCK)    = t(10) while FSYNC is enabled, else 1
-- ADC (G13, V11, U10): sampled at the end of every tick with t mod 8 = 4, one
-- tick after E13 rises; ADC clock index k = t / 8 goes to address
-- (k - 1) mod 256, slot = address / 32, MSB first. DAC (V10, V14, H14, U11,
-- lane 4): launched at the end of every tick with t mod 32 = 0, one tick
-- after F16 falls; address a = (t / 32 - 1) mod 64, 0..31 left (LRCK low),
-- 32..63 right, MSB first. Matrix words are Q4.28: ADC slots are left-aligned
-- 32-bit PCM (arithmetic >> 3), DAC slots the saturated Q4.28 value << 3.
-- hold (stock creg0 bit 18) or a stopped frame stops every ADDA pad: clocks
-- and data low, F13 low, E15 high.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity wing_adda is
    port (
        clk_adda : in std_logic;
        -- clk_audio domain, same PLL as clk_adda and phase-aligned.
        phase : in unsigned(9 downto 0);
        ready, fsync_en, hold : in std_logic;
        adda_mclk, adda_fsync, dac_bclk : out std_logic := '0';
        dac_lrck : out std_logic := '1';
        adc_in : in std_logic_vector(2 downto 0);
        dac_out : out std_logic_vector(4 downto 0) := (others => '0');
        -- One complete ADC frame (lane * 8 + slot, Q4.28), updated on a single
        -- clk_adda edge early in each frame (t = 5).
        adc_words : out std_logic_vector(24 * 32 - 1 downto 0) := (others => '0');
        -- DAC words (lane * 2 + right, Q4.28), loaded at t = 16.
        dac_words : in std_logic_vector(10 * 32 - 1 downto 0)
    );
end entity;

architecture rtl of wing_adda is
    signal t : unsigned(10 downto 0) := (others => '0');
    signal sampled : unsigned(9 downto 0) := (others => '0');
    signal stop : std_logic := '1';
    signal frame_started : std_logic := '0';
    signal capture, launch : std_logic;
    signal capture_addr : unsigned(7 downto 0);
    type shift3 is array (0 to 2) of std_logic_vector(31 downto 0);
    type shift5 is array (0 to 4) of std_logic_vector(63 downto 0);
    signal adc_shift : shift3 := (others => (others => '0'));
    signal dac_shift : shift5 := (others => (others => '0'));
    signal adc_accum : std_logic_vector(24 * 32 - 1 downto 0) := (others => '0');

    function from_q428(w : std_logic_vector(31 downto 0)) return std_logic_vector is
    begin
        if signed(w) >= to_signed(2**28, 32) then return x"7FFFFFFF"; end if;
        if signed(w) < -to_signed(2**28, 32) then return x"80000000"; end if;
        return w(28 downto 0) & "000";
    end;
begin
    -- During tick t, acting at its closing edge (stock: CE = pad & !delayed
    -- pad on gclk_3, i.e. one tick after the pad edge).
    capture <= '1' when t(2 downto 0) = "100" and stop = '0' else '0';
    capture_addr <= t(10 downto 3) - 1;
    launch <= '1' when t(4 downto 0) = "00000" and stop = '0' else '0';

    process(clk_adda)
        variable nxt : unsigned(10 downto 0);
        variable slot : natural range 0 to 7;
    begin
        if rising_edge(clk_adda) then
            -- At the edge shared with clk_audio, phase still shows the
            -- finished cycle; at the middle edge it already shows the new one.
            sampled <= phase;
            if phase /= sampled then nxt := phase & '1';
            else nxt := (phase + 1) & '0'; end if;
            t <= nxt;
            stop <= not ready or hold;
            -- Pads for the next tick (value nxt).
            if (not ready or hold) = '1' then
                adda_mclk <= '0'; dac_bclk <= '0'; adda_fsync <= '0'; dac_lrck <= '1';
            else
                adda_mclk <= nxt(2);
                dac_bclk <= nxt(4);
                if fsync_en = '1' and nxt(10 downto 3) = 0 then adda_fsync <= '1'; else adda_fsync <= '0'; end if;
                if fsync_en = '1' then dac_lrck <= nxt(10); else dac_lrck <= '1'; end if;
            end if;

            if capture = '1' then
                slot := to_integer(capture_addr(7 downto 5));
                for lane in 0 to 2 loop
                    adc_shift(lane) <= adc_shift(lane)(30 downto 0) & adc_in(lane);
                    if capture_addr(4 downto 0) = 31 then
                        adc_accum(32 * (8 * lane + slot) + 31 downto 32 * (8 * lane + slot)) <=
                            std_logic_vector(shift_right(signed(adc_shift(lane)(30 downto 0) & adc_in(lane)), 3));
                    end if;
                end loop;
            end if;
            -- Slot 7 (address 255) completes at t = 4. Don't publish a
            -- partial capture after clock hold or until a framed capture ran.
            if stop = '1' or fsync_en = '0' then
                frame_started <= '0';
                adc_words <= (others => '0');
            elsif t = 5 then
                frame_started <= '1';
                if frame_started = '1' then adc_words <= adc_accum; end if;
            end if;

            -- Load after the previous frame's right LSB (t = 0) and before
            -- the left MSB (t = 32).
            if t = 16 then
                for lane in 0 to 4 loop
                    dac_shift(lane) <= from_q428(dac_words(64 * lane + 31 downto 64 * lane)) &
                                       from_q428(dac_words(64 * lane + 63 downto 64 * lane + 32));
                end loop;
            elsif launch = '1' then
                for lane in 0 to 4 loop
                    dac_out(lane) <= dac_shift(lane)(63);
                    dac_shift(lane) <= dac_shift(lane)(62 downto 0) & '0';
                end loop;
            end if;
            if stop = '1' then
                dac_out <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
