#!/usr/bin/env python3
"""Stage the fork's mixed-language SoC and WING board wiring for Efinity."""
import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "litex_soc"))
from generate import build
from wing_contract import BOARD_PROFILE, sha256

NAME = "wing-fpga"
DEVICE = "T55F484"
VERSION = "2026.1.132"
AES50_REV = "bffe14e91636efe0c873adfc8244731d610f9e1c"
HOST = {
    "host_sck": ("in", "W1", "GPIOL_01"), "host_mosi": ("in", "V2", "GPIOL_08"),
    "host_miso": ("inout", "V1", "GPIOL_09"),
    # As stock: J2 (i.MX GPIO2_26) low selects the registers, V6 (GPIO2_27)
    # low the DSP passthrough. The DT lists GPIO2_27 as CS0 and GPIO2_26 as CS1.
    "ctrl_cs_n": ("in", "J2", "GPIOL_117"), "dsp_cs_n": ("in", "V6", "GPIOL_04"),
}
# Stock clocking (3.1.2 PLL PCR and recovered netlist). E3 (GPIOL_160, Si5351
# CLK4/5 = 1024 fs) is the only reference of PLL_TL0 (CLKIN index 3, M 12,
# N 1, O 2, divider 6: E3 again). R2 (GPIOL_15, Si5351 CLK0 = its 25 MHz
# crystal) is the only reference of PLL_BL0 (CLKIN index 2, M 64, N 1, O 8;
# divider 4: 2 x R2 = 50 MHz RMII, divider 8: R2 for the DSP CLKINs). Both
# use internal feedback; neither pad can drive a global clock directly.
# PLL_TL0 CLKOUT1 (divider 3, 98.304 MHz, stock gclk_3) clocks the local
# converter logic, 2048 ticks per frame (localio RESULTS.md section 4); stock
# CLKOUT2 (divider 2) has no ADDA use and is not generated.
# Efinity: VCO = FIN * M / N (500-1600 MHz), FOUT = VCO / (O * divider).
# M3 has no consumer in stock and is not used.
PLLS = {
    "pll_audio": dict(pll_def="PLL_TL0", ref=("pll_ref_e3", "E3", "GPIOL_160"), ref_id=3, ref_mhz=49.152,
                      m=12, n=1, o=2, outputs={"clk_audio": (0, 6), "clk_adda": (1, 3)}),
    "pll_ref": dict(pll_def="PLL_BL0", ref=("pll_ref_r2", "R2", "GPIOL_15"), ref_id=2, ref_mhz=25.0,
                    m=64, n=1, o=8, outputs={"clk_rmii": (0, 4), "clk_ref": (1, 8)}),
}
# Clock-output pads (Efinity clkout mode): stock drives the three RMII REF
# pads with inverted 2 x R2 (~gclk_1) and the DSP CLKINs with R2 (gclk_0),
# all DS 3 with slew-rate control.
RMII_REFS = {"phy_b_ref": ("AB15", "GPIOB_RXP14"), "rmii_ref_ab11": ("AB11", "GPIOB_RXP00"),
             "rmii_ref_w14": ("W14", "GPIOB_RXN19")}


def clock_pad(name):
    """PLL output clock and inversion of a clkout pad."""
    return ("clk_rmii", True) if name in RMII_REFS else ("clk_ref", False)
