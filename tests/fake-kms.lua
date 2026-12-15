-- An AWS KMS for signer-test.sh, which cast reaches through AWS_ENDPOINT_URL. It holds one secp256k1 key, the
-- private key given as the first argument, and answers GetPublicKey and Sign for it on a port it writes to the
-- file given as the second. As a real KMS may, it returns every other signature with the high s, which cast must
-- turn into the low one. It serves one connection at a time until it is killed.
local socket = require("socket")
local json = require("dkjson")
local cartesi = require("cartesi")
local command = require("crisium.command")

local private_key, port_file = table.unpack(arg)
local server = assert(socket.bind("127.0.0.1", 0))
local _, port = server:getsockname()
local file = assert(io.open(port_file .. ".partial", "w"))
file:write(port, "\n")
file:close()
assert(os.rename(port_file .. ".partial", port_file))

-- The order of the secp256k1 group.
local ORDER = cartesi.fromhex("0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141")
-- The DER prefix of a secp256k1 public key in SubjectPublicKeyInfo, before its uncompressed point.
local PUBLIC_KEY_PREFIX = cartesi.fromhex("0x3056301006072a8648ce3d020106052b8104000a034200")

local function cast(arguments)
    return (command.run(arguments):gsub("%s+$", ""))
end

local public_key = cartesi.fromhex(cast({ "cast", "wallet", "public-key", "--private-key", private_key }))
assert(#public_key == 64, "unexpected public key")

-- The 32-byte big-endian ORDER - s.
local function negate(s)
    local bytes, borrow = {}, 0
    for i = 32, 1, -1 do
        local difference = ORDER:byte(i) - s:byte(i) - borrow
        borrow = difference < 0 and 1 or 0
        bytes[i] = string.char(difference % 256)
    end
    return table.concat(bytes)
end

local function der_integer(bytes)
    bytes = bytes:gsub("^%z+", "")
    if bytes == "" or bytes:byte(1) >= 0x80 then
        bytes = "\0" .. bytes
    end
    return "\2" .. string.char(#bytes) .. bytes
end

local signatures = 0
local function sign(digest)
    local signature = cartesi.fromhex(
        cast({ "cast", "wallet", "sign", "--no-hash", "--private-key", private_key, cartesi.tohex(digest) })
    )
    local r, s = signature:sub(1, 32), signature:sub(33, 64)
    signatures = signatures + 1
    if signatures % 2 == 0 then
        s = negate(s)
    end
    local integers = der_integer(r) .. der_integer(s)
    return "\48" .. string.char(#integers) .. integers
end

local function answer(target, request)
    if target == "TrentService.GetPublicKey" then
        return {
            KeyId = request.KeyId,
            PublicKey = cartesi.tobase64(PUBLIC_KEY_PREFIX .. "\4" .. public_key),
            KeySpec = "ECC_SECG_P256K1",
            KeyUsage = "SIGN_VERIFY",
            SigningAlgorithms = { "ECDSA_SHA_256" },
        }
    end
    assert(target == "TrentService.Sign", "unexpected KMS request")
    assert(request.MessageType == "DIGEST" and request.SigningAlgorithm == "ECDSA_SHA_256", "unexpected Sign")
    local digest = cartesi.frombase64(request.Message)
    assert(#digest == 32, "the message is not a digest")
    return {
        KeyId = request.KeyId,
        Signature = cartesi.tobase64(sign(digest)),
        SigningAlgorithm = "ECDSA_SHA_256",
    }
end

local function receive_headers(connection)
    local headers = {}
    while true do
        local line = connection:receive("*l")
        if not line then
            return nil
        elseif line == "" then
            return headers
        end
        local name, value = line:match("^([^:]+):%s*(.-)%s*$")
        if name then
            headers[name:lower()] = value
        end
    end
end

while true do
    local connection = server:accept()
    -- cast keeps the connection open for its next request
    while true do
        local headers = receive_headers(connection)
        if not headers then
            break
        end
        local body = assert(connection:receive(tonumber(headers["content-length"])))
        local text = json.encode(answer(headers["x-amz-target"], assert(json.decode(body))))
        connection:send(
            "HTTP/1.1 200 OK\r\nContent-Type: application/x-amz-json-1.1\r\nContent-Length: "
                .. #text
                .. "\r\n\r\n"
                .. text
        )
    end
    connection:close()
end
