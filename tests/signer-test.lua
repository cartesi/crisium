-- The client side of signer-test.sh. crisium's signer opens the accounts that the mnemonic in the file given as
-- the first argument derives, and the key that fake-kms.lua holds, which cast reaches through AWS_ENDPOINT_URL and
-- which is the mnemonic's second account. Signing checks each signature by recovering its signer.
local signing = require("crisium.signer")

local mnemonic = arg[1]
-- The accounts that the mnemonic of signer-test.sh derives at indices 0 and 1
local FIRST_ACCOUNT = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"
local SECOND_ACCOUNT = "0x70997970c51812dc3a010c7d01b50e0d17dc79c8"

local function transaction(nonce)
    return {
        chain_id = 31337,
        nonce = nonce,
        gas = 21000,
        to = "0x0000000000000000000000000000000000000001",
        data = "0x",
        value = "0",
        max_fee = 2000000000,
        priority_fee = 1000000000,
    }
end

-- The signer opens the account and signs two transactions, since the fake KMS returns the second signature with
-- the high s.
local function check(signer, address)
    assert(signer.address == address, "the signer opened " .. signer.address .. " instead of " .. address)
    for nonce = 0, 1 do
        local raw, hash = signer:sign(transaction(nonce))
        assert(raw:match("^0x02%x+$") and hash:match("^0x%x+$"), "the signer did not sign transaction " .. nonce)
    end
end

check(signing.new({ mnemonic = mnemonic }), FIRST_ACCOUNT)
check(signing.new({ mnemonic = mnemonic, mnemonic_index = 1 }), SECOND_ACCOUNT)
print("crisium signs with an account a mnemonic derives, at the given index or the first.")
check(signing.new({ aws = true }), SECOND_ACCOUNT)
print("crisium signs with a key in AWS KMS, including a signature KMS returns with the high s.")
