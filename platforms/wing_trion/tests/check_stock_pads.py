#!/usr/bin/env python3
"""Compare a generated WING stage's pads with the stock T55 image (stock-pads.tsv).

usage: check_stock_pads.py STAGE [tb_wing_pads.vcd]

stock-pads.tsv is derived from the stock bitstream and netlist only. For every
pad in board-pins.tsv this checks the direction, the drive strength and slew
of outputs and the pull of inputs against stock, and that each output the
stock image holds at a static level after configuration has that level before
the host writes: in the product stage from tb_wing_pads' VCD (values just
before its first CSR write), in the fabric-ID stage from wing_fpga.v's
constant assignments. In the product stage every output stock drives as a
clock (idle clock:N) must toggle there too, and an inout pad must be an
inout in stock with stock's DS/slew/pull; one stock holds at a static level
must be driven (OE 1) at that level.
"""
import csv
import re
import sys
from pathlib import Path
from xml.etree import ElementTree as ET

# Deliberate, documented deviations from stock (pinverify RESULTS.md).
DEVIATIONS = {
    "V1": "MISO is tri-stated while no select is low; stock always drives it (RESULTS 4: safe)",
    "V6": "select input keeps a weak pull-up; stock has none (RESULTS 4: harmless)",
    "J2": "select input keeps a weak pull-up; stock has none (RESULTS 4: harmless)",
}


def stock_table():
    lines = (l for l in open(Path(__file__).with_name("stock-pads.tsv")) if not l.startswith("#"))
    return {r["ball"]: r for r in csv.DictReader(lines, delimiter="\t")}


def peri(stage):
    ns = {"efxpt": "http://www.efinixinc.com/peri_design_db"}
    root = ET.parse(next(stage.glob("*.peri.xml"))).getroot()
    pads = {}
    for gpio in root.iterfind(".//efxpt:gpio", ns):
        out = gpio.find("efxpt:output_config", ns)
        inp = gpio.find("efxpt:input_config", ns)
        pads[gpio.get("gpio_def")] = dict(
            mode=gpio.get("mode"),
            ds=out.get("drive_strength") if out is not None else None,
            slew=out.get("is_slew_rate", "false") if out is not None else None,
            pull=inp.get("pull_option") if inp is not None else None)
    return pads


def vcd_before_marker(path):
    """Value of every scalar at the time /tb_wing_pads/idle_done first rises."""
    ids, values, stable_since, marker = {}, {}, {}, None
    scope, now = [], 0
    with open(path) as f:
        for line in f:
            tok = line.split()
            if not tok:
                continue
            if tok[0] == "$scope":
                scope.append(tok[2])
            elif tok[0] == "$upscope":
                scope.pop()
            elif tok[0] == "$var":
                ids.setdefault(tok[3], []).append("/".join(scope + [tok[4]]))
            elif tok[0].startswith("#"):
                now = int(tok[0][1:])
            elif tok[0][0] in "01uzxwlh-UZXWLH" and len(tok) == 1 and tok[0][1:] in ids:
                for name in ids[tok[0][1:]]:
                    if name.endswith("tb_wing_pads/idle_done") and tok[0][0] == "1" and marker is None:
                        marker = now
                    if marker is None:
                        if values.get(name) != tok[0][0].upper():
                            stable_since[name] = now
                        values[name] = tok[0][0].upper()
    assert marker is not None, "no idle_done marker in the VCD"
    return values, stable_since, marker


def main():
    stage = Path(sys.argv[1])
    stock, pads = stock_table(), peri(stage)
    ours = list(csv.DictReader(open(stage / "board-pins.tsv"), delimiter="\t"))
    errors, compared = [], 0
    if len(sys.argv) > 2:
        values, since, marker = vcd_before_marker(sys.argv[2])

        def level(name):
            hits = [k for k in values if k.endswith("/dut/" + name)]
            assert len(hits) == 1, (name, hits)
            # Static for the last half of the idle phase, i.e. not toggling.
            return values[hits[0]] if since[hits[0]] <= marker // 2 else "toggling"
    else:
        text = (stage / "wing_fpga.v").read_text()
        const = dict(re.findall(r"assign (\w+) = 1'd([01]);", text))

        def level(name):
            return const.get(name, "not constant")

    for row in ours:
        name, ball, resource = row["signal"], row["ball"], row["resource"]
        mode = row.get("direction") or row["mode"]
        s, p = stock[ball], pads[resource]
        if s["resource"] != resource:
            errors.append(f"{ball}: resource {resource} vs stock {s['resource']}")
        if ball in DEVIATIONS:
            print(f"DEVIATION {ball} ({name}): {DEVIATIONS[ball]}")
            continue
        if mode == "inout":
            if s["direction"] != "inout":
                errors.append(f"{ball} ({name}): inout here, stock direction is {s['direction']}")
            if (p["ds"], p["slew"]) != (s["ds"], {"ENABLE": "true", "DISABLE": "false"}[s["slew"]]):
                errors.append(f"{ball} ({name}): DS {p['ds']} slew {p['slew']} vs stock DS {s['ds']} slew {s['slew']}")
            if {"none": "none", "weak pullup": "up"}.get(p["pull"]) != s["pull"]:
                errors.append(f"{ball} ({name}): pull {p['pull']} vs stock {s['pull']}")
            if s["idle"] in ("0", "1") and len(sys.argv) > 2:
                compared += 1
                got = (level(name + "_out"), level(name + "_oe"))
                if got != (s["idle"], "1"):
                    errors.append(f"{ball} ({name}): idle out/oe {got}, stock drives {s['idle']}")
        if mode == "out" and s["idle"].startswith("clock:") and len(sys.argv) > 2:
            compared += 1
            if level(name) != "toggling":
                errors.append(f"{ball} ({name}): stock clock output, static {level(name)} here")
        if mode in ("out", "clkout"):
            if s["direction"] != "output":
                errors.append(f"{ball} ({name}): we drive it, stock direction is {s['direction']}")
            if (p["ds"], p["slew"]) != (s["ds"], {"ENABLE": "true", "DISABLE": "false"}[s["slew"]]):
                errors.append(f"{ball} ({name}): DS {p['ds']} slew {p['slew']} vs stock DS {s['ds']} slew {s['slew']}")
        if mode == "clkout" and not s["idle"].startswith("clock:"):
            errors.append(f"{ball} ({name}): clock output, stock idle {s['idle']}")
        if mode in ("in", "pllin"):
            if s["direction"] not in ("input", "not-in-model"):
                errors.append(f"{ball} ({name}): input here, stock direction is {s['direction']}")
            if {"none": "none", "weak pullup": "up"}.get(p["pull"]) != s["pull"]:
                errors.append(f"{ball} ({name}): pull {p['pull']} vs stock {s['pull']}")
        if mode == "out" and s["idle"] in ("0", "1"):
            compared += 1
            got = level(name)
            if got != s["idle"]:
                errors.append(f"{ball} ({name}): idle {got}, stock {s['idle']}")
    for error in errors:
        print("FAIL", error)
    if errors:
        sys.exit(1)
    print(f"PASS {len(ours)} pads match stock direction/DS/slew/pull; {compared} static stock idle levels equal")


if __name__ == "__main__":
    main()
