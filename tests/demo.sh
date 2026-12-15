#!/bin/bash
# Local-chain harness. Mining policy belongs here, outside the bridge and players.
# With PRT_RPC_URL, it uses that chain. Otherwise it starts Anvil itself. The chain mode only runs
# Anvil, listening on every interface, for a harness outside its container.
set -euo pipefail
umask 022
# Anvil keeps only the newest states, since a full history of every block outgrows memory long before
# a demo ends. Blocks and logs stay available for the whole chain.
run_anvil() {
    anvil --host "$1" --port 8545 --accounts 10 --balance 10000 --hardfork prague --timestamp 1780000000 \
        --prune-history 256 "${@:2}"
}
if [[ ${1:-disputes} == chain ]]; then
    run_anvil 0.0.0.0
    exit
fi
CRISIUM_DIR=$(cd "$(dirname "$0")/.." && pwd)
: "${PRT_DAVE_DIR:=/opt/dave}"
export CRISIUM_DIR PRT_DAVE_DIR
# Lua prefers LUA_PATH_5_4, so the sources and tests join whichever of the two is set.
lua_path="$CRISIUM_DIR/src/?.lua;$CRISIUM_DIR/tests/?.lua"
if [[ -n ${LUA_PATH_5_4:-} ]]; then
    export LUA_PATH_5_4="$lua_path;$LUA_PATH_5_4"
else
    export LUA_PATH="$lua_path;${LUA_PATH:-;}"
fi
lua5.4 "$CRISIUM_DIR/tests/bridge-test.lua"
fixture=${GAME_TEST_DIR:-$CRISIUM_DIR/cache/game-tests}
"${MAKE:-make}" -C "$CRISIUM_DIR" RECIPE_TEST_ENV=yes GAME_TEST_DIR="$fixture" prt-demo-fixture
output_dir=${PRT_OUTPUT_DIR:-$CRISIUM_DIR/cache/prt-chain}
# Each run replaces the previous one, since a run leaves more than a gigabyte of machine stores.
run_dir=$output_dir/run
rm -rf "$run_dir"
mkdir -p "$run_dir"
cd "$run_dir"
echo "PRT chain artifacts: $run_dir"
initial_hash=$(cat "$fixture/initial-hash")
ln -s "$fixture/fixture-template" "$initial_hash"
cp "$fixture/forged-input-2.bin" "$fixture/input-2-notice" .
mkdir wallets
chmod 700 wallets
umask 077
printf '%s\n' 'test test test test test test test test test test test junk' > wallets/mnemonic
printf '%s\n' 'local-prt-demo' > wallets/password
export CAST_UNSAFE_PASSWORD=local-prt-demo
for index in {0..9}; do
    cast wallet import "player-$index" --keystore-dir wallets --mnemonic wallets/mnemonic \
        --mnemonic-index "$index" > /dev/null
done
unset CAST_UNSAFE_PASSWORD
umask 022
if [[ -z ${PRT_RPC_URL:-} ]]; then
    export PRT_RPC_URL=http://127.0.0.1:8545
    run_anvil 127.0.0.1 --silent > anvil.log 2>&1 &
    anvil_pid=$!
    cleanup() { kill "$anvil_pid" 2>/dev/null || true; wait "$anvil_pid" 2>/dev/null || true; }
    trap cleanup EXIT
fi
for _ in {1..100}; do
    if cast block-number --rpc-url "$PRT_RPC_URL" > /dev/null 2>&1; then break; fi
    [[ -z ${anvil_pid:-} ]] || kill -0 "$anvil_pid"
    sleep 0.1
done
cast block-number --rpc-url "$PRT_RPC_URL" > /dev/null
if [[ ${1:-disputes} == transactions ]]; then
    lua5.4 "$CRISIUM_DIR/tests/transactions-test.lua"
elif [[ ${1:-disputes} == proofs ]]; then
    lua5.4 "$CRISIUM_DIR/tests/proof-test.lua" "$initial_hash"
else
    lua5.4 "$CRISIUM_DIR/tests/demo.lua" "$initial_hash" "${1:-disputes}"
fi
