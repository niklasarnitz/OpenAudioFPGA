"""Export the WING userspace contract from the CSR map actually emitted by LiteX."""
import csv
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
WING_MAGIC = 0x57494E47
WING_ABI = 0x00020000
# Bits 0-3: SPIBone, DSP runtime, Q4.28 audio, physical AES50 B. Bit 4: pad
# enable CSR (wing_io_enable). Bit 5: clock counters (wing_*_count). Bit 6:
# MDC/MDIO bit-bang CSR (wing_mdio). Bit 7: local converters (wing_adda,
# wing_ha, LOCAL IN/OUT routes).
# ABI 2 is unchanged: registers are only appended.
WING_CAPABILITIES = 0xFF
CSR_FILES = ("csr.csv", "csr.json", "software/include/generated/csr.h")
BOARD_PROFILE = ROOT / "consoles/wing/profile-tdm16.json"
WING_REGISTERS = (
    "wing_magic", "wing_abi_version", "wing_build_id", "wing_capabilities", "wing_status",
    "wing_dsp_reset_release", "wing_dsp_audio_enable", "wing_dsp_audio_valid", "wing_io_enable",
    "wing_clk_audio_count", "wing_clk_ref_count", "wing_clk_rmii_count", "wing_dsp_bclk_count", "wing_mdio",
    "wing_adda", "wing_ha",
)
# Stock creg0 positions (localio RESULTS.md section 4) and bank 3 address 0 (section 1).
ADDA_BITS = {"fsync_enable": 6, "muteoff_u14": 8, "compact_lanes": 12, "adda_hold": 18,
             "da_reset_g14": 25, "ad_reset_d14": 26}
HA_BITS = {"select_k15": 0, "select_r12": 1, "ss3_gate": 2, "latch_m15": 3, "l15_low": 4}
# Router IDs after the reserved AES50 A/B/C ranges (sources 1-based, 0 = OFF).
LOCAL_SOURCE = 469  # LOCAL IN 1-24: G13, V11, U10 slots 0-7
LOCAL_DESTINATION = 468  # LOCAL OUT 1-8 (V10, V14, H14, U11 L/R), AUX OUT 7/8 (G15 L/R)
# Rising edges per second at the nominal clock design: E3 through the TL PLL,
# R2 (= DSP CLKIN) and 2 x R2 (= RMII REF) through the BL PLL, and BCLK, which
# only runs while the frame is out of reset.
COUNTER_HZ = {"wing_clk_audio_count": 49152000, "wing_clk_ref_count": 25000000,
              "wing_clk_rmii_count": 50000000, "wing_dsp_bclk_count": 24576000}
WRITE_MASKS = {"wing_dsp_reset_release": 0b1111, "wing_dsp_audio_enable": 15, "wing_dsp_audio_valid": 15,
               "wing_io_enable": 0b111, "wing_mdio": 0b11,
               "wing_adda": sum(1 << b for b in ADDA_BITS.values()), "wing_ha": 0b11111}


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_commit():
    """The checkout commit, and whether tracked files differ from it."""
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    dirty = subprocess.run(["git", "diff", "--quiet", "HEAD", "--"], cwd=ROOT).returncode != 0
    return head, dirty


def source_digest(aes50_ports):
    digest = hashlib.sha256()
    digest.update(bytes([aes50_ports]))
    for directory, pattern in (("rtl/core", "*.vhd"), ("rtl/aes50/rtl", "*.vhd"),
                               ("consoles/wing", "*"), ("platforms/wing_trion", "*"),
                               ("litex_soc", "*.py"), ("litex_soc", "requirements.txt"),
                               (".", ".gitmodules")):
        for path in sorted((ROOT / directory).glob(pattern)):
            if path.is_file():
                digest.update(path.relative_to(ROOT).as_posix().encode() + b"\0")
                digest.update(bytes.fromhex(sha256(path)))
    for path in ("rtl/aes50", "ext/AES67"):
        digest.update(subprocess.check_output(["git", "ls-files", "-s", path], cwd=ROOT))
    return digest.hexdigest()


