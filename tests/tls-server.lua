-- A TLS node for tls-test.sh. It serves one connection at a time with the certificate and key given as the first
-- two arguments, on a port it writes to the file given as the third. A POST is answered with the number of the
-- connection it arrived on, except a test_silence request, which is never answered. A WebSocket subscription is
-- answered with one header, except at the path /silence, where it is never answered. It serves until it is
-- killed.
local socket = require("socket")
local ssl = require("ssl")
local json = require("dkjson")
local websocket = require("crisium.websocket")

local certificate, key, port_file = table.unpack(arg)
local server = assert(socket.bind("127.0.0.1", 0))
local _, port = server:getsockname()
local file = assert(io.open(port_file .. ".partial", "w"))
file:write(port, "\n")
file:close()
assert(os.rename(port_file .. ".partial", port_file))

local context = assert(ssl.newcontext({ mode = "server", protocol = "any", certificate = certificate, key = key }))

local function receive_headers(connection)
    local headers = {}
    while true do
        local line = assert(connection:receive("*l"))
        if line == "" then
            return headers
        end
        local name, value = line:match("^([^:]+):%s*(.-)%s*$")
        headers[name:lower()] = value
    end
end

-- The payload of a masked client frame.
local function receive_frame(connection)
    local _, second = assert(connection:receive(2)):byte(1, 2)
    local length = second & 0x7f
    assert(length < 126, "the test sends only short frames")
    local mask, payload = assert(connection:receive(4)), assert(connection:receive(length))
    local unmasked = {}
    for i = 1, length do
        unmasked[i] = string.char(payload:byte(i) ~ mask:byte((i - 1) % 4 + 1))
    end
    return table.concat(unmasked)
end

local function send_frame(connection, text)
    assert(#text < 126, "the test sends only short frames")
    assert(connection:send(string.pack(">BB", 0x81, #text) .. text))
end

local function serve_websocket(connection, request_line, headers)
    assert(connection:send(table.concat({
        "HTTP/1.1 101 Switching Protocols",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Accept: " .. websocket.get_accept(headers["sec-websocket-key"]),
        "",
        "",
    }, "\r\n")))
    local request = assert(json.decode(receive_frame(connection)))
    assert(request.method == "eth_subscribe")
    if request_line:match("^GET /silence ") then
        connection:receive("*a")
        return
    end
    send_frame(connection, json.encode({ jsonrpc = "2.0", id = request.id, result = "0x5" }))
    local header = { number = "0x7" }
    local params = { subscription = "0x5", result = header }
    send_frame(connection, json.encode({ jsonrpc = "2.0", method = "eth_subscription", params = params }))
    -- The client reads past the header, so the connection stays open until the client closes it.
    connection:receive("*a")
end

local function serve(connection, number)
    while true do
        local line = connection:receive("*l")
        if not line then
            return
        end
        local headers = receive_headers(connection)
        if line:match("^GET ") then
            return serve_websocket(connection, line, headers)
        end
        local request = assert(json.decode(assert(connection:receive(tonumber(headers["content-length"])))))
        if request.method == "test_silence" then
            -- A request the node never answers keeps the connection open until the client gives up
            connection:receive("*a")
            return
        end
        local body = json.encode({ jsonrpc = "2.0", id = request.id, result = string.format("0x%x", number) })
        assert(connection:send(table.concat({
            "HTTP/1.1 200 OK",
            "Content-Type: application/json",
            "Content-Length: " .. #body,
            "",
            body,
        }, "\r\n")))
    end
end

local number = 0
while true do
    local tcp = assert(server:accept())
    number = number + 1
    local connection = assert(ssl.wrap(tcp, context))
    connection:settimeout(10)
    -- A client that refuses the certificate ends the handshake, and the next client is served.
    if connection:dohandshake() then
        pcall(serve, connection, number)
    end
    connection:close()
end