PORT_B = {
    "phy_b_dv": ("in", "R10", "GPIOB_RXN01", "dv(0)"),
    "phy_b_rxd0": ("in", "V9", "GPIOB_TXP19", "rxd(0)"),
    "phy_b_rxd1": ("in", "AA15", "GPIOB_RXN20", "rxd(1)"),
    "phy_b_txen": ("out", "U6", "GPIOL_12", "txen(0)"),
    "phy_b_txd0": ("out", "Y14", "GPIOB_RXP16", "txd(0)"),
    "phy_b_txd1": ("out", "AB13", "GPIOB_RXP10", "txd(1)"),
    # Stock (3.1.2 PCR + netlist): W9 and the sync D/DE pads are plain outputs
    # with a static output enable, low from configuration until the host sets
    # its control bit. Ours are low until the matching wing_io_enable bit.
    "phy_ab_reset_n": ("out", "W9", "GPIOB_TXN19", "phy_reset(0) and io_enable(0)"),
    # Observe-only until R vs /RE is distinguished; neither is ever driven.
    "sync_b_a_observe": ("in", "T6", "GPIOL_14", "sync_a_rx(0)"),
    "sync_b_b_observe": ("in", "R7", "GPIOL_18", "sync_b_rx(0)"),
    "sync_b_a_d": ("out", "L6", "GPIOL_72", "sync_a_tx(0) and io_enable(1)"),
    "sync_b_a_de": ("out", "T4", "GPIOL_13", "sync_a_de(0) and io_enable(1)"),
    "sync_b_b_d": ("out", "K7", "GPIOL_76", "sync_b_tx(0) and io_enable(1)"),
    "sync_b_b_de": ("out", "AA12", "GPIOB_RXP05", "sync_b_de(0) and io_enable(1)"),
    # Stock (stocksim RESULTS.md row 4): FFs on the same edge as T4/AA12, AB12
    # low exactly while side A transmits, AA13 low while side B transmits,
    # high otherwise. Inferred active-low receiver enables of the opposite
    # pair (the stock FSM reads R7 while A drives); not board-verified.
    "sync_b_b_re_n": ("out", "AB12", "GPIOB_RXN05", "not (sync_a_de(0) and io_enable(1))"),
    "sync_b_a_re_n": ("out", "AA13", "GPIOB_RXN10", "not (sync_b_de(0) and io_enable(1))"),
    # Stock creg0 bit 31: low from configuration, released 20 ms before W9.
    # Second PHY reset candidate; which PHY it serves is not established.
    "phy_l5_reset_n": ("out", "L5", "GPIOL_71", "io_enable(2)"),
}
# Stock creg0 bits 15/16: plain outputs, low until written; its host bit-bangs
# a clause-22 write to PHY address 0 on them and never reads MDIO back.
MDIO = {"phy_mdc": ("AA10", "GPIOB_TXN26", "mdio(0)"), "phy_mdio": ("AB10", "GPIOB_TXP26", "mdio(1)")}
# Stock outputs (static OE, DS 1, slew, no pull) with no function here, driven
# at the level stock holds from configuration until its host writes. Levels
# are from the full stock-model simulation (pinverify RESULTS.md, "Stock pads
# driven by stock but left undriven by us"); without this they would float to
# the global weak pull-up. AB9 is a stock Port-C FF, not a DSP reset. Not
# driven: stock clock outputs and the input-dependent F10/N4/Y6. The local
# converter pads (LOCAL_IO) are driven by their function.
STOCK_IDLE = {ball: (resource, level) for level, pads in ((0, {
    "A16": "GPIOT_RXP20", "A18": "GPIOR_167", "A19": "GPIOR_169", "AA16": "GPIOB_RXP20", "AA5": "GPIOB_TXP08",
    "AA6": "GPIOB_TXN14", "AA8": "GPIOB_TXN22", "AA9": "GPIOB_TXN24", "AB3": "GPIOB_TXP07", "AB4": "GPIOB_TXN07",
    "AB5": "GPIOB_TXN08", "AB6": "GPIOB_TXP14", "AB8": "GPIOB_TXP22", "AB9": "GPIOB_TXP24", "B17": "GPIOT_RXN21",
    "C18": "GPIOR_166", "C22": "GPIOR_182", "E19": "GPIOR_170", "E5": "GPIOL_162",
    "G12": "GPIOT_RXN08", "G5": "GPIOL_147",
    "H12": "GPIOT_RXP08", "H7": "GPIOT_TXN15", "J5": "GPIOL_85",
    "K6": "GPIOL_77", "L3": "GPIOL_73", "L4": "GPIOL_74", "N5": "GPIOL_53", "N7": "GPIOL_40",
    "P1": "GPIOL_52", "P2": "GPIOL_50", "P5": "GPIOL_47", "R1": "GPIOL_49",
    "W12": "GPIOB_RXN08",
    "W4": "GPIOB_TXN03", "Y1": "GPIOB_TXN05"}), (1, {
    # H6: the XMOS reset (active low), released; the others carry no known role.
    "AA1": "GPIOB_TXP05", "C15": "GPIOT_RXN23", "H6": "GPIOL_123",
    "M7": "GPIOL_58", "N2": "GPIOL_63",
    "U9": "GPIOB_TXP23", "W10": "GPIOB_TXP25", "W11": "GPIOB_RXP03", "W15": "GPIOB_RXN29"})) for ball, resource in pads.items()}

