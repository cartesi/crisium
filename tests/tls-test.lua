-- The client side of tls-test.sh, run against tls-server.lua at the port given as the first argument. With
-- "trusted" as the second argument, SSL_CERT_FILE names the CA of the server's certificate, which names
-- localhost only. With "untrusted", it names another CA.
local transport = require("crisium.transport")
local rpc_client = require("crisium.rpc")
local websocket = require("crisium.websocket")

local port, trust = tonumber(arg[1]), arg[2]

-- A request through crisium's client of the node at the URL fails with the message.
local function assert_refused(url, message)
    local chain = rpc_client.new(url)
    local ok, err = pcall(chain.rpc, chain, "eth_chainId")
    assert(not ok and tostring(err):find(message, 1, true), url .. " was not refused: " .. tostring(err))
end

if trust == "untrusted" then
    assert_refused("https://localhost:" .. port, "TLS handshake with localhost failed")
    print("A node whose certificate comes from another CA is refused.")
    return
end
assert(trust == "trusted")

-- A wildcard stands for the leftmost label only.
assert(transport.names_host("Node.Example.com", "node.example.COM"))
assert(transport.names_host("*.example.com", "node.example.com"))
assert(not transport.names_host("*.example.com", "example.com"))
assert(not transport.names_host("*.example.com", "a.node.example.com"))
assert(not transport.names_host("*.com", "example.com"))
assert(not transport.names_host("node*.example.com", "node1.example.com"))

-- Requests share one connection.
local chain = rpc_client.new("https://localhost:" .. port)
local first = assert(chain:rpc("eth_chainId"))
assert(chain:rpc("eth_chainId") == first, "the second request did not reuse the connection")

-- The subscription receives headers over TLS.
local subscription = websocket.new_head_subscription("wss://localhost:" .. port)
assert(assert(subscription:wait(10)).number == "0x7", "the header did not arrive")
subscription.websocket.tcp:close()

-- The certificate names localhost, not its address.
assert_refused("https://127.0.0.1:" .. port, "the certificate of 127.0.0.1 does not name it")
print("crisium reaches a node over TLS whose certificate names its host and comes from a trusted CA.")
