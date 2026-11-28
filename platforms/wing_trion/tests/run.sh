#!/usr/bin/env bash
set -euo pipefail

test_dir=$(cd "$(dirname "$0")" && pwd)
stage=$(cd "${1:?Pass a WING project directory from generate.py}" && pwd)
fabric_id=${2:+$(cd "$2" && pwd)}  # Optional fabric-ID stage from generate_id.py.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
sources=()
while IFS= read -r source; do
    if [[ $source == *.vhd ]]; then sources+=("$stage/$source"); fi
done < "$stage/sources.txt"
ghdl -a --std=08 -frelaxed "${sources[@]}" "$test_dir"/soc_stub.vhd "$test_dir"/tb_*.vhd
for bench in tb_dsp_spi tb_routing_wb tb_sport_frame tb_wing_pads tb_wing_clocks; do
    ghdl --elab-run --std=08 -frelaxed "$bench" --assert-level=error --ieee-asserts=disable
done
# Local converters and SS3 against vectors from the stock model (adda-stock.txt, ss3-stock.txt).
ghdl --elab-run --std=08 -frelaxed tb_wing_adda -gG_TABLE="$test_dir/adda-stock.txt" \
    --assert-level=error --ieee-asserts=disable
ghdl --elab-run --std=08 -frelaxed tb_wing_ss3 -gG_TABLE="$test_dir/ss3-stock.txt" \
    --assert-level=error --ieee-asserts=disable
# Every pad against the stock image; idle levels from tb_wing_pads before its first CSR write.
printf '$ version 1.1\n/tb_wing_pads/idle_done\n/tb_wing_pads/dut/*\n' > pads.opt
ghdl --elab-run --std=08 -frelaxed tb_wing_pads --assert-level=error --ieee-asserts=disable \
    --read-wave-opt=pads.opt --vcd=pads.vcd > /dev/null
python3 "$test_dir/check_stock_pads.py" "$stage" pads.vcd
if [[ -n $fabric_id ]]; then
    python3 "$test_dir/check_stock_pads.py" "$fabric_id"
    python3 -B "$test_dir/../fabric_id/verify_fit.py" --pad-policy "$fabric_id"
fi
cat > reset.opt <<'EOF'
$ version 1.1
/tb_aes50_b_cdc/reset_check
/tb_aes50_b_cdc/dut/core_rst
/tb_aes50_b_cdc/dut/audio_rst
/tb_aes50_b_cdc/dut/bclk_rst
EOF
for phase in 3 11 17; do
    ghdl --elab-run --std=08 -frelaxed tb_aes50_b_cdc -gG_RMII_PHASE_NS="$phase" \
        --assert-level=error --ieee-asserts=disable --read-wave-opt=reset.opt --vcd=reset.vcd
    python3 "$test_dir/check_reset.py" reset.vcd
done

# Compare the pins with the pinned, unpatched core under the same stimulus:
# DE identical, D one RMII clock after DE as stock (check_sync_lag.py). Use a
# separate work directory for the upstream entities.
upstream="$test_dir/../../../rtl/aes50/rtl"
aes_sources=()
for source in "${sources[@]}"; do
    if [[ ${source##*/} == aes50_*.vhd ]]; then aes_sources+=("$upstream/${source##*/}"); fi
done
mkdir upstream
ghdl -a --std=08 -frelaxed --workdir=upstream "${aes_sources[@]}" "$test_dir/tb_aes50_sync_pins.vhd"
cat > sync-pins.opt <<'EOF'
$ version 1.1
/tb_aes50_sync_pins/clk_rmii
/tb_aes50_sync_pins/tx
/tb_aes50_sync_pins/de
EOF
for slave in false true; do
    for workdir in . upstream; do
        lag=$([[ $workdir == . ]] && echo true || echo false)
        ghdl --elab-run --std=08 -frelaxed --workdir="$workdir" tb_aes50_sync_pins -gG_SLAVE="$slave" \
            -gG_D_LAG="$lag" --assert-level=error --ieee-asserts=disable --read-wave-opt=sync-pins.opt \
            --vcd="$workdir/pins.vcd"
    done
    python3 "$test_dir/check_sync_lag.py" upstream/pins.vcd pins.vcd
    echo "PASS sync pins: stock D lag, DE as upstream (slave=$slave)"
done