# WING Compact local converters (localio RESULTS.md, stock netlist drivers in
# tests/stock-pads.tsv): name -> (mode, ball, resource, signal, stock idle).
# The idle level is what stock holds from configuration until its host
# writes; the fabric-ID image drives exactly that constant. None: a stock
# clock output (or inout), not driven by the fabric-ID image.
LOCAL_IO = {
    # 256 fs ADC clock on four pads from one FF (stock n_224_362_LC2).
    **{f"adda_mclk_{b.lower()}": ("out", b, r, "lio_adda_mclk", None) for b, r in (
        ("E13", "GPIOT_RXN14"), ("J16", "GPIOT_RXP27"), ("F15", "GPIOT_RXN24"), ("E16", "GPIOT_RXN28"))},
    "adda_fsync": ("out", "F13", "GPIOT_RXP14", "lio_adda_fsync", 0),
    "dac_bclk": ("out", "F16", "GPIOT_RXP28", "lio_dac_bclk", None),
    "dac_lrck": ("out", "E15", "GPIOT_RXP22", "lio_dac_lrck", 1),
    # Stock n_292_525/n_3_272: NOT LRCK while their other gating FFs, of an
    # unidentified register, are at power-up 0 (stocksim RESULTS.md row 3).
    "dac_lrck_n_a17": ("out", "A17", "GPIOT_RXP21", "not lio_dac_lrck", 0),
    "dac_lrck_n_p3": ("out", "P3", "GPIOL_51", "not lio_dac_lrck", 0),
    "adc_data0": ("in", "G13", "GPIOT_RXN12", "lio_adc_in(0)", None),
    "adc_data1": ("in", "V11", "GPIOB_RXN03", "lio_adc_in(1)", None),
    # Stock: driven low unless creg0 bit 12 (Compact) makes it the third ADC lane.
    "adc_data2": ("inout", "U10", "GPIOB_TXN23", ("'0'", "lio_u10_oe", "lio_adc_in(2)"), None),
    **{f"dac_data{i}": ("out", b, r, f"lio_dac_out({i})", 0) for i, (b, r) in enumerate((
        ("V10", "GPIOB_TXN25"), ("V14", "GPIOB_RXP19"), ("H14", "GPIOT_RXN16"), ("U11", "GPIOB_RXP06")))},
    "dac_data4_g15": ("out", "G15", "GPIOT_RXP24", "lio_g15", 0),
    # Stock TL0 CLKOUT0 through a clock pad, read back to start the counter.
    "adda_clk_k8": ("inout", "K8", "GPIOL_75", ("lio_k8_out", "'1'", "lio_k8_in"), None),
    "ad_reset_n": ("out", "D14", "GPIOT_RXN19", "lio_ad_reset_n", 0),
    "da_reset_n": ("out", "G14", "GPIOT_RXP16", "lio_da_reset_n", 0),
    "dac_muteoff": ("out", "U14", "GPIOB_RXN18", "lio_muteoff", 0),
    "ss3_cs_n": ("in", "G1", "GPIOL_136", "lio_ss3_cs_n", None),
    "ss3_sck": ("out", "T12", "GPIOB_RXN09", "lio_ss3_sck", 0),
    "ss3_mosi": ("out", "H13", "GPIOT_RXP12", "lio_ss3_mosi", 0),
    "adc_cs_n": ("out", "K15", "GPIOR_188", "lio_adc_cs_n", 1),
    "dac_cs_n": ("out", "R12", "GPIOB_RXP09", "lio_dac_cs_n", 1),
    "ha_latch": ("out", "M15", "GPIOR_186", "lio_ha_latch", 0),
    "ha_l15": ("out", "L15", "GPIOR_187", "lio_ha_l15", 1),
}