def export_wing(output, digest, aes50_ports=1):
    out = Path(output)
    with (out / "csr.csv").open(newline="") as f:
        rows = {row[1]: row for row in csv.reader(f) if row and row[0] in ("csr_register", "memory_region")}
    registers = []
    for index, name in enumerate(WING_REGISTERS):
        _, _, offset, size, mode = rows[name]
        # Stable bootstrap addresses also used by driver/spibone/spibone.c.
        assert int(size) == 1 and int(offset, 0) == 0x1800 + 4 * index
        entry = dict(name=name, offset=int(offset, 0), width=32, access=mode.upper())
        if index < 4:
            entry["value"] = (WING_MAGIC, WING_ABI, int(digest[:8], 16), capabilities(aes50_ports))[index]
        if name == "wing_status":
            entry["bits"] = {"ready": 0}
            if aes50_ports:
                entry["bits"]["aes50_b_link"] = 2
        if name == "wing_io_enable":
            entry["bits"] = {"phy_ab_reset_w9": 0, "sync_b": 1, "phy_reset_l5": 2}
        if name == "wing_mdio":
            entry["bits"] = {"mdc_aa10": 0, "mdio_ab10": 1}
        if name == "wing_adda":
            entry["bits"] = ADDA_BITS
        if name == "wing_ha":
            entry["bits"] = HA_BITS
        if name in COUNTER_HZ:
            entry["nominal_hz"] = COUNTER_HZ[name]
        if mode == "rw":
            entry.update(reset=0b1111 if name == "wing_dsp_reset_release" else 0, write_mask=WRITE_MASKS[name])
        registers.append(entry)
    manifest = dict(
        schema_version=2, target="wing-compact-t55f484-fork", device="T55F484", toolchain="Efinity 2026.1.132",
        abi_version=WING_ABI, magic=WING_MAGIC, build_id=int(digest[:8], 16), source_sha256=digest,
        source_commit=source_commit()[0], source_dirty=source_commit()[1],
        feature_flags=capabilities(aes50_ports), num_inputs=768, num_outputs=768,
        num_aes50_ports=aes50_ports, aes50_ports=[dict(port="B", rx=48, tx=48)] if aes50_ports else [],
        benchmark_only=aes50_ports != 1, audio_data_width=32,
        board_qualification="required-before-dsp-fs", fabric_clock_hz=49152000, reference_clock_hz=25000000,
        rmii_clock_hz=50000000,
        registers=registers, routing=dict(base=int(rows["routing"][2], 0), count=768, stride=4, selector_width=10, off=0),
        transport=dict(device="/dev/spibone0", compatible="openmixer,wing-spibone", chip_select=1, mode=0,
                       max_hz=2000000, protocol="litex-spibone-burst", address_unit="byte"),
        csr_sha256={path: sha256(out / path) for path in CSR_FILES},
        bitstream=dict(file="wing-fpga.hex.bin", format="efinity-passive-spi-1x-hex-bin"),
    )
    profile_path = BOARD_PROFILE
    profile = json.loads(profile_path.read_text())
    assert (profile["clkin_hz"], profile["bclk_hz"]) == (COUNTER_HZ["wing_clk_ref_count"],
                                                         COUNTER_HZ["wing_dsp_bclk_count"])
    manifest["audio"] = {k: v for k, v in profile.items() if k != "dsp"}
    manifest["dsp_board_profile_sha256"] = sha256(profile_path)
    shutil.copyfile(profile_path, out / "dsp_board_profile.json")
    channels = {"sources": [], "destinations": []}
    # Capacity is not availability: a DSP without a controllable reset could
    # never boot, so it would get no live routes. All four have one (U12, B14,
    # A9, A2 as in stock), so this list is empty for the WING profiles.
    manifest["unavailable_dsp"] = [dict(dsp=dsp["id"], reason="no qualified reset control")
                                   for dsp in profile["dsp"] if not dsp["reset_n"]]
    for key, direction, first in (("sources", "tx", 1), ("destinations", "rx", 0)):
        for dsp in profile["dsp"]:
            assert dsp["slots_used"] <= len(dsp[direction]) * profile["slots"]
            if not dsp["reset_n"]:
                continue
            for slot_id in range(dsp["slots_used"]):
                lane, slot = divmod(slot_id, profile["slots"])
                channels[key].append(dict(id=dsp["first_id"] + slot_id + first, dsp=dsp["id"], lane=lane,
                                          slot=slot, slot_id=slot_id, dai=dsp[direction][lane][0]))
        if aes50_ports:
            channels[key].extend(dict(id=372 + channel + first, aes50="B", channel=channel + 1)
                                 for channel in range(48))
    lanes = ("G13", "V11", "U10")
    channels["sources"].extend(dict(id=LOCAL_SOURCE + n, local="LOCAL IN", channel=n + 1, lane=lanes[n // 8],
                                    slot=n % 8) for n in range(24))
    dac = ("V10", "V14", "H14", "U11", "G15")
    channels["destinations"].extend(
        dict(id=LOCAL_DESTINATION + n, local="LOCAL OUT" if n < 8 else "AUX OUT",
             channel=n + 1 if n < 8 else n - 1, lane=dac[n // 2], slot=n % 2) for n in range(10))
    manifest["channels"] = channels
    (out / "manifest.unbound.json").write_text(json.dumps(manifest, indent=2) + "\n")


def capabilities(aes50_ports):
    return WING_CAPABILITIES if aes50_ports == 1 else (WING_CAPABILITIES & ~8) | (1 << 31)
