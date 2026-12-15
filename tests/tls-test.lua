-- The client side of tls-test.sh, run against tls-server.lua at the port given as the first argument. With
-- "trusted" as the second argument, SSL_CERT_FILE names the CA of the server's certificate, which names
-- localhost only. With "untrusted", it names another CA.
local socket = require("socket")
local transport = require("crisium.transport")
local rpc_client = require("crisium.rpc")
local websocket = require("crisium.websocket")
local errors = require("crisium.errors")
local catch_fatal = require("catch-fatal")

local port, trust = tonumber(arg[1]), arg[2]

-- A request through crisium's client of the node at the URL ends crisium with a setup error and the
-- message, since reconnecting cannot make crisium trust the certificate.
local function assert_refused(url, message)
    local chain = rpc_client.new(url)
    local code, printed = catch_fatal(chain.rpc, chain, "eth_chainId")
    assert(code == errors.EXIT_SETUP_ERROR and printed:find(message, 1, true), url .. " was not refused: " .. printed)
end

if trust == "untrusted" then
    assert_refused("https://localhost:" .. port, "TLS handshake with localhost failed")
    print("A node whose certificate comes from another CA is refused.")
    return
end
assert(trust == "trusted")

-- A URL gives an endpoint, with the default port of its scheme, and a request target that keeps the query, which
-- may carry an API key. Only a secure endpoint loads LuaSec.
local function assert_parsed(url, scheme, host, url_port, target, secure)
    local endpoint = assert(transport.parse_url(url, scheme), url .. " was not parsed")
    assert(endpoint.host == host and endpoint.port == url_port, url .. " gave the wrong host or port")
    assert(endpoint.target == target and endpoint.secure == secure, url .. " gave the wrong target or security")
end
assert_parsed("http://node.example.com", "http", "node.example.com", 80, "/", false)
assert_parsed("ws://127.0.0.1:8546/rpc?key=secret", "ws", "127.0.0.1", 8546, "/rpc?key=secret", false)
assert(not package.loaded.ssl, "a URL without TLS loaded LuaSec")
assert_parsed("https://node.example.com/v2/secret", "http", "node.example.com", 443, "/v2/secret", true)
assert(package.loaded.ssl, "a URL with TLS did not load LuaSec")
assert_parsed("wss://node.example.com:8443", "ws", "node.example.com", 8443, "/", true)
for _, url in ipairs({
    "ws://node.example.com",
    "ftp://node.example.com",
    "https://user:secret@node.example.com/",
    "http://[::1]:8545/",
    "http://node.example.com:port/",
    "http:///path",
    "node.example.com:8545",
}) do
    assert(not transport.parse_url(url, "http"), url .. " was parsed for http")
end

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

-- A node that stops answering fails a request or a subscription after the timeout of the client, during the
-- TLS handshake and after it. Each client here waits up to 1 second.
local function assert_times_out(message, f, ...)
    local start = socket.gettime()
    local ok, err = pcall(f, ...)
    assert(not ok and tostring(err):find(message, 1, true), "the client did not time out: " .. tostring(err))
    assert(socket.gettime() - start < 5, "the client waited past its timeout")
end
local function request(url, method)
    local client = rpc_client.new(url, 1)
    return client:rpc(method)
end
local function subscribe(url)
    return websocket.new_head_subscription(url, 1)
end
local silent_server = assert(socket.bind("127.0.0.1", 0))
local silent_url = "localhost:" .. select(2, silent_server:getsockname())
-- The connection waits in the listen queue, so no one answers the handshake or the opening of the WebSocket
assert_times_out("TLS handshake with localhost", request, "https://" .. silent_url, "eth_chainId")
assert_times_out("TLS handshake with localhost", subscribe, "wss://" .. silent_url)
assert_times_out("timeout", subscribe, "ws://" .. silent_url)
silent_server:close()
assert_times_out("RPC HTTP failure", request, "https://localhost:" .. port, "test_silence")
assert_times_out("the node did not answer the subscription", subscribe, "wss://localhost:" .. port .. "/silence")
print("crisium reaches a node over TLS whose certificate names its host and comes from a trusted CA.")
