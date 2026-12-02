-- Ethereum encodings: contract artifacts and their ABI, ABI integers as Lua integers, and the RLP
-- encoding of signed transactions. Dave's contract formats are in bridge.lua.
local cartesi = require("cartesi")
local evmu = require("cartesi.evmu")
local json = require("dkjson")
local fs = require("cartesi.filesystem")
-- The zero bytes32, as the ABI decodes it.
local M = { zero = cartesi.tohex(string.rep("\0", 32)) }

-- An ABI integer as a Lua integer, which bint.tointeger does not range-check.
function M.small(value)
    local n = evmu.bint(value)
    assert(n >= 0 and n < evmu.bint(1) << 63, "coordinate does not fit a Lua integer")
    return evmu.bint.tointeger(n)
end

local function type_spec(parameter, names)
    local result = parameter.type
    if result:sub(1, 5) == "tuple" then
        local components = {}
        for i, component in ipairs(parameter.components) do
            components[i] = type_spec(component, names)
        end
        result = "(" .. table.concat(components, ",") .. ")" .. result:sub(6)
    end
    if names and parameter.name ~= "" then
        result = result .. " " .. parameter.name
    end
    return result
end

function M.artifact(directory, name)
    return assert(json.decode(fs.read_file(directory .. "/" .. name .. ".sol/" .. name .. ".json")))
end

local abi_methods = {}
function M.abi(artifacts)
    local self = setmetatable({ events = {}, functions = {} }, { __index = abi_methods })
    for _, artifact in ipairs(artifacts) do
        for _, entry in ipairs(artifact.abi) do
            if entry.type == "event" or entry.type == "function" then
                local types = {}
                for i, input in ipairs(entry.inputs) do
                    types[i] = type_spec(input, false)
                end
                local signature = entry.name .. "(" .. table.concat(types, ",") .. ")"
                if entry.type == "event" then
                    self.events[cartesi.tohex(cartesi.keccak256(signature))] = entry
                else
                    assert(
                        not self.functions[entry.name] or self.functions[entry.name] == signature,
                        "overloaded function needs an explicit signature: " .. entry.name
                    )
                    self.functions[entry.name] = signature
                end
            end
        end
    end
    return self
end

-- The topics that select an event's logs: its signature hash, then the given values of its first indexed
-- inputs, in order.
function abi_methods:topics(name, ...)
    local values = table.pack(...)
    local signature_topic, entry
    for topic, candidate in pairs(self.events) do
        if candidate.name == name then
            assert(not entry, "overloaded event needs an explicit signature: " .. name)
            signature_topic, entry = topic, candidate
        end
    end
    assert(entry, "unknown event: " .. name)
    local topics = { signature_topic }
    for _, input in ipairs(entry.inputs) do
        if input.indexed and #topics <= values.n then
            topics[#topics + 1] =
                cartesi.tohex(evmu.encode_abi("(" .. type_spec(input, false) .. ")", { values[#topics] }))
        end
    end
    assert(#topics == values.n + 1, "event has fewer indexed inputs than values: " .. name)
    return topics
end

function abi_methods:calldata(name, arguments)
    return evmu.encode_calldata_hex(assert(self.functions[name], name), arguments)
end

function abi_methods:event(log)
    local entry = self.events[log.topics[1]]
    if not entry then
        return nil
    end
    local types = {}
    for _, input in ipairs(entry.inputs) do
        if not input.indexed then
            types[#types + 1] = type_spec(input, true)
        end
    end
    local value = evmu.decode_abi("(" .. table.concat(types, ",") .. ")", cartesi.fromhex(log.data))
    local topic = 2
    for _, input in ipairs(entry.inputs) do
        if input.indexed then
            local decoded = evmu.decode_abi("(" .. type_spec(input, true) .. ")", cartesi.fromhex(log.topics[topic]))
            value[input.name] = decoded[1]
            topic = topic + 1
        end
    end
    value.name, value.address, value.log = entry.name, log.address, log
    return value
end

-- Ethereum's RLP serialization. A string is a byte string and a table is a list of items, so it needs no
-- schema. Callers encode integers with rlp_integer.
local function rlp_length(length, base)
    if length < 56 then
        return string.char(base + length)
    end
    local bytes = string.pack(">I8", length):gsub("^%z+", "")
    return string.char(base + 55 + #bytes) .. bytes
end

local function rlp(item)
    if type(item) == "table" then
        local encoded = {}
        for i, element in ipairs(item) do
            encoded[i] = rlp(element)
        end
        local payload = table.concat(encoded)
        return rlp_length(#payload, 0xc0) .. payload
    end
    if #item == 1 and item:byte() < 0x80 then
        return item
    end
    return rlp_length(#item, 0x80) .. item
end

-- An integer as big-endian bytes without leading zeros, so zero is the empty string.
local function rlp_integer(value)
    return (evmu.bint.tobe(evmu.bint(value)):gsub("^%z+", ""))
end

-- The fields of a type-2 (EIP-1559) transaction, in order.
local function transaction_fields(transaction)
    return {
        rlp_integer(transaction.chain_id),
        rlp_integer(transaction.nonce),
        rlp_integer(transaction.priority_fee),
        rlp_integer(transaction.max_fee),
        rlp_integer(transaction.gas),
        cartesi.fromhex(transaction.to),
        rlp_integer(transaction.value),
        cartesi.fromhex(transaction.data),
        {}, -- no access list
    }
end

-- The hash the signer of a type-2 transaction signs.
function M.transaction_digest(transaction)
    return cartesi.keccak256("\2" .. rlp(transaction_fields(transaction)))
end

-- A signed type-2 transaction in hex, from its 65-byte signature: r, s, and a recovery id of 27 or 28.
function M.signed_transaction(transaction, signature)
    assert(#signature == 65, "invalid transaction signature")
    local recovery = signature:byte(65)
    assert(recovery == 27 or recovery == 28, "invalid signature recovery id")
    local fields = transaction_fields(transaction)
    fields[#fields + 1] = rlp_integer(recovery - 27)
    fields[#fields + 1] = (signature:sub(1, 32):gsub("^%z+", ""))
    fields[#fields + 1] = (signature:sub(33, 64):gsub("^%z+", ""))
    return cartesi.tohex("\2" .. rlp(fields))
end

return M
