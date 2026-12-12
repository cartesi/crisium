-- Fatal errors, after which relaunching crisium cannot help. Each prints its message and ends crisium at once with
-- the exit code that names what the operator must fix. crisium-avert.sh stops on these codes and relaunches crisium
-- on every other. Any other error exits 1.
local M = {}

-- crisium was launched wrong for this deployment: its options, the template, the node's certificate, or a state
-- directory of another chain or signer.
M.EXIT_SETUP_ERROR = 3
-- crisium's own files are damaged, unreadable, or of another format version.
M.EXIT_STATE_ERROR = 4
-- The chain contradicts what crisium recorded, or cannot accept a transaction crisium must send.
M.EXIT_CHAIN_ERROR = 5

local fatal_codes = { [M.EXIT_SETUP_ERROR] = true, [M.EXIT_STATE_ERROR] = true, [M.EXIT_CHAIN_ERROR] = true }

function M.fatal_error(code, message)
    assert(fatal_codes[code], "unknown fatal exit code")
    io.stderr:write("crisium: ", tostring(message), "\n")
    io.stderr:flush()
    os.exit(code, true)
end

-- As assert, the arguments when the condition holds, or a fatal error with the code and the message otherwise.
function M.fatal_assert(code, condition, message, ...)
    assert(fatal_codes[code], "unknown fatal exit code")
    if not condition then
        M.fatal_error(code, message or "assertion failed!")
    end
    return condition, message, ...
end

return M