def emit_top(out, profile, count):
    pins = dict(HOST)
    assignments = []

    def pin(name, mode, location, signal):
        ball, resource = location
        assert name not in pins and all(ball != p[1] and resource != p[2] for p in pins.values()), name
        assert ball not in {"A6", "D10"}
        assert ball not in {"T6", "R7"} or mode == "in"
        pins[name] = (mode, ball, resource)
        if mode in ("clkout", "pllin"):
            return  # Periphery only: no fabric port.
        if mode == "inout":
            data, enable, target = signal
            assignments.extend((f"    {name}_out <= {data};", f"    {name}_oe <= {enable};",
                                f"    {target} <= {name}_in;"))
            return
        left, right = (signal, name) if mode == "in" else (name, signal)
        assignments.append(f"    {left} <= {right};")

    for ref_name, ball, resource in (pll["ref"] for pll in PLLS.values()):
        pin(ref_name, "pllin", (ball, resource), None)

    used = {"tx": [], "rx": []}
    owners = {"tx": [], "rx": []}
    width = profile["slots"]
    for i, dsp in enumerate(profile["dsp"]):
        n = dsp["id"]
        assert n == i + 1
        for signal, loc in dsp["spi"].items():
            pin(f"dsp{n}_dpi_{signal}", "in" if signal == "miso" else "out", loc, f"dpi_{signal}({i})")
        pin(f"dsp{n}_clkin", "clkout", dsp["clkin"], None)
        if dsp["reset_n"]:
            pin(f"dsp{n}_reset_n", "out", dsp["reset_n"], f"reset_n({i})")
        for direction in ("tx", "rx"):
            pin(f"dsp{n}_{direction}_bclk", "out", dsp[f"{direction}_clock"][1:], "bclk")
            pin(f"dsp{n}_{direction}_fs", "out", dsp[f"{direction}_fs"][1:], f"fs({i})")
            for lane, (_, ball, resource) in enumerate(dsp[direction]):
                vec = "from_dsp" if direction == "tx" else "to_dsp"
                slots = min(width, max(0, dsp["slots_used"] - width * lane))
                pin(f"dsp{n}_{direction}_data{lane}", "in" if direction == "tx" else "out",
                    (ball, resource), f"{vec}({len(used[direction])})")
                used[direction].append(((dsp["first_id"] + width * lane) * 64 + slots) if slots else 0)
                owners[direction].append(i)

    for name, location in RMII_REFS.items():
        pin(name, "clkout", location, None)
    for name, (ball, resource, signal) in MDIO.items():
        pin(name, "out", (ball, resource), signal)
    for name, (mode, ball, resource, signal, _) in LOCAL_IO.items():
        pin(name, mode, (ball, resource), signal)
    for ball, (resource, level) in STOCK_IDLE.items():
        pin(f"stock_idle_{ball.lower()}", "out", (ball, resource), f"'{level}'")
    for name, (mode, ball, resource, signal) in PORT_B.items():
        # Profile 0 retains the exact same physical clock and stimulus pads.
        if not count and mode == "out":
            signal = "'1'" if name.endswith("_re_n") else "'0'"
        if not count and mode == "in":
            signal = name + "_unused"
        pin(name, mode, (ball, resource), signal)

    lanes = max(map(len, used.values()))
    packs = []
    for direction in ("tx", "rx"):
        packs.extend('"' + ''.join(f'{v:0{width}b}' for v in reversed(seq + [0] * (lanes - len(seq)))) + '"'
                     for seq, width in ((used[direction], 15), (owners[direction], 2)))
    for lane in range(len(used["tx"]), lanes):
        assignments.append(f"    from_dsp({lane}) <= '0';")

    taps = []
    for i in range(1, count):
        assignments.extend((f"    dv({i}) <= stimulus({i * 4});",
                            f"    rxd({i * 2 + 1} downto {i * 2}) <= stimulus({i * 4 + 2} downto {i * 4 + 1});",
                            f"    sync_a_rx({i}) <= stimulus({i * 4 + 3});",
                            f"    sync_b_rx({i}) <= stimulus({i * 4 + 4});"))
        taps.extend(f"{signal}({i})" for signal in ("txen", "phy_reset", "sync_a_tx", "sync_a_de", "sync_b_tx", "sync_b_de"))
        taps.extend(f"txd({bit})" for bit in (2*i, 2*i+1))
    if taps:
        assignments.append("""    process(clk_rmii)
    begin
        if rising_edge(clk_rmii) then
            stimulus <= stimulus(14 downto 0) & (stimulus(15) xor stimulus(13) xor phy_b_dv xor phy_b_rxd0);
            observed <= """ + " xor ".join(taps) + ";\n        end if;\n    end process;")

    # PLL output clocks enter the fabric as input ports named after the clock.
    ports = [f"{clock} : in std_logic" for pll in PLLS.values() for clock in pll["outputs"]]
    for name, (mode, _, _) in pins.items():
        if mode in ("clkout", "pllin"):
            continue
        ports.extend((f"{name}_out : out std_logic", f"{name}_oe : out std_logic", f"{name}_in : in std_logic")
                     if mode == "inout" else (f"{name} : {mode} std_logic",))
    (out / "wing_fpga.vhd").write_text(f"""library ieee;
use ieee.std_logic_1164.all;
entity wing_fpga is
    port ({'; '.join(ports)});
end entity;
architecture rtl of wing_fpga is
    signal bclk : std_logic;
    signal dpi_miso, dpi_sel, dpi_sck, dpi_mosi, reset_n, fs : std_logic_vector(3 downto 0);
    signal from_dsp, to_dsp : std_logic_vector({lanes - 1} downto 0);
    signal dv, txen, phy_reset, sync_a_tx, sync_a_de, sync_b_tx, sync_b_de : std_logic_vector({count - 1} downto 0);
    signal sync_a_rx, sync_b_rx : std_logic_vector({count - 1} downto 0);
    signal io_enable : std_logic_vector(2 downto 0);
    signal mdio : std_logic_vector(1 downto 0);
    signal rxd, txd : std_logic_vector({2*count - 1} downto 0);
    signal stimulus : std_logic_vector(15 downto 0) := x"19C1";
    signal observed : std_logic := '0';
    signal phy_b_dv_unused, phy_b_rxd0_unused, phy_b_rxd1_unused : std_logic;
    signal lio_adc_in : std_logic_vector(2 downto 0);
    signal lio_dac_out : std_logic_vector(3 downto 0);
    signal lio_adda_mclk, lio_adda_fsync, lio_dac_bclk, lio_dac_lrck, lio_k8_in, lio_k8_out, lio_g15, lio_u10_oe,
           lio_ss3_cs_n, lio_ad_reset_n, lio_da_reset_n, lio_muteoff, lio_ss3_sck, lio_ss3_mosi, lio_adc_cs_n,
           lio_dac_cs_n, lio_ha_latch, lio_ha_l15 : std_logic;
    signal sync_b_a_observe_unused, sync_b_b_observe_unused : std_logic;
begin
    console : entity work.wing_common
        generic map ({count}, {lanes}, {packs[0]}, {packs[2]}, {packs[1]}, {packs[3]})
        port map (clk_audio, clk_rmii, clk_ref, host_sck, host_mosi, ctrl_cs_n, dsp_cs_n,
                  host_miso_out, host_miso_oe, bclk, dpi_miso, dpi_sel, dpi_sck, dpi_mosi,
                  reset_n, fs, from_dsp, to_dsp, dv, sync_a_rx, sync_b_rx, rxd,
                  txen, phy_reset, sync_a_tx, sync_a_de, sync_b_tx, sync_b_de, txd, io_enable, mdio, observed,
                  clk_adda => clk_adda, ss3_cs_n => lio_ss3_cs_n, k8_in => lio_k8_in, adc_in => lio_adc_in,
                  adda_mclk => lio_adda_mclk, adda_fsync => lio_adda_fsync, dac_bclk => lio_dac_bclk, k8_out => lio_k8_out,
                  g15 => lio_g15, u10_oe => lio_u10_oe, dac_lrck => lio_dac_lrck, dac_out => lio_dac_out,
                  ad_reset_n => lio_ad_reset_n, da_reset_n => lio_da_reset_n, muteoff => lio_muteoff, ss3_sck => lio_ss3_sck,
                  ss3_mosi => lio_ss3_mosi, adc_cs_n => lio_adc_cs_n, dac_cs_n => lio_dac_cs_n, ha_latch => lio_ha_latch,
                  ha_l15 => lio_ha_l15);
{chr(10).join(assignments)}
end architecture;
""")
    (out / "board-pins.tsv").write_text("signal\tdirection\tball\tresource\n" + "".join(
        f"{name}\t{mode}\t{ball}\t{resource}\n" for name, (mode, ball, resource) in pins.items()))
    return pins


