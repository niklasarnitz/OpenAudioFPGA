#!/usr/bin/env python3
"""Check the WING sync pin timing against the pinned upstream core.

usage: check_sync_lag.py UPSTREAM.vcd PATCHED.vcd

Both VCDs come from tb_aes50_sync_pins with identical stimulus and hold
/tb_aes50_sync_pins/{clk_rmii,tx,de}. The stock T55 image registers a copy
of each sync DE on the RMII clock and gates D with it, so D is enabled one
50 MHz cycle after DE rises and drops together with DE (stocksim RESULTS.md
row 10). This requires:
- DE identical to upstream at every timestamp;
- patched D = upstream D AND (DE sampled at the latest RMII rising edge)
  at every timestamp;
- at least one instant where that lag holds an upstream D low, so the check
  cannot pass on a trace that never exercises it.
"""
import sys


def load(path):
    """{name: [(time, value)]} for tx, de and clk_rmii; same-time changes collapsed."""
    ids, events, now = {}, {}, 0
    for line in open(path):
        word = line.split()
        if not word:
            continue
        if word[0] == "$var":
            ids[word[3]] = word[4].split("[")[0]
        elif word[0].startswith("#"):
            now = int(word[0][1:])
        elif word[0][0] == "b" and len(word) == 2 and word[1] in ids:
            events.setdefault(ids[word[1]], []).append((now, word[0][1:]))
        elif word[0][0] in "01UXZ" and len(word) == 1 and word[0][1:] in ids:
            events.setdefault(ids[word[0][1:]], []).append((now, word[0][0]))
    for name in ("tx", "de", "clk_rmii"):
        assert name in events, f"{path}: no {name}"
    return {name: dict(seq) for name, seq in events.items()}


def at(changes, times):
    """Value at each time (last change at or before it)."""
    value, out = None, {}
    for t in times:
        value = changes.get(t, value)
        out[t] = value
    return out


def main():
    up, patched = load(sys.argv[1]), load(sys.argv[2])
    times = sorted({t for trace in (up, patched) for seq in trace.values() for t in seq})
    up_tx, up_de = at(up["tx"], times), at(up["de"], times)
    tx, de, clk = at(patched["tx"], times), at(patched["de"], times), at(patched["clk_rmii"], times)
    errors, lagged = [], 0
    de_q, previous = "00", None
    for t in times:
        if previous is not None and clk[previous] != "1" and clk[t] == "1":
            de_q = de[previous]  # DE as it was just before this RMII rising edge
        if de[t] != up_de[t]:
            errors.append(f"{t / 1e6:.3f} ns: DE {de[t]}, upstream {up_de[t]}")
        want = "".join("1" if u == "1" and q == "1" else "0" for u, q in zip(up_tx[t], de_q))
        if tx[t] != want:
            errors.append(f"{t / 1e6:.3f} ns: D {tx[t]}, stock timing wants {want} (upstream {up_tx[t]}, DE "
                          f"{de[t]}, DE one clock earlier {de_q})")
        lagged += any(u == "1" and q != "1" for u, q in zip(up_tx[t], de_q))
        previous = t
    if not lagged:
        errors.append("the trace never has an upstream D during the first cycle after DE rose")
    for error in errors[:20]:
        print("FAIL", error)
    if errors:
        sys.exit(1)
    print(f"PASS DE equals upstream; D starts one RMII clock after DE ({lagged} lagged instants)")


if __name__ == "__main__":
    main()
