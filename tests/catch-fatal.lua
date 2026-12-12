-- Runs a function that must end crisium with a fatal error, and returns the exit code and what the error printed.
-- The exit becomes an error while the function runs, so the test goes on.
return function(f, ...)
    local exit, stderr = os.exit, io.stderr
    local printed = {}
    io.stderr = { -- luacheck: ignore 122
        write = function(self, ...)
            for _, text in ipairs({ ... }) do
                printed[#printed + 1] = tostring(text)
            end
            return self
        end,
        flush = function() end,
    }
    os.exit = function(code) -- luacheck: ignore 122
        error({ fatal_exit_code = code }, 0)
    end
    local ok, err = pcall(f, ...)
    os.exit, io.stderr = exit, stderr -- luacheck: ignore 122
    assert(not ok, "the function did not fail")
    assert(type(err) == "table" and err.fatal_exit_code, "the function failed without a fatal error: " .. tostring(err))
    return err.fatal_exit_code, table.concat(printed)
end