def xml(prefix, uri, tag, **attrs):
    return ET.Element(f"{prefix}:{tag}", {f"xmlns:{prefix}": uri, **attrs})


def write_xml(out, name, tree):
    ET.indent(tree)
    ET.ElementTree(tree).write(out / name, encoding="UTF-8", xml_declaration=True)


def emit_efinity(out, pins, sources, plls=PLLS):
    peri = xml("efxpt", "http://www.efinixinc.com/peri_design_db", "design_db",
               name=NAME, device_def=DEVICE, version=VERSION, db_version="20261009")
    banks = ET.SubElement(ET.SubElement(peri, "efxpt:device_info"), "efxpt:iobank_info")
    for bank in "1A 1B_1C 1D_1E 1F_1G 2A 2B 2C 2D 2E 2F 3D_TR_BR 4A 4B 4C 4D 4E 4F BL TL".split():
        ET.SubElement(banks, "efxpt:iobank", name=bank, iostd="1.2 V" if bank in ("BL", "TL") else "3.3 V LVTTL / LVCMOS")
    gpio = ET.SubElement(peri, "efxpt:gpio_info", device_def=DEVICE)
    for name, (mode, _, resource) in pins.items():
        io = ET.SubElement(gpio, "efxpt:gpio", name=name, gpio_def=resource,
                           mode={"in": "input", "pllin": "input", "out": "output", "inout": "inout",
                                 "clkout": "clkout"}[mode],
                           is_lvds_gpio=str("_RX" in resource or "_TX" in resource).lower(),
                           io_standard="3.3 V LVTTL / LVCMOS")
        if mode == "pllin":
            ET.SubElement(io, "efxpt:input_config", name=name, conn_type="pll_clkin", pull_option="none",
                          is_register="false", ddio_type="none")
            continue
        if mode == "clkout":
            clock, inverted = clock_pad(name)
            ET.SubElement(io, "efxpt:output_config", name="", register_option="none", clock_name=clock,
                          is_clock_inverted=str(inverted).lower(), is_slew_rate="true", tied_option="none",
                          ddio_type="none", drive_strength="3")
            continue
        if mode != "out":
            ET.SubElement(io, "efxpt:input_config", name=name + "_in" if mode == "inout" else name,
                          conn_type="normal", pull_option="weak pullup" if name in ("ctrl_cs_n", "dsp_cs_n") else "none",
                          is_register="false", ddio_type="none")
        if mode != "in":
            ET.SubElement(io, "efxpt:output_config", name=name + "_out" if mode == "inout" else name,
                          register_option="none", clock_name="", is_slew_rate="true", drive_strength="1",
                          tied_option="none", ddio_type="none")
        if mode == "inout":
            ET.SubElement(io, "efxpt:output_enable_config", name=name + "_oe", is_register="false")
    ET.SubElement(gpio, "efxpt:global_unused_config", state="input with weak pullup")
    pll_info = ET.SubElement(peri, "efxpt:pll_info")
    for name, pll in plls.items():
        # No reset or lock port: stock ties BL0 RSTN high; its TL0 reset (creg0
        # bit 18) only serves its own Si5351 retune, which this flow never does.
        element = ET.SubElement(pll_info, "efxpt:pll", name=name, pll_def=pll["pll_def"], ref_clock_name="",
                                ref_clock_freq=f"{pll['ref_mhz']:.4f}", multiplier=str(pll["m"]),
                                pre_divider=str(pll["n"]), post_divider=str(pll["o"]), reset_name="",
                                locked_name="", is_ipfrz="false", is_bypass_lock="true")
        for clock, (number, divider) in pll["outputs"].items():
            ET.SubElement(element, "efxpt:output_clock", name=clock, number=str(number), out_divider=str(divider),
                          adv_out_phase_shift="0", conn_type="gclk")
        ET.SubElement(element, "efxpt:adv_prop", ref_clock_mode="external", ref_clock1_name="",
                      ext_ref_clock_id=str(pll["ref_id"]), clksel_name="", feedback_clock_name="",
                      feedback_mode="internal")
    for kind in ("lvds", "jtag", "ddr"):
        ET.SubElement(peri, f"efxpt:{kind}_info")
    write_xml(out, NAME + ".peri.xml", peri)
    project = xml("efx", "http://www.efinixinc.com/enf_proj", "project", name=NAME, sw_version=VERSION)
    dev = ET.SubElement(project, "efx:device_info")
    for tag, name in (("family", "Trion"), ("device", DEVICE), ("timing_model", "C4")):
        ET.SubElement(dev, f"efx:{tag}", name=name)
    design = ET.SubElement(project, "efx:design_info", def_veri_version="verilog_2k", def_vhdl_version="vhdl_2008")
    ET.SubElement(design, "efx:top_module", name="wing_fpga")
    for source in sources:
        ET.SubElement(design, "efx:design_file", name=source, version="default", library="default")
    interface = ET.SubElement(project, "efx:interface_info")
    for tag in ("default_peri_file", "peri_file"):
        ET.SubElement(interface, "efx:" + tag, name=NAME + ".peri.xml")
    ET.SubElement(ET.SubElement(project, "efx:constraint_info"), "efx:sdc_file", name="wing.sdc")
    for stage, tool, options in (
        ("synthesis", "efx_map", (("work_dir", "work_syn", "string"), ("max_threads", "4", "integer"))),
        ("place_and_route", "efx_pnr", (("work_dir", "work_pnr", "string"), ("seed", "1", "integer"),
                                       ("max_threads", "4", "integer"))),
        ("bitstream_generation", "efx_pgm", (("mode", "passive", "option"), ("width", "1", "option"),
            ("generate_bit", "on", "bool"), ("generate_hexbin", "on", "bool"), ("bitstream_compression", "off", "bool"))),
    ):
        section = ET.SubElement(project, "efx:" + stage, tool_name=tool)
        for key, value, kind in options:
            ET.SubElement(section, "efx:param", name=key, value=value, value_type="e_" + kind)
    write_xml(out, NAME + ".xml", project)


