-- SPDX-License-Identifier: GPL-3.0-only
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity wing_common is
    generic (
        G_AES50_PORTS : natural range 0 to 3 := 1;
        G_DSP_LANES : positive;
        G_RX_USED, G_TX_USED : std_logic_vector(15 * G_DSP_LANES - 1 downto 0);
        G_RX_DSP, G_TX_DSP : std_logic_vector(2 * G_DSP_LANES - 1 downto 0)
    );
    port (
        -- clk_audio: E3 (1024 fs) through the TL PLL. clk_rmii: 2 x R2 and
        -- clk_ref: R2 (also the DSP CLKIN pads), both from the BL PLL and
        -- phase-aligned. As in stock, the RMII REF pads carry inverted
        -- clk_rmii, so RX is sampled on the REF falling edge and TX is
        -- launched on its rising edge.
        clk_audio, clk_rmii, clk_ref, host_sck, host_mosi, ctrl_cs_n, dsp_cs_n : in std_logic;
        host_miso, host_miso_oe, dsp_bclk : out std_logic;
        dpi_miso : in std_logic_vector(3 downto 0);
        dpi_sel, dpi_sck, dpi_mosi, dsp_reset_n, dsp_fs : out std_logic_vector(3 downto 0);
        dsp_return : in std_logic_vector(G_DSP_LANES - 1 downto 0);
        dsp_send : out std_logic_vector(G_DSP_LANES - 1 downto 0);
        rmii_crs_dv, sync_a_rx, sync_b_rx : in std_logic_vector(G_AES50_PORTS - 1 downto 0);
        rmii_rxd : in std_logic_vector(2 * G_AES50_PORTS - 1 downto 0);
        rmii_tx_en, phy_reset_n, sync_a_tx, sync_a_de, sync_b_tx, sync_b_de : out std_logic_vector(G_AES50_PORTS - 1 downto 0);
        rmii_txd : out std_logic_vector(2 * G_AES50_PORTS - 1 downto 0);
        -- Pad enables (CSR wing_io_enable, power-up 0); each pad stays low
        -- until its bit is set: (0) W9, (1) the four Port B sync D/DE
        -- drivers, (2) L5.
        io_enable : out std_logic_vector(2 downto 0);
        -- CSR wing_mdio (power-up 0): (0) MDC on AA10, (1) MDIO on AB10.
        mdio : out std_logic_vector(1 downto 0);
        bench_observe : in std_logic := '0';
        -- Local converters (wing_adda.vhd). clk_adda: PLL_TL0 CLKOUT1 =
        -- 2 x clk_audio, phase-aligned. ss3_cs_n: G1, the host's SS3 select.
        -- k8_out/k8_in: K8, driven at 1024 fs and read back as stock does.
        clk_adda, ss3_cs_n, k8_in : in std_logic := '1';
        adc_in : in std_logic_vector(2 downto 0) := (others => '0');
        adda_mclk, adda_fsync, dac_bclk, k8_out, g15, u10_oe : out std_logic;
        dac_lrck : out std_logic;
        dac_out : out std_logic_vector(3 downto 0);
        -- CSR wing_adda (stock creg0 positions): D14, G14, U14.
        ad_reset_n, da_reset_n, muteoff : out std_logic;
        -- CSR wing_ha (stock bank 3) with G1: T12/H13 pass SCLK/MOSI.
        ss3_sck, ss3_mosi, adc_cs_n, dac_cs_n, ha_latch, ha_l15 : out std_logic
    );
end entity;

