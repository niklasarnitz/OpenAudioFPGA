#!/usr/bin/env python3
"""Stage the 925cc382-based WING identity-only Efinity design; bind its native binary."""
import argparse
import hashlib
import json
import sys
from functools import reduce
from operator import xor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT))
from platforms.wing_trion.generate import HOST, LOCAL_IO, MDIO, PLLS, PORT_B, STOCK_IDLE, emit_efinity
from migen import Case, Cat, ClockDomain, If, Module, Record, Signal
from migen.genlib.cdc import MultiReg
from migen.fhdl import verilog
from spi_bone import SPIBone

BASE = "925cc382a2c65affa7866dc313d598a187b6d0d7"
PROFILE = "wing-compact-t55-fabric-id-v1"
CLOCK = 49152000  # E3 through PLL_TL0, as in the product image
REFERENCE = 25000000  # R2 through PLL_BL0
# Read-only edge counters at the product image's addresses (wing_*_count).
COUNTERS = {0x1824: ("clk_audio_count", CLOCK), 0x1828: ("clk_ref_count", REFERENCE)}
# Same PLL settings as the product image; only R2's own rate is needed here.
FABRIC_PLLS = {"pll_audio": {**PLLS["pll_audio"], "outputs": {"clk_audio": (0, 6)}}, "pll_ref": {**PLLS["pll_ref"], "outputs": {"clk_ref": (1, 8)}}}
IMAGE = "wing-fpga.hex.bin"
# W9, L5, the Port B sync D/DE pads and MDC/MDIO are constant low, which is
# the stock image's level until its host sets the matching control bits and
# the product image's level until wing_io_enable/wing_mdio. Port B TX_EN and
# TXD0/1 (U6, Y14, AB13) are low as stock drives them without a link. The
# product image's other stock-idle pads keep the same constant level.
FIXED = ("phy_ab_reset_n", "phy_l5_reset_n", "phy_b_txen", "phy_b_txd0", "phy_b_txd1", "sync_b_a_d",
         "sync_b_a_de", "sync_b_b_d", "sync_b_b_de", *MDIO, *(f"stock_idle_{b.lower()}" for b, (_, level) in STOCK_IDLE.items() if not level),
         *(n for n, (mode, *_, idle) in LOCAL_IO.items() if mode == "out" and idle == 0))
# The local converter outputs hold stock's power-up level: muted, in reset,
# frame sync off (E15 high, A17/P3 low), SS3 closed with both selects high.
# Their clocks, K8 and U10 are not driven.
# The four active-low DSP resets (U12, B14, A9, A2) are constant high: stock
# releases them from configuration on and only its host pulses them low.
# AB12/AA13 (Port B sync receiver enables, active low) stay at stock's idle 1:
# this image never transmits sync.
HIGH = (*(f"dsp{n}_reset_n" for n in range(1, 5)), "sync_b_b_re_n", "sync_b_a_re_n",
        *(f"stock_idle_{b.lower()}" for b, (_, level) in STOCK_IDLE.items() if level),
        *(n for n, (mode, *_, idle) in LOCAL_IO.items() if mode == "out" and idle == 1))
PIN_SCHEMA = {ref: ("pllin", ball, resource) for ref, ball, resource in (p["ref"] for p in FABRIC_PLLS.values())}
PIN_SCHEMA.update(HOST)
for name in (*(n for n in (*FIXED, *HIGH) if n in PORT_B), "sync_b_a_observe", "sync_b_b_observe"):
    PIN_SCHEMA[name] = PORT_B[name][:3]
for name, (ball, resource, _) in MDIO.items():
    PIN_SCHEMA[name] = ("out", ball, resource)
for name, (mode, ball, resource, _, idle) in LOCAL_IO.items():
    if mode == "out" and idle is not None:
        PIN_SCHEMA[name] = ("out", ball, resource)
for ball, (resource, _) in STOCK_IDLE.items():
    PIN_SCHEMA[f"stock_idle_{ball.lower()}"] = ("out", ball, resource)
for dsp in json.loads((ROOT / "consoles/wing/profile-tdm16.json").read_text())["dsp"]:
    PIN_SCHEMA[f"dsp{dsp['id']}_reset_n"] = ("out", *dsp["reset_n"])
    # As stock and the product image: R2 on every DSP CLKIN (DS 3, slew).
    PIN_SCHEMA[f"dsp{dsp['id']}_clkin"] = ("clkout", *dsp["clkin"])


def sha(data):
    return hashlib.sha256(data).hexdigest()


def source_identity():
    files = [Path(__file__).resolve(), HERE / "identity.sdc", ROOT / "litex_soc/spi_bone.py",
             ROOT / "litex_soc/requirements.txt", HERE.parent / "generate.py",
             ROOT / "consoles/wing/profile-tdm16.json"]
    sources = {str(p.relative_to(ROOT)): sha(p.read_bytes()) for p in files}
    digest = sha(json.dumps({"base": BASE, "inputs": sources}, sort_keys=True).encode())
    return digest, sources