def generate(out, count):
    aes_rtl = ROOT / "rtl/aes50/rtl"
    if (not (aes_rtl / "aes50_core.vhd").exists() or subprocess.check_output(
            ["git", "-C", str(aes_rtl.parent), "rev-parse", "HEAD"], text=True).strip() != AES50_REV):
        raise ValueError(f"initialize the pinned rtl/aes50 submodule ({AES50_REV})")
    subprocess.run(["git", "-C", str(aes_rtl.parent), "diff", "--exit-code", "HEAD", "--", "rtl"], check=True)
    out.mkdir(parents=True, exist_ok=False)
    build("wing", str(out), count)
    pins = emit_top(out, json.loads((out / "dsp_board_profile.json").read_text()), count)
    sources = [*(aes_rtl / (n + ".vhd") for n in (
        "aes50_pkg", "aes50_dpram", "aes50_fifo", "aes50_uart", "aes50_aux_uart_enc", "aes50_aux_uart_dec",
        "aes50_clk_audio", "aes50_link_ctrl", "aes50_tx_framer", "aes50_rx_deframer", "aes50_tdm_serdes", "aes50_core")),
        *(ROOT / f"rtl/core/{n}.vhd" for n in ("audioclk", "audiomatrix_ram", "audiomatrix_ram_read", "audiomatrix_ram_write",
           "tdm_multichan_rx", "tdm_multichan_tx", "routing_wb", "tdm_frame_io", "openaudio_core")),
        ROOT / "consoles/wing/dsp_spi.vhd", ROOT / "consoles/wing/wing_adda.vhd",
        ROOT / "consoles/wing/wing_common.vhd"]
    for source in sources:
        shutil.copyfile(source, out / source.name)
    subprocess.run(["patch", "--batch", "--forward", "--fuzz=0", "-p2", "-i",
                    str(Path(__file__).with_name("aes50-wing-cdc.patch"))], cwd=out, check=True)
    names = [source.name for source in sources] + ["wing_fpga.vhd", "gateware/openaudio_soc.v"]
    emit_efinity(out, pins, names)
    (out / "sources.txt").write_text("\n".join(names) + "\n")
    sdc = Path(__file__).with_name("wing.sdc").read_text()
    if count:
        sdc += "\n" + Path(__file__).with_name("aes50.sdc").read_text()
    (out / "wing.sdc").write_text(sdc)