architecture rtl of wing_common is
    signal phase : unsigned(9 downto 0);
    signal started : std_logic_vector(3 downto 0) := (others => '0');
    signal rmii_started : std_logic_vector(3 downto 0) := (others => '0');
    signal audio_ready : std_logic := '0';
    signal rst, rmii_rst, ready, ctrl_sel, dsp_sel, ctrl_miso, dsp_miso : std_logic;
    signal rx_dv : std_logic_vector(rmii_crs_dv'range);
    signal rx_dibits, tx_dibits : std_logic_vector(rmii_rxd'range);
    signal tx_enable : std_logic_vector(rmii_tx_en'range);
    signal req_reset, req_fs, req_valid : std_logic_vector(3 downto 0);
    -- Stock idles all four active-low DSP resets released (high) from
    -- configuration; the host pulses one low to boot that DSP.
    signal release_n : std_logic_vector(3 downto 0) := (others => '1');
    signal armed, sending, accepting : std_logic_vector(3 downto 0) := (others => '0');
    signal valid_pending : std_logic_vector(3 downto 0) := (others => '0');
    signal observe_meta, observe_sync : std_logic := '0';
    attribute async_reg : boolean;
    attribute async_reg of rmii_started, observe_meta, observe_sync : signal is true;
    signal from_dsp_valid, to_dsp_enable : std_logic_vector(G_DSP_LANES - 1 downto 0);
    signal io_bits : std_logic_vector(2 downto 0);
    signal adda_bits : std_logic_vector(26 downto 0);
    signal ha_bits : std_logic_vector(4 downto 0);
    signal ss3_gate, fsync_int, k8_toggle, k8_meta, k8_sync, k8_seen : std_logic := '0';
    attribute async_reg of k8_meta, k8_sync : signal is true;
    signal dac_int : std_logic_vector(4 downto 0);
    signal local_adc : std_logic_vector(24 * 32 - 1 downto 0);
    signal local_dac : std_logic_vector(10 * 32 - 1 downto 0);
    -- Free-running edge counters for scope-less clock checks (wing_*_count CSRs).
    -- No reset: the host differences two reads, modulo 2^32.
    signal audio_count, rmii_count, rmii_binary, ref_count, ref_binary, bclk_count : unsigned(31 downto 0) := (others => '0');
    signal rmii_gray, rmii_gray_meta, rmii_gray_sync : std_logic_vector(31 downto 0) := (others => '0');
    signal ref_gray, ref_gray_meta, ref_gray_sync : std_logic_vector(31 downto 0) := (others => '0');
    signal bclk, bclk_last : std_logic := '0';
    signal clock_counts : std_logic_vector(127 downto 0);
    attribute async_reg of rmii_gray_meta, rmii_gray_sync, ref_gray_meta, ref_gray_sync : signal is true;
    constant RESET_MASK : std_logic_vector(3 downto 0) := "1111";
    function gray_to_binary(gray : std_logic_vector(31 downto 0)) return unsigned is
        variable result : unsigned(31 downto 0);
    begin
        result(31) := gray(31);
        for i in 30 downto 0 loop
            result(i) := result(i + 1) xor gray(i);
        end loop;
        return result;
    end;
    function lane_owner(packed : std_logic_vector; n : natural) return natural is
    begin
        return to_integer(unsigned(packed(2*n+1 downto 2*n)));
    end;
begin
    rst <= not started(3);
    rmii_rst <= not rmii_started(3);
    process(clk_rmii)
    begin
        if rising_edge(clk_rmii) then
            rmii_binary <= rmii_binary + 1;
            -- Registered Gray code: one bit changes per RMII edge.
            rmii_gray <= std_logic_vector(rmii_binary xor shift_right(rmii_binary, 1));
            rmii_started <= rmii_started(2 downto 0) & audio_ready;
            rx_dv <= rmii_crs_dv;
            rx_dibits <= rmii_rxd;
        end if;
        if falling_edge(clk_rmii) then
            rmii_tx_en <= tx_enable;
            rmii_txd <= tx_dibits;
        end if;
    end process;

    process(clk_ref)
    begin
        if rising_edge(clk_ref) then
            ref_binary <= ref_binary + 1;
            ref_gray <= std_logic_vector(ref_binary xor shift_right(ref_binary, 1));
        end if;
    end process;

    process(clk_audio)
        variable permit : std_logic_vector(3 downto 0);
    begin
        if rising_edge(clk_audio) then
            audio_count <= audio_count + 1;
            rmii_gray_meta <= rmii_gray;
            rmii_gray_sync <= rmii_gray_meta;
            rmii_count <= gray_to_binary(rmii_gray_sync);
            ref_gray_meta <= ref_gray;
            ref_gray_sync <= ref_gray_meta;
            ref_count <= gray_to_binary(ref_gray_sync);
            -- BCLK is generated in this domain; count its rising edges.
            bclk_last <= bclk;
            if bclk = '1' and bclk_last = '0' then bclk_count <= bclk_count + 1; end if;
            started <= started(2 downto 0) & '1';
            audio_ready <= ready;
            observe_meta <= bench_observe;
            observe_sync <= observe_meta;
            if ready = '0' then
                -- Without a running frame the resets follow the CSR directly.
                release_n <= req_reset and RESET_MASK; armed <= (others => '0');
                sending <= (others => '0'); accepting <= (others => '0');
                valid_pending <= (others => '0');
            elsif phase = 1019 then
                permit := req_reset or not RESET_MASK;
                release_n <= req_reset and RESET_MASK;
                -- A just-released DSP cannot emit a frame until a later arm.
                armed <= req_fs and permit and (release_n or not RESET_MASK);
                valid_pending <= req_valid and sending;
            elsif phase = 0 then
                sending <= armed;
            elsif phase = 1 then
                accepting <= valid_pending and armed and (release_n or not RESET_MASK);
            end if;
            -- Drive FS on rising SPORT BCLK, one bit before the MSB launch.
            if phase = 1022 and ready = '1' then dsp_fs <= armed;
            elsif phase = 0 or ready = '0' then dsp_fs <= (others => '0'); end if;
        end if;
    end process;
    dsp_reset_n <= release_n;
    -- No reset or default path releases W9, L5 or the sync pads; only the
    -- host does, after it has confirmed the fabric identity.
    io_enable <= io_bits;
    dsp_bclk <= bclk;
    clock_counts <= std_logic_vector(bclk_count & rmii_count & ref_count & audio_count);

    lanes : for i in 0 to G_DSP_LANES - 1 generate
        from_dsp_valid(i) <= accepting(lane_owner(G_RX_DSP, i));
        -- The slot loads its MSB on the same edge that commits sending.
        -- Use the precomputed frame decision there; no gate in the pad path.
        to_dsp_enable(i) <= armed(lane_owner(G_TX_DSP, i));
    end generate;

    -- Stock creg0 bit 18 stops TL0 (and its K8 clock); here PLL_TL0 also
    -- clocks the SoC, so the bit stops K8 and the ADDA counter instead. As
    -- stock, the counter only starts once K8 has been read back high.
    process(clk_adda)
    begin
        if rising_edge(clk_adda) then
            if adda_bits(18) = '0' then k8_toggle <= not k8_toggle; end if;
            k8_meta <= k8_in;
            k8_sync <= k8_meta;
            if adda_bits(18) = '1' then k8_seen <= '0';
            elsif k8_sync = '1' then k8_seen <= '1'; end if;
        end if;
    end process;
    k8_out <= k8_toggle;
    adda : entity work.wing_adda
        port map (clk_adda, phase, ready and k8_seen, adda_bits(6), adda_bits(18), adda_mclk, fsync_int,
                  dac_bclk, dac_lrck, adc_in, dac_int, local_adc, local_dac);
    adda_fsync <= fsync_int;
    dac_out <= dac_int(3 downto 0);
    -- Stock n_307_409/n_230_57: Compact mode (bit 12) makes G15 the fifth DAC
    -- lane and U10 an input; otherwise G15 copies F13. There is no non-Compact
    -- TDM transmitter here: drive U10's stock idle low only with ADC in reset.
    g15 <= dac_int(4) when adda_bits(12) = '1' else fsync_int;
    u10_oe <= not (adda_bits(12) or adda_bits(26));
    ad_reset_n <= adda_bits(26);
    da_reset_n <= adda_bits(25);
    muteoff <= adda_bits(8);
    -- Stock bank 3, address 0 (localio RESULTS.md section 1), combinational
    -- as in stock: no FIFO and no regenerated clock.
    ss3_gate <= not ss3_cs_n and (ha_bits(0) or ha_bits(1) or ha_bits(2));
    ss3_sck <= host_sck and ss3_gate;
    ss3_mosi <= host_mosi and ss3_gate;
    adc_cs_n <= ss3_cs_n or not ha_bits(0);
    dac_cs_n <= ss3_cs_n or not ha_bits(1);
    ha_latch <= ha_bits(3);
    ha_l15 <= not ha_bits(4);

    ctrl_sel <= ctrl_cs_n or not dsp_cs_n;
    dsp_sel <= dsp_cs_n or not ctrl_cs_n;
    host_miso <= ctrl_miso when ctrl_sel = '0' else dsp_miso;
    host_miso_oe <= not (ctrl_sel and dsp_sel) and not rst;
    passthrough : entity work.dsp_spi
        port map (clk_audio, rst, dsp_sel, host_sck, host_mosi, dsp_miso, dpi_miso, dpi_sel, dpi_sck, dpi_mosi);

    core : entity work.openaudio_core
        generic map (
            G_TDM_LINES_IN => 96, G_TDM_LINES_OUT => 96, G_FRAME_ROUTES => 768,
            G_DSP_LANES => G_DSP_LANES, G_DSP_RX_USED => G_RX_USED, G_DSP_TX_USED => G_TX_USED,
            G_AES50_PORTS => G_AES50_PORTS, G_AES50_FIRST_LINE => 0,
            G_AES50_UART_AUX => false, G_AES50_TDM_AUX => false, G_PLATFORM_ID => 3, G_LOCAL_IO => true)
        port map (
            clk_fs1024_i => clk_audio, clk50_i => clk_rmii, clk_fs512_o => bclk,
            clk_fs256_o => open, fsync_o => open, frame_reset_i => rst,
            frame_phase_o => phase, frame_ready_o => ready, frame_status_extra_i => observe_sync,
            wing_io_enable_o => io_bits, wing_mdio_o => mdio, wing_clock_counts_i => clock_counts,
            wing_adda_o => adda_bits, wing_ha_o => ha_bits, local_adc_i => local_adc, local_dac_o => local_dac,
            dsp_tdm_i => dsp_return, dsp_valid_i => from_dsp_valid, dsp_tdm_o => dsp_send,
            dsp_tx_enable_i => to_dsp_enable,
            dsp_reset_release_o => req_reset, dsp_audio_enable_o => req_fs, dsp_audio_valid_o => req_valid,
            spi_ncs_i => ctrl_sel, spi_clk_i => host_sck, spi_mosi_i => host_mosi, spi_miso_o => ctrl_miso,
            cfg_bits_o => open, tdm_i => (others => '0'), tdm_o => open, tdm_par_o => open,
            aes50_rst_i => rmii_rst, aes50_sys_mode_i => (others => '1'), -- AES master, TDM slave
            aes50_rmii_crs_dv_i => rx_dv, aes50_rmii_rxd_i => rx_dibits,
            aes50_rmii_tx_en_o => tx_enable, aes50_rmii_txd_o => tx_dibits, aes50_phy_rst_n_o => phy_reset_n,
            aes50_clk_a_rx_i => sync_a_rx, aes50_clk_a_tx_o => sync_a_tx, aes50_clk_a_tx_en_o => sync_a_de,
            aes50_clk_b_rx_i => sync_b_rx, aes50_clk_b_tx_o => sync_b_tx, aes50_clk_b_tx_en_o => sync_b_de,
            aes50_tdm_aux_o => open, aes50_uart_o => open, aes50_ok_o => open,
            aes67_rmii_tx_en_o => open, aes67_rmii_txd_o => open, aes67_irq_o => open, aes67_pll_ref_o => open);
end architecture;
