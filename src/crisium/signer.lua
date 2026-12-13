-- Signs transactions with cast. The signer owns an exclusive account. Only a player that
-- publishes transactions, the deployment, and the demo load this module.
local json = require("dkjson")
local cartesi = require("cartesi")
local evmu = require("cartesi.evmu")
local command = require("crisium.command")
local rpc_client = require("crisium.rpc")
local eth = require("crisium.ethereum")

local M = {}
local methods = {}

-- A cast command: the subcommand, the account's cast wallet options, then the arguments. The options come before
-- the arguments, since cast send --create takes every argument after the bytecode as a constructor argument.
local function cast_command(subcommand, wallet, arguments)
    local words = { "cast" }
    table.move(subcommand, 1, #subcommand, 2, words)
    table.move(wallet, 1, #wallet, #words + 1, words)
    return table.move(arguments, 1, #arguments, #words + 1, words)
end

-- All fields are explicit: signing must not choose a nonce or estimate fees.
-- cast signs only the transaction's digest, since the calldata of a proof can exceed the size of a
-- command argument.
function methods:sign(transaction)
    local signature = command
        .run(cast_command({ "wallet", "sign" }, self.wallet, {
            "--no-hash",
            cartesi.tohex(eth.transaction_digest(transaction)),
        }))
        :gsub("%s+$", "")
    local raw = eth.signed_transaction(transaction, cartesi.fromhex(signature))
    return raw, self:verify_signed(transaction, raw)
end

function methods:verify_signed(transaction, raw)
    assert(raw:match("^0x02%x+$") and #raw % 2 == 0, "invalid signed EIP-1559 transaction")
    local decoded = rpc_client.decode_json(command.run({ "cast", "decode-transaction" }, raw))
    assert(decoded.signer:lower() == self.address, "transaction used the wrong signer")
    assert(decoded.to:lower() == transaction.to:lower(), "transaction has the wrong destination")
    assert(decoded.input:lower() == transaction.data:lower(), "transaction calldata differs from the prepared action")
    for field, expected in pairs({
        type = 2,
        chainId = transaction.chain_id,
        nonce = transaction.nonce,
        gas = transaction.gas,
        value = transaction.value,
        maxFeePerGas = transaction.max_fee,
        maxPriorityFeePerGas = transaction.priority_fee,
    }) do
        assert(evmu.bint(decoded[field]) == evmu.bint(expected), "signed transaction field mismatch: " .. field)
    end
    assert(#decoded.accessList == 0, "unexpected transaction access list")
    assert(type(decoded.hash) == "string" and #decoded.hash == 66, "invalid signed transaction hash")
    return decoded.hash:lower()
end

-- Sends a deployment or demo transaction directly, outside the player's transaction journal.
function M.send(chain, signer, to, data, value)
    value = value or "0"
    local _, failure = chain:simulate(signer, to, data, value)
    if failure then
        -- Anvil reports EVM reverts with code 3. Provider failures must stop the
        -- run instead of permanently suppressing a potentially legal action.
        assert(failure.code == 3, "transaction preflight RPC failure: " .. json.encode(failure))
        return nil, failure
    end
    local arguments = cast_command({ "send" }, signer.wallet, {
        "--rpc-url",
        chain.url,
        "--json",
        "--value",
        tostring(value),
        to or "--create",
        data,
    })
    local output = command.run(arguments)
    local receipt = rpc_client.decode_json(output)
    assert(tonumber(receipt.status) == 1, "mined transaction reverted: " .. receipt.transactionHash)
    assert(
        type(receipt.transactionHash) == "string" and #receipt.transactionHash == 66,
        "receipt lacks transaction hash"
    )
    local transaction = assert(chain:rpc("eth_getTransactionByHash", { receipt.transactionHash }))
    assert(transaction.from:lower() == signer.address:lower(), "transaction used the wrong signer")
    assert(transaction.input:lower() == data:lower(), "transaction calldata differs from the prepared action")
    assert(
        (not to and transaction.to == json.null) or (to and transaction.to:lower() == to:lower()),
        "transaction has the wrong destination"
    )
    assert(evmu.bint(transaction.value) == evmu.bint(value), "transaction has the wrong value")
    return receipt
end

-- The cast wallet options of an account: a keystore with its password file, a mnemonic file with the index of
-- the account it derives, or a key in AWS KMS, which cast finds from AWS_KMS_KEY_ID and the AWS credentials in
-- its environment.
local function wallet_options(account)
    if account.keystore then
        return { "--keystore", account.keystore, "--password-file", account.password_file }
    elseif account.mnemonic then
        return { "--mnemonic", account.mnemonic, "--mnemonic-index", tostring(account.mnemonic_index or 0) }
    end
    assert(account.aws, "the account has no keystore, mnemonic or AWS key")
    return { "--aws" }
end

-- Opens the signer for an account, given as the fields keystore and password_file, mnemonic and mnemonic_index,
-- or aws.
function M.new(account)
    local wallet = wallet_options(account)
    local address = command.run(cast_command({ "wallet", "address" }, wallet, {})):gsub("%s+$", ""):lower()
    return setmetatable({
        address = address,
        wallet = wallet,
    }, { __index = methods })
end

return M
