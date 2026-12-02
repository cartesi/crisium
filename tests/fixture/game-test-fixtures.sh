#!/bin/bash
# The machine fixture: a template that boots the fixture application (tests/fixture/app.c) from RAM,
# without Linux, the fixture's inputs, and where the notices of two of them are emitted.
set -euo pipefail
: "${FIXTURE_APP:?}"
# The helpers live beside this script.
fixture_dir=$(cd "$(dirname "$0")" && pwd)
rm -f initial-hash
# remove_stored removes only a stored machine's own files and refuses anything else.
if [ -e fixture-template ]; then
    lua5.4 -e 'require("cartesi").machine:remove_stored("fixture-template")'
fi
# --final-hash builds the hash tree before --store, so loading the template never rebuilds it.
cartesi-machine --no-init-splash --ram-image="$FIXTURE_APP" --ram-length=1Mi --no-bootargs --no-root-flash-drive \
    --assert-rolling-template --final-hash --store=fixture-template > template.log 2>&1
initial_hash=$(lua5.4 -e 'local c = require("cartesi"); local m <close> = c.machine("fixture-template"); io.write(c.tohex(m:get_root_hash()))')
ln -sfn fixture-template "$initial_hash"
encode_input() {
    lua5.4 "$fixture_dir/cartesi-rollup-data.lua" --utf8-payload encode advance <<EOF
{"chain_id":0,"app_contract":"0x0000000000000000000000000000000000000000",
"msg_sender":"$(printf '0x%040d' "$1")","block_number":0,"block_timestamp":0,
"prev_randao":"0x0000000000000000000000000000000000000000000000000000000000000000",
"index":$1,"payload":"$2\n"}
EOF
}
encode_input 0 '6*2^1024 + 3*2^512' > input-0.bin
encode_input 1 'invalid input' > input-1.bin
encode_input 2 '2^2048' > input-2.bin
encode_input 2 '2+2048' > forged-input-2.bin
# The machine after input 0 receives input 2, because the application rejects input 1.
if [ -e fixture-after-input-0 ]; then
    lua5.4 -e 'require("cartesi").machine:remove_stored("fixture-after-input-0")'
fi
cartesi-machine --no-init-splash --load=fixture-template --revert-mode=none \
    --cmio-advance-state=input_file_index_begin:0,input_file_index_end:1 \
    --store=fixture-after-input-0 > after-input-0.log 2>&1
# Writes the moment right after the sd to htif.tohost that emits the notice of an input,
# as its mcycle offset and uarch cycle. The finders report on stderr.
find_notice() {
    local mcycle uarch_cycle
    mcycle=$(lua5.4 "$fixture_dir/find-yield.lua" "$1" "$2" \
        HTIF_YIELD_CMD_AUTOMATIC HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT 2>&1 > /dev/null)
    uarch_cycle=$(lua5.4 "$fixture_dir/find-uarch-tohost-sd.lua" "$1" "$2" "$mcycle" 2>&1 > /dev/null)
    printf '%s %s' "$mcycle" "$uarch_cycle"
}
find_notice fixture-template input-0.bin > input-0-notice
find_notice fixture-after-input-0 input-2.bin > input-2-notice
printf '%s' "$initial_hash" > initial-hash
