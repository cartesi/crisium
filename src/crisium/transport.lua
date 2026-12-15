-- Connections to the node, over TLS for https:// and wss:// URLs. TLS verifies the node's certificate against
-- the CA certificates in the file SSL_CERT_FILE names, or else in the system's CA file, and checks that the
-- certificate names the host.
local socket = require("socket")
local url = require("socket.url")
local errors = require("crisium.errors")
local fatal_error = errors.fatal_error
local M = {}

-- How long a request to the node waits for its answer, in seconds, unless its client is given another timeout
M.DEFAULT_TIMEOUT = 60

-- LuaSec, loaded by the first secure endpoint, so crisium runs without it when it needs none.
local ssl

-- Where the systems crisium runs on keep their CA certificates: Debian and Ubuntu, Fedora and RHEL, Alpine and
-- macOS, and MacPorts.
local SYSTEM_CA_FILES = {
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/cert.pem",
    "/opt/local/etc/openssl/cert.pem",
}

-- The subject alternative name extension, which lists the names a certificate holds
local SUBJECT_ALTERNATIVE_NAME = "2.5.29.17"

local function get_ca_file()
    local ca_file = os.getenv("SSL_CERT_FILE")
    if ca_file then
        return ca_file
    end
    for _, path in ipairs(SYSTEM_CA_FILES) do
        local file = io.open(path)
        if file then
            file:close()
            return path
        end
    end
    fatal_error(errors.EXIT_SETUP_ERROR, "no CA certificates found: set SSL_CERT_FILE to a file of them")
end

-- Whether a name from a certificate names the host. A wildcard stands for the whole leftmost label only.
function M.names_host(name, host)
    name, host = name:lower(), host:lower()
    if name == host then
        return true
    end
    local suffix = name:match("^%*(%.[^*]+%.[^*]+)$")
    if not suffix or #host <= #suffix or host:sub(-#suffix) ~= suffix then
        return false
    end
    return not host:sub(1, -#suffix - 1):find(".", 1, true)
end

-- Whether the certificate's subject alternative names name the host. An IP address must appear as one, a host
-- name as a DNS name.
local function certifies_host(certificate, host)
    local names = certificate:extensions()[SUBJECT_ALTERNATIVE_NAME]
    if not names then
        return false
    end
    if host:match("^[%d.]+$") then
        for _, address in ipairs(names.iPAddress or {}) do
            if address == host then
                return true
            end
        end
        return false
    end
    for _, name in ipairs(names.dNSName or {}) do
        if M.names_host(name, host) then
            return true
        end
    end
    return false
end

-- The endpoint of a URL whose scheme is the plain one given, such as http, or its secure form, such as https, or
-- nil if crisium cannot connect to it. The endpoint holds the host, the port, the request target and whether
-- it is secure. The default port is 443 for the secure form and 80 for the plain one. A secure endpoint loads
-- LuaSec.
function M.parse_url(text, plain_scheme)
    local parsed = url.parse(text)
    if
        not parsed
        or (parsed.scheme ~= plain_scheme and parsed.scheme ~= plain_scheme .. "s")
        or not parsed.host
        -- crisium sends no credentials in the URL, and checks no certificate for an IPv6 address
        or parsed.userinfo
        or parsed.host:find(":", 1, true)
        or (parsed.port and not parsed.port:match("^%d*$"))
    then
        return nil
    end
    local secure = parsed.scheme ~= plain_scheme
    if secure then
        ssl = require("ssl")
    end
    local target = parsed.path or "/"
    if parsed.params then
        target = target .. ";" .. parsed.params
    end
    if parsed.query then
        target = target .. "?" .. parsed.query
    end
    return {
        host = parsed.host,
        port = tonumber(parsed.port) or (secure and 443 or 80),
        target = target,
        secure = secure,
    }
end

-- A connection to the endpoint from parse_url, over TLS when it is secure, whose operations wait up to the
-- timeout in seconds, or as long as they take when it is nil.
function M.connect(endpoint, timeout)
    local host = endpoint.host
    local tcp = assert(socket.connect(host, endpoint.port))
    tcp:settimeout(timeout)
    if not endpoint.secure then
        return tcp
    end
    local connection = assert(ssl.wrap(tcp, {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
        verify = { "peer", "fail_if_no_peer_cert" },
        cafile = get_ca_file(),
    }))
    -- The wrapped connection starts without the timeout of the socket it wraps
    connection:settimeout(timeout)
    connection:sni(host)
    -- A certificate crisium does not trust stays untrusted however often it reconnects, unlike a connection
    -- that fails during the handshake.
    local connected, err = connection:dohandshake()
    if not connected then
        connection:close()
        local message = "TLS handshake with " .. host .. " failed: " .. tostring(err)
        if tostring(err):find("certificate verify failed", 1, true) then
            fatal_error(errors.EXIT_SETUP_ERROR, message)
        end
        error(message, 0)
    end
    if not certifies_host(connection:getpeercertificate(), host) then
        connection:close()
        fatal_error(errors.EXIT_SETUP_ERROR, "the certificate of " .. host .. " does not name it")
    end
    return connection
end

-- Whether an error from a connection means that the operation timed out. TLS reports it as wantread or
-- wantwrite.
function M.is_timeout(err)
    return err == "timeout" or err == "wantread" or err == "wantwrite"
end

return M
