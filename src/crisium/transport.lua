-- Connections to the node, over TLS for https:// and wss:// URLs. TLS verifies the node's certificate against
-- the CA certificates in the file SSL_CERT_FILE names, or else in the system's CA file, and checks that the
-- certificate names the host.
local socket = require("socket")
local ssl = require("ssl")
local M = {}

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
    error("no CA certificates found: set SSL_CERT_FILE to a file of them", 0)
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

-- A connection to host and port, over TLS when secure, whose operations wait up to the timeout in seconds, or
-- as long as they take when it is nil.
function M.connect(host, port, secure, timeout)
    local tcp = assert(socket.connect(host, port))
    tcp:settimeout(timeout)
    if not secure then
        return tcp
    end
    local connection = assert(ssl.wrap(tcp, {
        mode = "client",
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
        verify = { "peer", "fail_if_no_peer_cert" },
        cafile = get_ca_file(),
    }))
    connection:sni(host)
    local connected, err = connection:dohandshake()
    if not connected then
        connection:close()
        error("TLS handshake with " .. host .. " failed: " .. tostring(err), 0)
    end
    if not certifies_host(connection:getpeercertificate(), host) then
        connection:close()
        error("the certificate of " .. host .. " does not name it", 0)
    end
    return connection
end

-- Whether an error from a connection means that the operation timed out. TLS reports it as wantread or
-- wantwrite.
function M.is_timeout(err)
    return err == "timeout" or err == "wantread" or err == "wantwrite"
end

return M
