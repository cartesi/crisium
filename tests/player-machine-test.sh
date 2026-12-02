#!/bin/bash
# Runs player-test.lua against the machine fixture: the fixture application's template, its three inputs,
# and the mcycle and uarch computation hashes the CLI computes for them.
set -euo pipefail
fixtures=${1:?missing fixtures}
ln -sf "$fixtures"/input-[012].bin .
initial_hash=$(cat "$fixtures/initial-hash")
ln -sfn "$fixtures/fixture-template" "$initial_hash"
cartesi-machine --no-init-splash --remote-address=127.0.0.1:0 --remote-spawn --remote-shutdown \
    --load="$initial_hash" --cmio-advance-state=input_file_index_begin:0,input_file_index_end:3 \
    --mcycle-computation-hash=log2_mcycle_period:10,filename:mch.bin --final-hash > mcycle.log 2>&1
cartesi-machine --no-init-splash --remote-address=127.0.0.1:0 --remote-spawn --remote-shutdown \
    --load="$initial_hash" --cmio-advance-state=input_file_index_begin:0,input_file_index_end:3 \
    --uarch-cycle-computation-hash=log2_mcycle_period:10,mcycle_period_index:0,filename:uch.bin > uarch.log 2>&1
lua5.4 "$(dirname "$0")/player-test.lua" "$initial_hash" input-[012].bin mch.bin uch.bin
