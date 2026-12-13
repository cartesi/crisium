#!/bin/bash
# Checks crisium's signers other than a keystore, which the transaction tests and the demo use. A mnemonic file
# holds Anvil's mnemonic, and fake-kms.lua holds the private key of its second account, as an AWS KMS key that cast
# reaches through AWS_ENDPOINT_URL.
set -euo pipefail

directory=$(mktemp -d)
trap 'kill "${server:-}" 2>/dev/null || true; rm -rf "$directory"' EXIT

printf '%s\n' 'test test test test test test test test test test test junk' > "$directory/mnemonic"
key=$(cast wallet private-key --mnemonic "$directory/mnemonic" --mnemonic-index 1)

lua5.4 tests/fake-kms.lua "$key" "$directory/port" < /dev/null &
server=$!
for _ in $(seq 100); do
    [ -e "$directory/port" ] && break
    sleep 0.1
done

# cast takes the key id, the region and the credentials from the environment, and the fake KMS checks none of
# them.
AWS_ENDPOINT_URL="http://127.0.0.1:$(cat "$directory/port")" \
    AWS_KMS_KEY_ID=test-key \
    AWS_REGION=us-east-1 \
    AWS_ACCESS_KEY_ID=test \
    AWS_SECRET_ACCESS_KEY=test \
    AWS_EC2_METADATA_DISABLED=true \
    lua5.4 tests/signer-test.lua "$directory/mnemonic"