def generate(out):
    out.mkdir(parents=True, exist_ok=False)
    digest, sources = source_identity()
    build = int(digest[:8], 16)
    # Capability bit 5: the product image's clock counters at the same addresses.
    registers = {0x1800: ("magic", 0x57494e47), 0x1804: ("abi", 0x00020000),
                 0x1808: ("build", build), 0x180c: ("caps", 0x20), 0x1810: ("status", 1)}

    top = Module()
    top.clock_domains.cd_sys = ClockDomain("sys", reset_less=True)
    io = {name: Signal(name=name) for name, (mode, _, _) in PIN_SCHEMA.items()
          if name != "host_miso" and mode not in ("pllin", "clkout")}
    io.update({clock: Signal(name=clock) for clock in ("clk_audio", "clk_ref")})
    for part in ("in", "out", "oe"):
        io[f"host_miso_{part}"] = Signal(name=f"host_miso_{part}")
    pads = Record([("cs_n", 1), ("clk", 1), ("mosi", 1), ("miso", 1)])
    top.submodules.bridge = bridge = SPIBone(pads, with_tristate=False, with_burst=False,
                                              safe_routing=True, read_only=True)
    started = Signal(8, reset=0)
    # SS0/both selected/unselected immediately disables the physical MISO driver.
    deselect = Signal()
    top.sync += started.eq(Cat(1, started[:-1]))
    top.comb += [top.cd_sys.clk.eq(io["clk_audio"]),
                 deselect.eq(io["ctrl_cs_n"] | ~io["dsp_cs_n"] | ~started[-1]),
                 pads.cs_n.eq(deselect), pads.clk.eq(io["host_sck"]), pads.mosi.eq(io["host_mosi"]),
                 io["host_miso_oe"].eq(~deselect), io["host_miso_out"].eq(pads.miso)]
    top.comb += [io[name].eq(0) for name in FIXED] + [io[name].eq(1) for name in HIGH]
    # Free-running E3 and R2 edge counters. R2 crosses into E3 as Gray code.
    top.clock_domains.cd_ref = ClockDomain("ref", reset_less=True)
    top.comb += top.cd_ref.clk.eq(io["clk_ref"])
    audio_count, ref_binary, ref_gray, ref_sync, ref_count = (
        Signal(32, name=n) for n in ("audio_count", "ref_binary", "ref_gray", "ref_gray_sync", "ref_count"))
    top.sync += audio_count.eq(audio_count + 1)
    top.sync.ref += [ref_binary.eq(ref_binary + 1), ref_gray.eq(ref_binary ^ (ref_binary >> 1))]
    top.specials += MultiReg(ref_gray, ref_sync, "sys")
    top.sync += ref_count.eq(Cat(*[reduce(xor, ref_sync[i:]) for i in range(32)]))
    live = {0x1824: audio_count, 0x1828: ref_count}
    bus = bridge.bus
    # One-clock slave response; no combinational path through the master's FSM.
    top.sync += [bus.ack.eq(0), bus.err.eq(0),
                 If(bus.cyc & bus.stb & ~bus.we & ~bus.ack & ~bus.err,
                    Case(bus.adr, {**{addr >> 2: [bus.dat_r.eq(value), bus.ack.eq(1)]
                                     for addr, value in {**{a: v for a, (_, v) in registers.items()}, **live}.items()},
                                   "default": bus.err.eq(1)}))]
    (out / "wing_fpga.v").write_text(str(verilog.convert(top, ios=set(io.values()), name="wing_fpga")))
    emit_efinity(out, PIN_SCHEMA, ["wing_fpga.v"], FABRIC_PLLS)
    (out / "wing.sdc").write_bytes((HERE / "identity.sdc").read_bytes())
    (out / "board-pins.tsv").write_text("signal\tmode\tball\tresource\trun_policy\n" + "".join(
        f"{n}\t{mode}\t{b}\t{r}\t{'constant low' if n in FIXED else 'constant high' if n in HIGH else 'SS1-only OE' if mode == 'inout' else 'R2 clock' if mode == 'clkout' else 'PLL reference' if mode == 'pllin' else 'input'}\n"
        for n, (mode, b, r) in PIN_SCHEMA.items()))
    manifest = dict(profile=PROFILE, source_base=BASE, source_sha256=digest, source_inputs=sources,
                    build_id=build, fabric_clock_hz=CLOCK, reference_clock_hz=REFERENCE,
                    transport=dict(device="/dev/spibone0", compatible="openmixer,wing-spibone",
                                   chip_select=1, mode=0, max_hz=2000000, address_unit="byte"),
                    configuration=dict(device="/dev/spidev1.0", no_cs=True, width=1, offset=0),
                    registers=[dict(address=a, name=n, value=v, access="RO") for a, (n, v) in registers.items()],
                    counters=[dict(address=a, name=n, nominal_hz=hz, access="RO") for a, (n, hz) in COUNTERS.items()],
                    pins_sha256=sha((out / "board-pins.tsv").read_bytes()),
                    efinity_inputs={n: sha((out / n).read_bytes()) for n in
                                    ("wing_fpga.v", "wing-fpga.xml", "wing-fpga.peri.xml", "wing.sdc")})
    (out / "manifest.unbound.json").write_text(json.dumps(manifest, indent=2) + "\n")


def bind(out):
    manifest = json.loads((out / "manifest.unbound.json").read_text())
    for name, expected in manifest["efinity_inputs"].items():
        if sha((out / name).read_bytes()) != expected:
            raise ValueError(f"changed synthesis input: {name}")
    data = (out / "outflow" / IMAGE).read_bytes()
    if not ({b"Family: Trion", b"Device: T55F484", b"Width: 1", b"Mode: passive"}
            <= set(data[:256].splitlines()) and data[256:260] == bytes.fromhex("168a2236")):
        raise ValueError(f"not native passive x1: {data[256:272].hex()}")
    manifest["bitstream"] = dict(file=IMAGE, sha256=sha(data), size=len(data))
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--bind", action="store_true")
    args = parser.parse_args()
    (bind if args.bind else generate)(args.out)