def bind(out):
    manifest = json.loads((out / "manifest.unbound.json").read_text())
    if manifest["benchmark_only"]:
        raise ValueError("benchmark profiles cannot be bound for the loader")
    if manifest.get("dsp_board_profile_sha256") != sha256(BOARD_PROFILE):
        raise ValueError("refusing a different or retired DSP board profile")
    path = out / "outflow" / manifest["bitstream"]["file"]
    raw = path.read_bytes()
    header = raw[:256].splitlines()
    if any(i not in header for i in (b"Family: Trion", b"Device: T55F484", b"Width: 1", b"Mode: passive")) or raw[256:260] != bytes.fromhex("168a2236"):
        raise ValueError("not a native T55F484 passive x1 image with intact preamble")
    for name, digest in {**manifest["csr_sha256"], "dsp_board_profile.json": manifest["dsp_board_profile_sha256"]}.items():
        if sha256(out / name) != digest:
            raise ValueError(f"input digest changed: {name}")
    manifest["bitstream"].update(sha256=sha256(path), size_bytes=len(raw))
    shutil.copyfile(path, out / path.name)
    (out / "manifest.candidate.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--aes50-ports", type=int, choices=range(4), default=1)
    parser.add_argument("--bind", action="store_true")
    args = parser.parse_args()
    if args.bind:
        bind(args.output.resolve())
    else:
        generate(args.output.resolve(), args.aes50_ports)
