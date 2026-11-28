-- SPDX-License-Identifier: GPL-3.0-only
-- Simulation-only stand-in for the LiteX Verilog SoC (gateware/openaudio_soc.v),
-- which GHDL cannot elaborate. tb_wing_pads/tb_wing_clocks play the host through
-- soc_stub_pkg: the WING CSR outputs come from these signals and start at their
-- LiteX reset values; the counter inputs are mirrored back. tb_ss1.v checks the
-- real CSR bank, its reset values and SPI path.
library ieee;
use ieee.std_logic_1164.all;

package soc_stub_pkg is
    signal io_enable : std_logic_vector(2 downto 0) := "000";
    signal reset_release : std_logic_vector(3 downto 0) := "1111";
    signal mdio : std_logic_vector(1 downto 0) := "00";
    signal adda : std_logic_vector(26 downto 0) := (others => '0');
    signal ha : std_logic_vector(4 downto 0) := "00000";
    -- Route writes: set route_dest/route_source, toggle route_req, wait for
    -- route_ack to follow it (one Wishbone write to the routing window).
    signal route_req, route_ack : std_logic := '0';
    signal route_dest, route_source : natural := 0;
    -- What the CSR bank would read: BCLK, RMII, R2 reference, audio counts (from MSB).
    signal clock_counts : std_logic_vector(127 downto 0);
end package;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.soc_stub_pkg.all;

entity openaudio_soc is
    port (
        clk_sys, spibone_clk, spibone_cs_n, spibone_mosi : in std_logic;
        spibone_miso : out std_logic;
        core_info, core_version : in std_logic_vector(31 downto 0);
        core_config : out std_logic_vector(7 downto 0);
        wing_status : in std_logic_vector(31 downto 0);
        wing_reset_release, wing_audio_enable, wing_audio_valid : out std_logic_vector(3 downto 0);
        wing_io_enable : out std_logic_vector(2 downto 0);
        wing_mdio : out std_logic_vector(1 downto 0);
        wing_adda : out std_logic_vector(26 downto 0);
        wing_ha : out std_logic_vector(4 downto 0);
        wing_clk_audio_count, wing_clk_ref_count, wing_clk_rmii_count, wing_dsp_bclk_count : in std_logic_vector(31 downto 0);
        routing_wb_adr : out std_logic_vector(29 downto 0);
        routing_wb_dat_w : out std_logic_vector(31 downto 0);
        routing_wb_dat_r : in std_logic_vector(31 downto 0);
        routing_wb_sel : out std_logic_vector(3 downto 0);
        routing_wb_cyc, routing_wb_stb, routing_wb_we : out std_logic;
        routing_wb_cti : out std_logic_vector(2 downto 0);
        routing_wb_bte : out std_logic_vector(1 downto 0);
        routing_wb_ack, routing_wb_err : in std_logic;
        aes67_wb_adr : out std_logic_vector(29 downto 0);
        aes67_wb_dat_w : out std_logic_vector(31 downto 0);
        aes67_wb_dat_r : in std_logic_vector(31 downto 0);
        aes67_wb_sel : out std_logic_vector(3 downto 0);
        aes67_wb_cyc, aes67_wb_stb, aes67_wb_we : out std_logic;
        aes67_wb_cti : out std_logic_vector(2 downto 0);
        aes67_wb_bte : out std_logic_vector(1 downto 0);
        aes67_wb_ack, aes67_wb_err : in std_logic);
end entity;

architecture sim of openaudio_soc is
begin
    spibone_miso <= '1';
    core_config <= (others => '0');
    wing_reset_release <= reset_release;
    wing_audio_enable <= (others => '0');
    wing_audio_valid <= (others => '0');
    wing_io_enable <= io_enable;
    wing_mdio <= mdio;
    wing_adda <= adda;
    wing_ha <= ha;
    clock_counts <= wing_dsp_bclk_count & wing_clk_rmii_count & wing_clk_ref_count & wing_clk_audio_count;
    process(clk_sys)
        variable busy : boolean := false;
    begin
        if rising_edge(clk_sys) then
            if busy and routing_wb_ack = '1' then
                busy := false;
                routing_wb_cyc <= '0'; routing_wb_stb <= '0'; routing_wb_we <= '0';
                route_ack <= route_req;
            elsif not busy and route_req /= route_ack then
                busy := true;
                routing_wb_adr <= std_logic_vector(to_unsigned(16#20000000# + route_dest, 30));
                routing_wb_dat_w <= std_logic_vector(to_unsigned(route_source, 32));
                routing_wb_sel <= "1111";
                routing_wb_cyc <= '1'; routing_wb_stb <= '1'; routing_wb_we <= '1';
            elsif not busy then
                routing_wb_adr <= (others => '0'); routing_wb_dat_w <= (others => '0'); routing_wb_sel <= "0000";
                routing_wb_cyc <= '0'; routing_wb_stb <= '0'; routing_wb_we <= '0';
            end if;
        end if;
    end process;
    routing_wb_cti <= (others => '0'); routing_wb_bte <= (others => '0');
    aes67_wb_adr <= (others => '0'); aes67_wb_dat_w <= (others => '0'); aes67_wb_sel <= (others => '0');
    aes67_wb_cyc <= '0'; aes67_wb_stb <= '0'; aes67_wb_we <= '0';
    aes67_wb_cti <= (others => '0'); aes67_wb_bte <= (others => '0');
end architecture;
