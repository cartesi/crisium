#!/bin/bash
# Checks a release tarball, given as the first argument, in a container it may change. The tarball is
# extracted at the root, every Lua module it installs must load, the crisium command must print the
# version given as the second argument and its help, and it must reach its first RPC call, which needs
# the installed ABIs of Dave's contracts.
set -euo pipefail

tar -xzf "$1" -C /
unset LUA_PATH LUA_PATH_5_4

if [ "$(crisium --version | sed -n 1p)" != "crisium $2" ]; then
    echo "crisium --version does not print version $2" >&2
    exit 1
fi
crisium --help > /dev/null

cd /usr/share/lua/5.4
for file in $(find crisium -name '*.lua' | sort); do
    module=${file%.lua}
    lua5.4 -e "require('${module//\//.}')"
done

# No chain listens, so the first RPC call fails after crisium has loaded the ABIs.
output=$(crisium \
    --rpc=http://127.0.0.1:1 \
    --application=0x0000000000000000000000000000000000000000 \
    --state=/tmp/state \
    --checkpoints=/tmp/checkpoints 2>&1 || true)
if ! grep -q "connection refused" <<<"$output"; then
    echo "$output" >&2
    exit 1
fi
echo "The release tarball installs every module and the ABIs crisium reads."
