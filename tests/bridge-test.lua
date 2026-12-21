local cartesi = require("cartesi")
local eth = require("crisium.ethereum")
local evmu = require("cartesi.evmu")
local command = require("crisium.command")
local rpc_client = require("crisium.rpc")
local bridge = require("crisium.bridge")
local prt = require("crisium.player")
local errors = require("crisium.errors")
local catch_fatal = require("catch-fatal")
local geometry = prt.new_geometry(10)
-- Budgets long enough that no test interaction falls behind, unless the test means it to.
local budgets = { [0] = { commitment = 1000, response = 100 }, [1] = { commitment = 1000, response = 100 } }
local hash = "0x" .. string.rep("ab", 32)

-- A coordinate splits into input, period and offset, and one past the epoch's range is rejected.
local input, period, offset =
    bridge.coordinates((evmu.bint(7) << 68) + (evmu.bint(12345) << geometry.uarch_height) + 54321, geometry)
assert(input == 7 and period == 12345 and offset == 54321)
assert(not pcall(bridge.coordinates, evmu.bint(1) << 92, geometry))

-- crisium refuses a tournament factory whose uarch level strides more than one uarch cycle, since its
-- claims would not match the factory's.
local function factory_chain(levels)
    local abi = {
        calldata = function(_, name, arguments)
            return name .. ":" .. tostring(arguments[1])
        end,
    }
    local chain = {
        call = function(_, address, data)
            assert(address == "factory")
            if data == "tournamentLevelCount:nil" then
                return cartesi.tohex(evmu.encode_abi("(uint64)", { #levels + 1 }))
            end
            local level = levels[assert(tonumber(data:match("^tournamentParameters:(%d+)$")))]
            return cartesi.tohex(evmu.encode_abi("(uint64,uint64,uint64,uint64,uint64,uint64)", {
                #levels + 1,
                level.log2step,
                level.height,
                0,
                0,
                0,
            }))
        end,
    }
    return chain, abi
end
do
    local chain, abi = factory_chain({
        [0] = { log2step = geometry.uarch_height, height = geometry.mcycle_height },
        { log2step = 1, height = geometry.uarch_height },
    })
    assert(
        catch_fatal(bridge.read_geometry, chain, abi, "factory") == errors.EXIT_SETUP_ERROR,
        "a uarch level with a stride was accepted"
    )
end
-- An mcycle bundle holds periods of a single input, so a period too long for one bundle per input is refused.
do
    local log2_period = cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - prt.LOG2_BUNDLE_MCYCLE_COUNT
    assert(prt.new_geometry(log2_period).periods_per_input == 1 << prt.LOG2_BUNDLE_MCYCLE_COUNT)
    assert(not pcall(prt.new_geometry, log2_period + 1), "a period longer than an input's bundle was accepted")
end

-- The log history fetches only the blocks it has not seen. After a reorg it drops the logs past
-- the newest block still canonical and fetches again from there.
do
    local log_history = require("crisium.log-history")
    local canonical, stream, fetches = {}, {}, {}
    local function add(number, block_hash)
        stream[#stream + 1] = {
            address = "a",
            blockNumber = string.format("0x%x", number),
            blockHash = block_hash,
            logIndex = "0x0",
            removed = false,
        }
        canonical[number] = block_hash
    end
    local chain = {
        is_canonical = function(_, number, block_hash)
            return canonical[number] == block_hash
        end,
        logs = function(_, _, last_block, first_block)
            fetches[#fetches + 1] = first_block .. "-" .. last_block
            local result = {}
            for _, item in ipairs(stream) do
                local number = tonumber(item.blockNumber)
                if number >= first_block and number <= last_block and canonical[number] == item.blockHash then
                    result[#result + 1] = item
                end
            end
            return result
        end,
    }
    local history = log_history.new(chain)
    add(1, "a1")
    canonical[5] = "h5"
    history:observe(5, "h5")
    assert(#history:get_logs("a") == 1)
    add(7, "a7")
    canonical[9] = "h9"
    history:observe(9, "h9")
    assert(#history:get_logs("a") == 2)
    -- The reorg replaces block 7 and the head, keeping block 1.
    canonical[7], canonical[9] = nil, "r9"
    add(8, "r8")
    history:observe(9, "r9")
    local logs = history:get_logs("a")
    assert(#logs == 2 and logs[1].blockHash == "a1" and logs[2].blockHash == "r8", "the reorg kept a replaced log")
    assert(table.concat(fetches, ",") == "0-5,6-9,2-9", "the history fetched blocks it had already seen")
    -- A leading zero would break the ordering of positions as strings.
    stream[#stream + 1] = { address = "a", blockNumber = "0x0a", blockHash = "a10", logIndex = "0x0", removed = false }
    canonical[10] = "a10"
    history:observe(10, "a10")
    assert(not pcall(history.get_logs, history, "a"), "a non-canonical log position was accepted")
end

-- The history checks each log once, as it arrives. A log the node marks removed in an incremental fetch
-- makes the history forget everything, so the next observation fetches every block again. A log of
-- another address or past the observation head is rejected.
do
    local log_history = require("crisium.log-history")
    local stream, fetches = {}, {}
    local function add(number, fields)
        local item = { address = "a", blockNumber = string.format("0x%x", number), blockHash = "b" .. number }
        item.logIndex, item.removed = "0x0", false
        for name, value in pairs(fields or {}) do
            item[name] = value
        end
        stream[#stream + 1] = item
    end
    local chain = {
        -- Every block stays canonical, so only removed logs make the history start over
        is_canonical = function()
            return true
        end,
        logs = function(_, _, last_block, first_block)
            fetches[#fetches + 1] = first_block .. "-" .. last_block
            local result = {}
            for _, item in ipairs(stream) do
                local number = tonumber(item.blockNumber)
                if number >= first_block and number <= last_block then
                    result[#result + 1] = item
                end
            end
            return result
        end,
    }
    local history = log_history.new(chain)
    add(1)
    history:observe(5, "h5")
    assert(#history:get_logs("a") == 1)
    add(7, { removed = true })
    history:observe(9, "h9")
    assert(history:get_logs("a") == nil, "a log removed in an incremental fetch was accepted")
    assert(history.head == nil and next(history.logs) == nil, "the history kept logs after a removed log")
    stream[2].removed = false
    history:observe(9, "h9")
    assert(#history:get_logs("a") == 2, "the history did not fetch again after a removed log")
    assert(table.concat(fetches, ",") == "0-5,6-9,0-9", "the history did not start over after a removed log")
    add(11, { address = "b" })
    history:observe(12, "h12")
    assert(not pcall(history.get_logs, history, "a"), "a log of another address was accepted")
    -- A misbehaving node can return a log outside the requested blocks
    history:reset()
    stream[3] = nil
    add(20)
    history:observe(12, "h12")
    chain.logs = function()
        return { stream[3] }
    end
    assert(not pcall(history.get_logs, history, "a"), "a log past the observation head was accepted")
end

-- Given the head's parent hash, the history keeps its logs without reading the chain when the
-- previous head is the head or its parent. A reorg after that is caught when the logs are merged,
-- which forgets everything. Any other previous head is checked against the chain.
do
    local log_history = require("crisium.log-history")
    local canonical, stream, checks = {}, {}, 0
    local function add(number, block_hash)
        stream[#stream + 1] = {
            address = "a",
            blockNumber = string.format("0x%x", number),
            blockHash = block_hash,
            logIndex = "0x0",
            removed = false,
        }
        canonical[number] = block_hash
    end
    local chain = {
        is_canonical = function(_, number, block_hash)
            checks = checks + 1
            return canonical[number] == block_hash
        end,
        logs = function(_, _, last_block, first_block)
            local result = {}
            for _, item in ipairs(stream) do
                local number = tonumber(item.blockNumber)
                if number >= first_block and number <= last_block and canonical[number] == item.blockHash then
                    result[#result + 1] = item
                end
            end
            return result
        end,
    }
    local history = log_history.new(chain)
    add(1, "a1")
    canonical[4], canonical[5] = "h4", "h5"
    history:observe(5, "h5", "h4")
    assert(#history:merge(history:get_logs("a")) == 1)
    checks = 0
    history:observe(5, "h5", "h4")
    add(6, "a6")
    history:observe(6, "a6", "h5")
    assert(checks == 0, "the history read a previous head the head descends from")
    assert(#history:merge(history:get_logs("a")) == 2 and checks == 1)
    -- The parent does not match, so the previous head is checked, and it is no longer canonical.
    canonical[6] = nil
    add(6, "r6")
    canonical[7] = "h7"
    checks = 0
    history:observe(7, "h7", "x6")
    local logs = history:merge(history:get_logs("a"))
    assert(#logs == 2 and logs[2].blockHash == "r6", "the reorg kept a replaced log")
    assert(checks > 1, "the history skipped the check of a previous head of another branch")
    -- The head follows the previous head, but a reorg replaces both before the logs are merged.
    canonical[8] = "h8"
    history:observe(8, "h8", "h7")
    canonical[7], canonical[8] = "s7", "s8"
    assert(history:merge(history:get_logs("a")) == nil, "a reorg after the observation went unnoticed")
    assert(history.head == nil, "the history kept logs after a reorg")
end

-- The log history halves its page when a request fails and doubles it after one succeeds. A
-- failure on a single block is raised, keeping the pages fetched before it.
do
    local log_history = require("crisium.log-history")
    local limit, broken, fetches = 4, nil, {}
    local chain = {
        logs = function(_, _, last_block, first_block)
            fetches[#fetches + 1] = first_block .. "-" .. last_block
            assert(last_block - first_block < limit, "range too large")
            assert(not broken or broken < first_block or broken > last_block, "block unavailable")
            return {
                {
                    address = "a",
                    blockNumber = string.format("0x%x", last_block),
                    blockHash = "b",
                    logIndex = "0x0",
                    removed = false,
                },
            }
        end,
    }
    local history = log_history.new(chain)
    history:observe(9, "h9")
    assert(#history:get_logs("a") == 3)
    assert(table.concat(fetches, ",") == "0-9,0-4,0-1,2-5,6-9", "the page did not adapt to the provider")
    history, fetches, broken = log_history.new(chain), {}, 3
    history:observe(9, "h9")
    local ok, err = pcall(history.get_logs, history, "a")
    assert(not ok and err:find("block unavailable", 1, true), "a failure on a single block was not raised")
    assert(table.concat(fetches, ",") == "0-9,0-4,0-1,2-5,2-3,2-2,3-4,3-3", "the page did not shrink to the failure")
    fetches, broken = {}, nil
    assert(#history:get_logs("a") == 4)
    assert(table.concat(fetches, ",") == "3-9,3-5,6-9", "the history fetched again the pages it had kept")
end

-- The WebSocket client, which learns of new blocks from the node's head subscription.
do
    local websocket = require("crisium.websocket")

    -- Frames cross every length encoding in both directions. A fragmented message is reassembled
    -- around a ping, which is answered. A message that never starts times out, and one that has not
    -- completed is kept until its last byte arrives.
    local incoming, sent = {}, {}
    local position = 1
    -- Like luasocket, a short read times out with what arrived, and a prefix counts toward the size.
    local fake = {
        settimeout = function() end,
        send = function(_, data)
            sent[#sent + 1] = data
            return #data
        end,
        receive = function(_, count, prefix)
            prefix = prefix or ""
            local available = table.concat(incoming):sub(position, position + count - #prefix - 1)
            position = position + #available
            if #prefix + #available < count then
                return nil, "timeout", prefix .. available
            end
            return prefix .. available
        end,
    }
    local function server_frame(first, payload)
        local length = #payload
        local header = length < 126 and string.pack(">BB", first, length)
            or length < 65536 and string.pack(">BBI2", first, 126, length)
            or string.pack(">BBI8", first, 127, length)
        return header .. payload
    end
    -- The payload of a client frame, which must be masked.
    local function unmask(frame)
        local first, second = frame:byte(1, 2)
        assert(second & 0x80 ~= 0, "a client frame was not masked")
        local length, mask_at = second & 0x7f, 3
        if length == 126 then
            length, mask_at = string.unpack(">I2", frame, 3)
        elseif length == 127 then
            length, mask_at = string.unpack(">I8", frame, 3)
        end
        local mask, payload = frame:sub(mask_at, mask_at + 3), {}
        for i = 1, length do
            payload[i] = string.char(frame:byte(mask_at + 3 + i) ~ mask:byte((i - 1) % 4 + 1))
        end
        assert(#frame == mask_at + 3 + length, "a client frame has trailing bytes")
        return first, table.concat(payload)
    end
    local client = websocket.new(fake)
    for _, length in ipairs({ 125, 126, 65535, 65536 }) do
        local text = string.rep("x", length)
        incoming[#incoming + 1] = server_frame(0x81, text)
        assert(client:receive(nil) == text, "a " .. length .. "-byte message was not received")
        client:send(text)
        local first, payload = unmask(sent[#sent])
        assert(first == 0x81 and payload == text, "a " .. length .. "-byte message was not sent")
    end
    incoming[#incoming + 1] = server_frame(0x01, "frag")
    incoming[#incoming + 1] = server_frame(0x89, "ping")
    incoming[#incoming + 1] = server_frame(0x80, "mented")
    assert(client:receive(nil) == "fragmented", "fragments were not reassembled around a ping")
    local first, payload = unmask(sent[#sent])
    assert(first == 0x8a and payload == "ping", "a ping was not answered with its pong")
    assert(client:receive(0) == nil, "a message that never started did not time out")
    local trickle = server_frame(0x01, "frag") .. server_frame(0x89, "ping") .. server_frame(0x80, string.rep("y", 200))
    for i = 1, #trickle - 1 do
        incoming[#incoming + 1] = trickle:sub(i, i)
        assert(client:receive(0) == nil, "a message completed before its last byte arrived")
    end
    incoming[#incoming + 1] = trickle:sub(-1)
    assert(client:receive(0) == "frag" .. string.rep("y", 200), "a message that arrived across calls was lost")
    first, payload = unmask(sent[#sent])
    assert(first == 0x8a and payload == "ping", "a ping that arrived across calls was not answered")
end

-- An RPC exchange reads a body given by length or in chunks, fails on a connection the node closed
-- before answering, and notices when the node will close it after answering.
do
    local function fake(response)
        local position = 1
        return {
            send = function(_, data)
                return #data
            end,
            receive = function(_, pattern)
                if position > #response then
                    return nil, "closed"
                end
                if pattern == "*l" then
                    local line_end = response:find("\r\n", position, true)
                    local line = response:sub(position, line_end - 1)
                    position = line_end + 2
                    return line
                end
                local data = response:sub(position, position + pattern - 1)
                position = position + pattern
                return data
            end,
        }
    end
    local status, data, closing =
        rpc_client.exchange(fake('HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{"a":1}'), "node", "/", "{}")
    assert(status == 200 and data == '{"a":1}' and not closing, "a body given by length was misread")
    status, data = rpc_client.exchange(
        fake('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\n{"a\r\n4\r\n":1}\r\n0\r\n\r\n'),
        "node",
        "/",
        "{}"
    )
    assert(status == 200 and data == '{"a":1}', "a chunked body was misread")
    assert(
        not pcall(rpc_client.exchange, fake(""), "node", "/", "{}"),
        "a connection closed before answering succeeded"
    )
    status, data, closing = rpc_client.exchange(
        fake("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}"),
        "node",
        "/",
        "{}"
    )
    assert(status == 200 and data == "{}" and closing, "a closing connection was not noticed")
end

-- A node can answer a tag with a block past the tip it answered first, when its provider spreads the requests
-- over nodes that lag one another. Such a head is not given, and the next read gives it once the answers agree.
do
    local chain = rpc_client.new("http://unused")
    local blocks = {
        latest = { number = "0x64", hash = "0xaa", parentHash = "0xa9" },
        finalized = { number = "0x65", hash = "0xbb", parentHash = "0xba" },
    }
    function chain.rpc(_, method, params)
        assert(method == "eth_getBlockByNumber")
        return blocks[params[1]]
    end
    assert(chain:head("finalized") == nil, "a head past the tip was given")
    blocks.latest = { number = "0x66", hash = "0xcc", parentHash = "0xbb" }
    local head, head_hash, tip, tip_hash, parent_hash = chain:head("finalized")
    assert(
        head == 0x65 and head_hash == "0xbb" and tip == 0x66 and tip_hash == "0xcc" and parent_hash == "0xba",
        "a head behind the tip was not given"
    )
end

-- Shell arguments are data even when they contain substitutions or quotes.
local argument = "dollar $HOME ; quote ' and $(exit 42)"
assert(command.run({ "sh", "-c", 'printf "%s" "$1"', "--", argument }) == argument)
assert(not pcall(command.run, { "sh", "-c", "exit 23" }))

-- Exercise Crisium's entry point with private arguments. Missing required options stop it before
-- initialization, so these checks need neither a running chain nor player files.
do
    local path = assert(package.searchpath("crisium", package.path))
    -- crisium fails with the message, given the arguments and the environment variables, which replace those
    -- of the process that they name. With an exit code, the failure is a fatal error that exits with it, and
    -- without one an error that exits 1.
    local function fails(arguments, message, code, variables)
        local environment = setmetatable({ arg = arguments }, { __index = _G })
        if variables then
            environment.os = setmetatable({
                getenv = function(name)
                    if variables[name] ~= nil then
                        return variables[name]
                    end
                    return os.getenv(name)
                end,
            }, { __index = os })
        end
        local chunk = assert(loadfile(path, "t", environment))
        local text
        if code then
            local exit_code
            exit_code, text = catch_fatal(chunk)
            assert(exit_code == code, "exit code " .. exit_code .. " instead of " .. code .. ": " .. text)
        else
            local ok, err = pcall(chunk)
            assert(not ok, "crisium did not fail")
            text = tostring(err)
        end
        assert(text:find(message, 1, true), text)
        return text
    end
    -- --version-json reports the version make writes, and --help describes every option crisium accepts.
    local version = require("crisium.version")
    local reported = assert(require("dkjson").decode(command.run({ "lua5.4", path, "--version-json" })))
    for _, field in ipairs({ "version", "version_major", "version_minor", "version_patch", "version_label" }) do
        assert(reported[field] == version[field:upper()], "--version-json reports a wrong " .. field)
    end
    assert(command.run({ "lua5.4", path, "--version" }):find("crisium " .. version.VERSION .. "\n", 1, true))
    local help = command.run({ "lua5.4", path, "--help" })
    local source = assert(io.open(path)):read("a")
    local described = 0
    for option in source:gmatch('\n        "(%-%-[%w-]+)=?",\n') do
        assert(help:find("\n  " .. option:gsub("%-", "%%-") .. "[=\n]"), "--help does not describe " .. option)
        described = described + 1
    end
    assert(described >= 28, "the options were not found in crisium.lua")
    local EXIT_SETUP_ERROR = errors.EXIT_SETUP_ERROR
    fails({ "--anomaly-hanlder=alerts" }, "unrecognized option --anomaly-hanlder=alerts", EXIT_SETUP_ERROR)
    fails({ "--keep-epoch=2" }, "unrecognized option --keep-epoch=2", EXIT_SETUP_ERROR)
    fails({ "--anomaly-handler-extra=alerts" }, "unrecognized option --anomaly-handler-extra=alerts", EXIT_SETUP_ERROR)
    fails({ "--anomaly-handler=" }, "missing value for option --anomaly-handler", EXIT_SETUP_ERROR)
    fails({ "--anomaly-handler" }, "unrecognized option --anomaly-handler", EXIT_SETUP_ERROR)
    fails({ "--output-handler=" }, "missing value for option --output-handler", EXIT_SETUP_ERROR)
    fails({ "--rpc=" }, "missing value for option --rpc", EXIT_SETUP_ERROR)
    fails({ "positional" }, "unrecognized option positional", EXIT_SETUP_ERROR)
    fails({ "--warning-blocks=-1" }, "invalid number of warning blocks", EXIT_SETUP_ERROR)
    fails({ "--backlog-blocks=-1" }, "invalid number of backlog blocks", EXIT_SETUP_ERROR)
    fails({ "--machine-cache-capacity=0" }, "invalid machine cache capacity", EXIT_SETUP_ERROR)
    fails({ "--keep-epochs=1.5" }, "invalid number of kept epochs", EXIT_SETUP_ERROR)
    fails({ "--first-epoch=bad" }, "invalid first epoch", EXIT_SETUP_ERROR)
    fails({ "--bump-blocks=bad" }, "invalid fee bump interval", EXIT_SETUP_ERROR)
    fails({ "--bump-percent=bad" }, "invalid fee bump percent", EXIT_SETUP_ERROR)
    fails({ "--poll-interval=bad" }, "invalid poll interval", EXIT_SETUP_ERROR)
    fails({ "--input-policy=latest" }, "observation policy must be", EXIT_SETUP_ERROR)
    fails({ "--dispute-policy=-1" }, "observation policy must be", EXIT_SETUP_ERROR)
    fails({ "--mode=other" }, "invalid mode: other", EXIT_SETUP_ERROR)
    fails({ "--player=crisium.adversary.vandal" }, "a sentinel computes only honest claims", EXIT_SETUP_ERROR)
    fails({ "--sentry" }, "a sentinel signs no sentry claim", EXIT_SETUP_ERROR)
    fails({ "--player=" }, "missing value for option --player", EXIT_SETUP_ERROR)
    fails({ "--health-check-address=10000" }, "invalid health check address", EXIT_SETUP_ERROR)
    fails({ "--health-check-address=localhost:" }, "invalid health check address", EXIT_SETUP_ERROR)
    -- All supported options pass dispatch, including values with '=' and fees outside Lua's range.
    -- No handler module or signer is loaded until the required options have been checked.
    fails({
        "--application=app",
        "--state=state",
        "--checkpoints=checkpoints",
        "--template=template",
        "--outputs-frontier=frontier.json",
        "--dave=dave",
        "--mode=validator",
        "--keystore=key",
        "--password-file=password",
        "--mnemonic=mnemonic",
        "--mnemonic-index=1",
        "--aws",
        "--player=missing-player:1:2:3:42",
        "--label=label=one",
        "--first-epoch=0",
        "--keep-epochs=0",
        "--cleanup=no",
        "--input-policy=finalized",
        "--dispute-policy=4",
        "--health-check-address=[::1]:10000",
        "--status-socket=status",
        "--ws=ws://localhost",
        "--poll-interval=0.25",
        "--bump-blocks=3",
        "--bump-percent=15",
        "--max-fee=100000000000000000000",
        "--min-priority-fee=1000000000000000000",
        "--max-priority-fee=10000000000000000000",
        "--warning-blocks=0",
        "--backlog-blocks=0",
        "--machine-cache-capacity=8",
        "--anomaly-handler=missing-handler",
        "--output-handler=missing-handler",
    }, "missing --rpc", EXIT_SETUP_ERROR)
    fails({ "--rpc=http://localhost?key=value", "--mode=validator" }, "missing --application", EXIT_SETUP_ERROR)
    fails(
        { "--rpc=rpc", "--application=app", "--state=state", "--checkpoints=checkpoints" },
        "missing --dave",
        EXIT_SETUP_ERROR
    )
    -- Without --dave, crisium reads the ABIs from CRISIUM_DAVE_PATH, and --dave overrides it.
    local sentinel = { "--rpc=http://localhost", "--application=app", "--state=state", "--checkpoints=checkpoints" }
    local installed = { CRISIUM_DAVE_PATH = "installed" }
    fails(sentinel, "installed/cartesi-rollups/contracts/out/Application.sol/Application.json", nil, installed)
    fails(
        { "--dave=given", table.unpack(sentinel) },
        "given/cartesi-rollups/contracts/out/Application.sol/Application.json",
        nil,
        installed
    )
    -- Without --rpc, crisium reads the endpoint from CRISIUM_RPC, and --rpc overrides it. No chain listens, so
    -- reaching the first RPC call shows which endpoint crisium chose. An unsupported URL is refused without
    -- repeating it, since it may carry an API key.
    local dave = "--dave=" .. (os.getenv("PRT_DAVE_DIR") or "/opt/dave")
    local storage = { "--application=app", "--state=state", "--checkpoints=checkpoints", dave }
    local unreachable = "http://127.0.0.1:1"
    fails(storage, "connection refused", nil, { CRISIUM_RPC = unreachable })
    local secret = "secret://node/api-key"
    fails({ "--rpc=" .. unreachable, table.unpack(storage) }, "connection refused", nil, { CRISIUM_RPC = secret })
    local refusal = fails(storage, "unsupported RPC URL", EXIT_SETUP_ERROR, { CRISIUM_RPC = secret })
    assert(not refusal:find("api-key", 1, true), "the refusal repeats the URL")
    local websocket_code, websocket_refusal = catch_fatal(require("crisium.websocket").connect, secret)
    assert(
        websocket_code == EXIT_SETUP_ERROR and websocket_refusal:find("unsupported WebSocket URL", 1, true),
        websocket_refusal
    )
    assert(not websocket_refusal:find("api-key", 1, true), "the WebSocket refusal repeats the URL")
    -- A validator loads its player module once the required options are present, before it initializes.
    local function validator_with(player)
        return {
            "--rpc=rpc",
            "--application=app",
            "--state=state",
            "--checkpoints=checkpoints",
            "--dave=dave",
            "--mode=validator",
            "--keystore=key",
            "--password-file=password",
            "--player=" .. player,
        }
    end
    fails(validator_with("missing-player:1"), "module 'missing-player' not found", EXIT_SETUP_ERROR)
    fails(validator_with("crisium.ethereum"), "the player module must return a function", EXIT_SETUP_ERROR)
    -- A validator signs with exactly one account, and each account's options come together.
    local function validator_signing_with(...)
        local arguments = { "--rpc=rpc", "--application=app", "--state=state", "--checkpoints=checkpoints" }
        table.move({ "--dave=dave", "--mode=validator", ... }, 1, select("#", ...) + 2, #arguments + 1, arguments)
        return arguments
    end
    local one = "a validator signs with exactly one of --keystore, --mnemonic and --aws"
    fails(validator_signing_with(), one, EXIT_SETUP_ERROR)
    fails(validator_signing_with("--keystore=key", "--password-file=password", "--aws"), one, EXIT_SETUP_ERROR)
    fails(validator_signing_with("--mnemonic=mnemonic", "--aws"), one, EXIT_SETUP_ERROR)
    fails(validator_signing_with("--keystore=key"), "missing --password-file", EXIT_SETUP_ERROR)
    fails(
        validator_signing_with("--mnemonic=mnemonic", "--password-file=password"),
        "--password-file needs --keystore",
        EXIT_SETUP_ERROR
    )
    fails(validator_signing_with("--aws", "--mnemonic-index=1"), "--mnemonic-index needs --mnemonic", EXIT_SETUP_ERROR)
    fails(validator_signing_with("--mnemonic-index=-1"), "invalid mnemonic index", EXIT_SETUP_ERROR)
end

-- A transaction journal of another signer or chain stops crisium as a setup error, and one that is corrupt or of
-- another version as a state error. Relaunching cannot fix either.
do
    local transactions = require("crisium.transactions")
    local json = require("dkjson")
    local chain = {
        rpc = function(_, method)
            if method == "eth_chainId" then
                return "0x1"
            end
            return { hash = "0xgenesis" }
        end,
    }
    local signer = { address = "0xalice" }
    local path = os.tmpname()
    local function opens(text)
        local file = assert(io.open(path, "w"))
        file:write(text)
        file:close()
        return catch_fatal(transactions.new, { chain = chain, path = path, signer = signer })
    end
    local journal = { version = 2, chain_id = "0x1", genesis = "0xgenesis", address = "0xalice", records = {} }
    local function with(field, value)
        local changed = setmetatable({ [field] = value }, { __index = journal })
        return json.encode({
            version = changed.version,
            chain_id = changed.chain_id,
            genesis = changed.genesis,
            address = changed.address,
            records = changed.records,
        })
    end
    for _, case in ipairs({
        { with("address", "0xbob"), errors.EXIT_SETUP_ERROR, "transaction journal belongs to another signer" },
        { with("chain_id", "0x2"), errors.EXIT_SETUP_ERROR, "transaction journal chain mismatch" },
        { with("version", 1), errors.EXIT_STATE_ERROR, "unsupported transaction journal version" },
        { "{", errors.EXIT_STATE_ERROR, "invalid transaction journal" },
        { with("records", { { candidates = {} } }), errors.EXIT_STATE_ERROR, "invalid journal" },
    }) do
        local code, message = opens(case[1])
        assert(code == case[2] and message:find(case[3], 1, true), message)
    end
    os.remove(path)
end

-- crisium-avert.sh relaunches a player that exits 1, and stops with the code of each fatal error, which a
-- relaunch would repeat.
do
    local avert = assert(package.searchpath("crisium", package.path)):gsub("crisium%.lua$", "crisium-avert.sh")
    local directory = os.tmpname()
    os.remove(directory)
    command.run({ "mkdir", directory })
    for _, code in ipairs({ errors.EXIT_SETUP_ERROR, errors.EXIT_STATE_ERROR, errors.EXIT_CHAIN_ERROR }) do
        -- The player exits 1 on its first run and with the fatal code on its second.
        local player = ("if [ -e %s/ran ]; then exit %d; fi; touch %s/ran; exit 1"):format(directory, code, directory)
        -- The shell reports the supervisor's exit status, which os.execute does not report in every environment.
        local status = command.run({
            "sh",
            "-c",
            'bash "$1" "$2/pid" sh -c "$3" 2> "$2/log"; echo $?',
            "--",
            avert,
            directory,
            player,
        })
        local log = assert(io.open(directory .. "/log")):read("a")
        assert(status == code .. "\n", "the supervisor did not stop with the fatal code: " .. log)
        assert(log:find("status 1. Relaunching", 1, true), "the supervisor did not relaunch after status 1: " .. log)
        assert(
            log:find("status " .. code .. ", which a relaunch cannot fix", 1, true),
            "the supervisor did not explain: " .. log
        )
        os.remove(directory .. "/ran")
    end
    command.run({ "rm", "-r", directory })
end

-- Scheduling uses emitted half-open block windows, including equality and
-- asymmetric leaf expiry. These expected verbs do not use contract clock math.
local one =
    { label = "one", player = {}, reporter = {}, signer = { address = "alice" }, claims = { root = { root = "one" } } }
local two =
    { label = "two", player = {}, reporter = {}, signer = { address = "bob" }, claims = { root = { root = "two" } } }
-- Each player has its own bridge, and each bridge also derives the cleanup jobs.
local function new_scheduler(fixture, cleanup)
    local scheduler = bridge.new({
        geometry = geometry,
        budgets = budgets,
        transactions = {},
        chain = {},
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = fixture.player,
        reporter = fixture.reporter,
        signer = fixture.signer,
        label = fixture.label,
        cleanup = cleanup,
    })
    scheduler.claims = fixture.claims
    return scheduler
end
local schedulers = { new_scheduler(one), new_scheduler(two) }
local creation = { log = { blockHash = "block0", logIndex = "0x0" } }
local context = {
    address = "root",
    creation = creation,
    descriptor = { height = geometry.mcycle_height, kind = 1, startInstant = 0, allowance = 1 },
    joined = {},
    standing = { matchCount = 1 },
}
local event = {
    name = "MatchCreated",
    address = "root",
    matchIdHash = "match",
    one = "one",
    two = "two",
    responderDeadline = 10,
    eliminableAt = 15,
    log = { blockHash = "block1", logIndex = "0x0" },
}
local snapshot = {
    head = 4,
    tip = 8,
    order = { context },
    contexts = { root = context },
    events = { event },
    matches = { ["root:match"] = event },
    deleted = {},
    recovered = {},
}
local function ready_at(block)
    local ready = {}
    for _, scheduler in ipairs(schedulers) do
        for _, job in ipairs(scheduler:jobs(snapshot)) do
            if job.first <= block and block < job.last then
                ready[#ready + 1] = job.kind .. ":" .. scheduler.label
            end
        end
    end
    return table.concat(ready, ",")
end
assert(ready_at(9) == "advanceMatch:one")
assert(ready_at(10) == "winMatchByTimeout:two")
assert(ready_at(14) == "winMatchByTimeout:two")
assert(ready_at(15) == "eliminateMatchByTimeout:one,eliminateMatchByTimeout:two")
-- A bridge created without cleanup leaves the elimination to the others.
for _, job in ipairs(new_scheduler(two, false):jobs(snapshot)) do
    assert(job.kind ~= "eliminateMatchByTimeout", "a bridge without cleanup eliminated a match")
end
event.name, event.currentHeight = "MatchAdvanced", 61
assert(ready_at(9) == "advanceMatch:two")
assert(ready_at(10) == "winMatchByTimeout:one")
event.name, event.deadlineOne, event.deadlineTwo = "LeafMatchSealed", 10, 15
assert(ready_at(9) == "winLeafMatch:one,winLeafMatch:two")
assert(ready_at(10) == "winMatchByTimeout:two")
assert(ready_at(15) == "eliminateMatchByTimeout:one,eliminateMatchByTimeout:two")
event.deadlineOne = 15
assert(ready_at(14) == "winLeafMatch:one,winLeafMatch:two")
assert(ready_at(15) == "eliminateMatchByTimeout:one,eliminateMatchByTimeout:two")
snapshot.matches["root:match"] = nil
assert(ready_at(15) == "", "deleted match left a scheduled action")

-- Addresses fetched up to the same block share requests, at most 128 addresses each, and each log
-- goes to its own address. An address first seen later is fetched apart from its first block. When a
-- single block still fails, the addresses are split.
do
    local log_history = require("crisium.log-history")
    local requests, refused = {}, nil
    local chain = {
        is_canonical = function()
            return true
        end,
        logs = function(_, addresses, last_block, first_block)
            addresses = type(addresses) == "table" and addresses or { addresses }
            requests[#requests + 1] = #addresses .. ":" .. first_block .. "-" .. last_block
            assert(not refused or #addresses == 1 or refused < first_block or refused > last_block, "too many logs")
            local result = {}
            for _, address in ipairs(addresses) do
                result[#result + 1] = {
                    address = address,
                    blockNumber = string.format("0x%x", last_block),
                    blockHash = "b",
                    logIndex = "0x0",
                    removed = false,
                }
            end
            return result
        end,
    }
    local history = log_history.new(chain)
    history:observe(9, "h9")
    local logs = history:get_logs_of({ "a", "b" })
    assert(#logs.a == 1 and logs.a[1].address == "a" and #logs.b == 1 and logs.b[1].address == "b")
    logs = history:get_logs_of({ "a", "b", "c" }, { c = 5 })
    assert(#logs.a == 1 and #logs.c == 1, "an address fetched to the head was fetched again")
    history:observe(12, "h12")
    history:get_logs_of({ "a", "b", "c" })
    assert(table.concat(requests, ",") == "2:0-9,1:5-9,3:10-12", "addresses at the same block did not share requests")
    requests, refused = {}, 14
    history:observe(14, "h14")
    logs = history:get_logs_of({ "a", "b", "c" })
    assert(#logs.a == 4 and #logs.b == 4 and #logs.c == 4, "a split lost or repeated logs")
    assert(table.concat(requests, ",") == "3:13-14,3:13-13,3:14-14,3:14-14,1:14-14,2:14-14,1:14-14,1:14-14", "no split")
    local many = {}
    for i = 1, 130 do
        many[i] = "x" .. i
    end
    requests, refused = {}, nil
    history:get_logs_of(many)
    assert(table.concat(requests, ",") == "128:0-14,2:0-14", "a request named more than 128 addresses")
end

-- Observation must be complete and pinned to one canonical head. An orphaned
-- response or an epoch not bound to this root cannot produce usable jobs.
local streams = { factory = {}, consensus = {}, root = {} }
local function log(address, index, value)
    local item = {
        address = address,
        blockNumber = "0x1",
        blockHash = "block1",
        logIndex = index,
        removed = false,
        event = value,
    }
    value.address, value.log = address, item
    streams[address][#streams[address] + 1] = item
    return item
end
log("factory", "0x0", {
    name = "TournamentCreated",
    tournament = "root",
    bondValue = 1,
    descriptor = { initialHash = hash, baseCycle = evmu.bint(0) },
})
local seal = log(
    "consensus",
    "0x1",
    { name = "EpochSealed", tournament = "root", initialMachineStateHash = hash, epochNumber = evmu.bint(0) }
)
local canonical = "head"
local reader = bridge.new({
    geometry = geometry,
    budgets = budgets,
    transactions = {},
    chain = {
        head = function()
            return 3, "head", 7, "tip"
        end,
        logs = function(_, addresses, last_block, first_block)
            local result = {}
            for _, address in ipairs(type(addresses) == "table" and addresses or { addresses }) do
                for _, item in ipairs(streams[address]) do
                    local number = tonumber(item.blockNumber)
                    if number >= (first_block or 0) and number <= last_block then
                        result[#result + 1] = item
                    end
                end
            end
            return result
        end,
        is_canonical = function()
            return canonical == "head"
        end,
    },
    abi = {
        event = function(_, item)
            return item.event
        end,
    },
    root = "root",
    factory = "factory",
    consensus = "consensus",
    epoch = evmu.bint(0),
    initial_hash = hash,
    player = one.player,
    reporter = one.reporter,
    signer = one.signer,
    label = one.label,
})
assert(reader:observe().contexts.root)
-- Positions order numerically, so log index 0x9 precedes 0x10.
log("root", "0x10", { name = "Unrelated" })
log("root", "0x9", { name = "Unrelated" })
reader.history:reset()
local positions = {}
for _, item in ipairs(reader:observe().logs) do
    positions[#positions + 1] = item.logIndex
end
assert(table.concat(positions, ",") == "0x0,0x1,0x9,0x10", "logs were not ordered by position")
streams.root = {}
reader.history:reset()
canonical = "replacement"
assert(not reader:observe(), "replaced head was accepted")
canonical = "head"
-- The logs of an unchanged head cannot change, so each altered stream starts a fresh history.
seal.removed = true
reader.history:reset()
assert(not reader:observe(), "removed log was accepted")
seal.removed = nil
-- An observation whose head the node does not give yet is rejected
do
    local head = reader.chain.head
    reader.chain.head = function() end
    assert(not reader:observe(), "an observation without a head was accepted")
    reader.chain.head = head
end
reader.history:reset()
assert(not pcall(reader.observe, reader), "malformed log was accepted")
seal.removed = false
streams.consensus = {}
reader.history:reset()
assert(not pcall(reader.observe, reader), "missing epoch seal was accepted")
-- A child whose parent match was deleted is not fetched once the deletion is irreversible under the
-- retirement policy, and neither is anything under it, unless the player holds one of the match's
-- commitments. A child of a live match, or of a deletion that a reorg can still undo, is fetched. An
-- observer has no retirement policy, so it fetches every child.
do
    local tournament_logs =
        { factory = {}, consensus = {}, root = {}, finished = {}, live = {}, recent = {}, grandchild = {} }
    local function add(address, block, index, value)
        local item = {
            address = address,
            blockNumber = string.format("0x%x", block),
            blockHash = "block" .. block,
            logIndex = index,
            removed = false,
            event = value,
        }
        value.address, value.log = address, item
        tournament_logs[address][#tournament_logs[address] + 1] = item
    end
    local function announce(parent, block, index, match, child)
        add(parent, block, index, {
            name = "NewInnerTournament",
            matchIdHash = match,
            childTournament = child,
            one = match .. "-one",
            two = match .. "-two",
            descriptor = {},
            bondValue = 1,
        })
    end
    local function delete(block, index, match)
        add(
            "root",
            block,
            index,
            { name = "MatchDeleted", matchIdHash = match, one = match .. "-one", two = match .. "-two" }
        )
    end
    add("factory", 1, "0x0", {
        name = "TournamentCreated",
        tournament = "root",
        bondValue = 1,
        descriptor = { initialHash = hash, baseCycle = evmu.bint(0) },
    })
    add(
        "consensus",
        1,
        "0x1",
        { name = "EpochSealed", tournament = "root", initialMachineStateHash = hash, epochNumber = evmu.bint(0) }
    )
    announce("root", 2, "0x0", "deleted", "finished")
    announce("finished", 2, "0x1", "inner", "grandchild")
    announce("root", 2, "0x2", "open", "live")
    delete(3, "0x0", "deleted")
    announce("root", 4, "0x0", "undone", "recent")
    delete(6, "0x0", "undone")
    local requested = {}
    local retirement_head = 5
    local args = {
        geometry = geometry,
        budgets = budgets,
        transactions = {},
        chain = {
            -- The observation head is block 8, and the retirement policy's head is block 5
            head = function(_, policy)
                if policy == 3 then
                    return retirement_head
                end
                return 8, "head", 9, "tip"
            end,
            logs = function(_, addresses, last_block, first_block)
                local result = {}
                for _, address in ipairs(type(addresses) == "table" and addresses or { addresses }) do
                    requested[address] = true
                    for _, item in ipairs(tournament_logs[address]) do
                        local number = tonumber(item.blockNumber)
                        if number >= (first_block or 0) and number <= last_block then
                            result[#result + 1] = item
                        end
                    end
                end
                return result
            end,
            is_canonical = function()
                return true
            end,
        },
        abi = {
            event = function(_, item)
                return item.event
            end,
        },
        root = "root",
        factory = "factory",
        consensus = "consensus",
        epoch = evmu.bint(0),
        initial_hash = hash,
        player = one.player,
        reporter = one.reporter,
        signer = one.signer,
        label = one.label,
        retirement_policy = 3,
    }
    local pruning = bridge.new(args)
    local view = assert(pruning:observe())
    assert(not requested.finished and not requested.grandchild, "a finished child was fetched")
    assert(requested.live and requested.recent, "a child that can still act was not fetched")
    assert(view.contexts.finished.finished and not view.contexts.live.finished)
    assert(not view.contexts.grandchild, "a tournament under a finished child was observed")
    -- A finished child of a match the player was in is still fetched, for its bond.
    pruning.claims.root = { root = "deleted-one" }
    pruning.history:reset()
    requested = {}
    view = assert(pruning:observe())
    assert(requested.finished and requested.grandchild and not view.contexts.finished.finished)
    -- Without the retirement policy's head, the observation is rejected
    retirement_head = nil
    assert(not pruning:observe(), "an observation without the retirement policy's head was accepted")
    retirement_head = 5
    args.retirement_policy = nil
    requested = {}
    view = assert(bridge.new_observer(args):observe())
    assert(requested.finished and requested.grandchild and view.contexts.grandchild, "an observer pruned")
end

-- Acceptance waits for the staging block plus the configured delay, including equality.
for _, scheduler in ipairs(schedulers) do
    scheduler.claim_staging_period = 10
end
snapshot.staged = { log = { blockHash = "staging", blockNumber = "0x14", logIndex = "0x0" } }
-- These scheduling fixtures represent a staged result already compared with local execution.
snapshot.staged_result_matches = true
assert(ready_at(29) == "")
assert(ready_at(30) == "acceptStagedTournamentResult:one,acceptStagedTournamentResult:two")
-- Once every sentry agrees with the staged result, acceptance is due at the staging block
snapshot.sentries_agree = true
assert(ready_at(19) == "")
assert(ready_at(20) == "acceptStagedTournamentResult:one,acceptStagedTournamentResult:two")
snapshot.sentries_agree = nil
snapshot.settled = {}
assert(ready_at(30) == "")

-- InputBox and consensus logs share an ordered stream. Inputs delivered after
-- the seal cannot enter this player's epoch, and replay cannot deliver twice.
local epoch = require("crisium.epoch")
-- A reporter of epoch 7 that keeps the anomalies it receives in reports
local function new_reporter(reports)
    return epoch.new_reporter({
        label = "test",
        epoch = 7,
        input_begin = 0,
        anomaly_handler = function(anomaly)
            reports[#reports + 1] = anomaly
        end,
    })
end
-- The kind and message of each anomaly from the first on, as the default handler prints them after the label
local function get_report_lines(reports, first)
    local lines = {}
    for i = first, #reports do
        lines[#lines + 1] = reports[i].kind .. " " .. reports[i].message
    end
    return lines
end
local fs = require("cartesi.filesystem")
-- Each listener writes its inputs to a directory of its own under input_root, removed at the end.
local input_root = fs.create_temporary_directory(os.getenv("TMPDIR") or "/tmp", "crisium-bridge-test-")
local _ <close> = setmetatable({}, {
    __close = function()
        for _, directory in ipairs(fs.list_directory(input_root)) do
            for _, name in ipairs(fs.list_directory(input_root .. "/" .. directory)) do
                fs.remove_file(input_root .. "/" .. directory .. "/" .. name)
            end
            fs.remove_directory(input_root .. "/" .. directory)
        end
        fs.remove_directory(input_root)
    end,
})
-- A relaunched listener is given the input directory of the one before it.
local function accumulating(policy, first_input_block, input_directory)
    local history = { inputbox = {}, consensus = {} }
    local calls = {}
    local player = {
        event_handler = {
            input_added = function(_, index, path)
                assert(index == #calls, "input was delivered out of order or twice")
                calls[#calls + 1] = fs.read_file(path)
                calls.paths = calls.paths or {}
                calls.paths[#calls] = path
            end,
            epoch_sealed = function(_, count)
                assert(count == #calls)
                calls.sealed = true
            end,
        },
    }
    local source = rpc_client.new("http://unused")
    source.tip = 3
    function source:rpc(method, args)
        assert(method == "eth_getBlockByNumber")
        if args[1] == "latest" then
            self.polled = true
        end
        local n = args[1] == "latest" and self.tip or tonumber(args[1])
        return { number = string.format("0x%x", n), hash = "block" .. n }
    end
    -- Like eth_getLogs, a topic selects only the logs whose topic at the same position is equal
    function source.logs(_, address, head, first_block, topics)
        local result = {}
        for _, item in ipairs(history[address]) do
            local number = tonumber(item.blockNumber)
            local selected = number >= (first_block or 0) and number <= head
            for i, topic in ipairs(topics or {}) do
                selected = selected and item.topics[i] == topic
            end
            if selected then
                result[#result + 1] = item
            end
        end
        return result
    end
    local session = epoch.new({
        geometry = geometry,
        budgets = budgets,
        transactions = {},
        chain = source,
        input_policy = policy or 0,
        abi = {
            event = function(_, item)
                return item.event
            end,
            topics = function(_, name, ...)
                return { name, ... }
            end,
        },
        app = "app",
        input_box = "inputbox",
        consensus = "consensus",
        factory = "factory",
        epoch = 2,
        input_begin = 3,
        initial_hash = hash,
        previous_outputs_merkle_root = hash,
        player = player,
        reporter = epoch.new_reporter({ label = "fixture", epoch = 2, input_begin = 3 }),
        signer = {},
        label = "fixture",
        first_input_block = first_input_block,
        input_directory = input_directory or fs.create_temporary_directory(input_root, "inputs-"),
    })
    -- Logs appended after a poll go into a new block, as the chain only grows past an observed head.
    -- Logs appended between two polls share a block, ordered by position.
    local block = 1
    local function append(address, position, observed)
        if source.polled then
            block, source.polled = source.tip + 1, false
            source.tip = block
        end
        local item = {
            address = address,
            blockNumber = string.format("0x%x", block),
            blockHash = "block" .. block,
            logIndex = string.format("0x%x", position),
            removed = false,
            topics = { observed.name, observed.appContract, observed.index },
            event = observed,
        }
        observed.log = item
        history[address][#history[address] + 1] = item
        return item
    end
    local function input_event(index)
        return { name = "InputAdded", appContract = "app", index = index, input = cartesi.tohex(tostring(index)) }
    end
    local function seal_event()
        return {
            name = "EpochSealed",
            epochNumber = evmu.bint(2),
            inputIndexLowerBound = 3,
            inputIndexUpperBound = 5,
            initialMachineStateHash = hash,
            outputsMerkleRoot = hash,
            tournament = "root",
        }
    end
    return session, calls, append, input_event, seal_event
end
do
    local session, calls, append, input_event, seal_event = accumulating()
    append("inputbox", 0, input_event(3))
    assert(not session:poll() and calls[1] == "3" and not calls.sealed)
    assert(
        calls.paths[1] == session.input_directory .. "/0.bin" and fs.read_file(calls.paths[1]) == "3",
        "an input file did not outlast its event in the epoch's input directory"
    )
    assert(not session:poll() and #calls == 1)
    append("inputbox", 1, input_event(4))
    append("inputbox", 3, input_event(5))
    append("consensus", 2, seal_event())
    assert(session:poll() and calls.sealed and #calls == 2 and calls[2] == "4")
    assert(session.dispute.first_block == session.seal_block, "the dispute bridge does not start at its seal")
    session:poll()
    assert(#calls == 2)
    function session.chain.is_canonical()
        return false
    end
    assert(not pcall(session.poll, session), "changed stable seal was accepted")
end
-- An epoch's listener starts at the previous seal's block, or at the consensus deployment for epoch 0, unless
-- inputs of the epoch can come before it. It then starts at the block of the epoch's first input, found by its
-- index between the InputBox deployment and that block.
do
    local session, _, append, input_event = accumulating()
    local chain, abi = session.chain, session.abi
    local function get_first_input_block(input_box_block, first_block, previous_seal)
        return epoch.get_first_input_block(chain, abi, "inputbox", "app", input_box_block, first_block, previous_seal)
    end
    local limit = 1 << 24
    -- Inputs 0 and 1 are in blocks 1 and 4, and inputs limit and limit + 1 in blocks 5 and 6
    for _, index in ipairs({ 0, 1, limit, limit + 1 }) do
        append("inputbox", 0, input_event(index))
        chain.polled = true
    end
    assert(get_first_input_block(1, 4) == 1, "epoch 0 missed an input added before the consensus")
    assert(get_first_input_block(2, 4) == 4, "epoch 0 did not start at the consensus deployment")
    local full_seal = { inputIndexLowerBound = 0, inputIndexUpperBound = limit, log = { blockNumber = "0x6" } }
    assert(get_first_input_block(1, 4, full_seal) == 5, "an epoch after a full seal missed an input before it")
    local logs = chain.logs
    function chain.logs()
        error("the logs were fetched after a seal below the limit", 0)
    end
    local partial_seal = { inputIndexLowerBound = 1, inputIndexUpperBound = limit, log = { blockNumber = "0x6" } }
    assert(get_first_input_block(1, 4, partial_seal) == 6, "an epoch after a seal below the limit did not start at it")
    chain.logs = logs
end
-- A numeric input policy moves the head back when the tip moves back. Inputs already applied past the head
-- are checked again once the head reaches them, while one missing at or below the head is a changed history.
do
    local session, calls, append, input_event = accumulating(1)
    append("inputbox", 0, input_event(3))
    session:poll()
    local later = append("inputbox", 0, input_event(4))
    session.chain.tip = 5
    session:poll()
    assert(#calls == 2, "the second input was not delivered")
    session.chain.tip = 4
    assert(not session:poll() and #calls == 2, "a head behind an applied input changed the epoch")
    session.chain.tip = 5
    assert(not session:poll() and #calls == 2, "an input was delivered again")
    local logs = session.chain.logs
    function session.chain.logs(...)
        local result = {}
        for _, item in ipairs(logs(...)) do
            if item ~= later then
                result[#result + 1] = item
            end
        end
        return result
    end
    session.history:reset()
    assert(not pcall(session.poll, session), "an applied input missing below the head was accepted")
end
-- A head the node does not give yet delivers nothing, and the next poll reads it again
do
    local session, calls, append, input_event = accumulating(1)
    append("inputbox", 0, input_event(3))
    session.chain.head = function() end
    assert(not session:poll() and #calls == 0, "an input was delivered without a head")
    session.chain.head = nil
    session:poll()
    assert(#calls == 1, "the input was not delivered once the head was given")
end
-- The backlog counts the blocks since the listener delivered the oldest pending input, not since its log, and
-- reaching --backlog-blocks (64 by default) is reported once each time it starts.
do
    local session, calls, append, input_event = accumulating()
    local player, ran, reports = session.player, 0, {}
    function player.get_pending_input_count()
        return #calls - ran
    end
    function session.reporter.anomaly_handler(anomaly)
        reports[#reports + 1] = anomaly
    end
    append("inputbox", 0, input_event(3))
    session.chain.tip = 50
    session:poll()
    session:check_backlog(113)
    assert(#reports == 0, "an input delivered 63 blocks ago was reported")
    ran = 1
    session:check_backlog(200)
    assert(#reports == 0, "a backlog was reported with no input pending")
    append("inputbox", 0, input_event(4))
    session:poll()
    append("inputbox", 0, input_event(5))
    session:poll()
    session:check_backlog(114)
    assert(#reports == 0, "the backlog was measured from a newer input")
    session:check_backlog(115)
    session:check_backlog(116)
    -- The reporter turns the offset of the oldest pending input into its index in the application
    local report = reports[1]
    assert(
        #reports == 1
            and report.kind == "falling_behind_inputs"
            and report.label == "fixture"
            and report.epoch_number == 2
            and report.input_index == 4
            and report.epoch_input_offset == nil
            and report.pending_input_count == 2
            and report.waited_blocks == 64
            and report.message == "at epoch 2, input 4: 2 inputs pending, the oldest delivered 64 blocks ago",
        "the backlog was not reported once"
    )
    ran = 2
    session:check_backlog(116)
    assert(#reports == 1, "a backlog was reported again before the player caught up")
    ran = 3
    session:check_backlog(117)
    append("inputbox", 0, input_event(6))
    session:poll()
    session:check_backlog(117)
    assert(
        #reports == 2
            and reports[2].message == "at epoch 2, input 6: 1 inputs pending, the oldest delivered 64 blocks ago",
        "a new backlog was not reported"
    )
end
-- Without a handler, the reporter prints each anomaly as its label, kind and message. A handler that raises an
-- error does not stop the layer that reported, and the reporter prints the anomaly with the handler's error.
for _, failing in ipairs({ false, true }) do
    local received = {}
    local reporter = epoch.new_reporter({
        label = "fixture",
        epoch = 2,
        input_begin = 3,
        anomaly_handler = failing and function(anomaly)
            received[#received + 1] = anomaly
            error("injected handler failure", 0)
        end or nil,
    })
    local stderr, printed = io.stderr, {}
    io.stderr = { -- luacheck: ignore 122
        write = function(_, text)
            printed[#printed + 1] = text
        end,
    }
    local reported = pcall(reporter.report_anomaly, reporter, {
        kind = "execution_stopped",
        detail = "the machine stopped: machine halted",
        epoch_input_offset = 1,
        cause = "machine halted",
    })
    io.stderr = stderr -- luacheck: ignore 122
    assert(reported, "a failing handler stopped the reporting layer")
    local line = "fixture: execution_stopped at epoch 2, input 4: the machine stopped: machine halted"
    if failing then
        assert(#received == 1 and received[1].message == "at epoch 2, input 4: the machine stopped: machine halted")
        assert(table.concat(printed) == line .. " (anomaly handler failed: injected handler failure)\n")
    else
        assert(table.concat(printed) == line .. "\n", "an anomaly without a handler was not printed")
    end
end
-- The reporter passes each output to the output handler with the input's index in the application and the data
-- in hex. Without a handler it does nothing, and a handler's error is printed without stopping the player.
for _, case in ipairs({ "none", "handled", "failing" }) do
    local received = {}
    local reporter = epoch.new_reporter({
        label = "fixture",
        epoch = 2,
        input_begin = 3,
        output_handler = case ~= "none" and function(output)
            received[#received + 1] = output
            if case == "failing" then
                error("injected handler failure", 0)
            end
        end or nil,
    })
    local stderr, printed = io.stderr, {}
    io.stderr = { -- luacheck: ignore 122
        write = function(_, text)
            printed[#printed + 1] = text
        end,
    }
    local reported = pcall(reporter.report_output, reporter, {
        epoch_input_offset = 1,
        input_output_offset = 2,
        output_index = 9,
        output_data = "\x01\xab",
    })
    io.stderr = stderr -- luacheck: ignore 122
    assert(reported, "a failing output handler stopped the player")
    if case == "none" then
        assert(#received == 0 and #printed == 0, "an output without a handler was delivered or printed")
    else
        local output = received[1]
        assert(
            #received == 1
                and output.label == "fixture"
                and output.epoch_number == 2
                and output.input_index == 4
                and output.epoch_input_offset == nil
                and output.input_output_offset == 2
                and output.output_index == 9
                and output.output_data == "0x01ab",
            "the output handler received the wrong output"
        )
        local failure = "fixture: output handler failed at epoch 2, input 4, output 2: injected handler failure\n"
        assert(table.concat(printed) == (case == "failing" and failure or ""), "wrong output handler failure")
    end
end
-- A relaunched listener delivers every input again, from the files the one before it wrote, and stops
-- when the chain no longer holds what a file holds.
do
    local session, calls, append, input_event = accumulating()
    append("inputbox", 0, input_event(3))
    append("inputbox", 1, input_event(4))
    session:poll()
    assert(#calls == 2, "the first listener did not deliver both inputs")
    for _, changed in ipairs({ false, true }) do
        local relaunched, delivered, relaunched_append, relaunched_input_event =
            accumulating(nil, nil, session.input_directory)
        relaunched_append("inputbox", 0, relaunched_input_event(3))
        local second = relaunched_input_event(4)
        if changed then
            second.input = cartesi.tohex("changed")
        end
        relaunched_append("inputbox", 1, second)
        if changed then
            local code, message = catch_fatal(relaunched.poll, relaunched)
            assert(code == errors.EXIT_CHAIN_ERROR and message:find("epoch history changed", 1, true), message)
            assert(#delivered == 1, "an input that changed across a relaunch was delivered")
        else
            local polled, poll_failure = pcall(relaunched.poll, relaunched)
            assert(polled, tostring(poll_failure))
            assert(
                #delivered == 2 and delivered[2] == "4" and delivered.paths[2] == calls.paths[2],
                "a relaunched listener did not deliver the files the first one wrote"
            )
        end
    end
end
for _, field in ipairs({
    "inputIndexLowerBound",
    "inputIndexUpperBound",
    "initialMachineStateHash",
    "outputsMerkleRoot",
}) do
    local session, calls, append, input_event, seal_event = accumulating()
    append("inputbox", 0, input_event(3))
    append("inputbox", 1, input_event(4))
    local mismatched = seal_event()
    mismatched[field] = field:match("^input") and 99 or eth.zero
    append("consensus", 2, mismatched)
    assert(
        catch_fatal(session.poll, session) == errors.EXIT_CHAIN_ERROR and not calls.sealed,
        "mismatched epoch seal was accepted"
    )
end
do
    local session, calls, append, input_event = accumulating()
    append("inputbox", 0, input_event(4))
    assert(not pcall(session.poll, session) and #calls == 0, "missing input was accepted")
end
-- A settled epoch waits for the signer's own bond recovery, but not another submitter's. It finishes
-- only once the settling seal is irreversible and so is every nonce that holds a transaction of the epoch.
for _, submitter in ipairs({ "alice", "bob" }) do
    local unfinal = false
    local retiring = bridge.new({
        geometry = geometry,
        budgets = budgets,
        transactions = {
            pending = function() end,
            has_unfinal_candidate = function(_, epoch_number, block)
                assert(
                    epoch_number == "2" and block == 5,
                    "the epoch's nonces were not checked at the irreversible head"
                )
                return unfinal
            end,
            -- A mined recovery still needs its event to reach the observation head.
            receipt = function()
                return { blockNumber = "0xb" }
            end,
        },
        -- The irreversible head comes with the observation, so a tick does not ask the node again
        chain = {
            head = function()
                error("a tick queried the head")
            end,
        },
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = {},
        signer = { address = "alice" },
        label = "retiring",
        epoch = 2,
        retirement_policy = "finalized",
    })
    local root = {
        address = "root",
        creation = { log = { blockHash = "block0", logIndex = "0x0" } },
        descriptor = { startInstant = 0, allowance = 1 },
        joined = { [hash] = { submitter = submitter } },
        standing = {
            matchCount = 0,
            dangling = hash,
            resultAt = 1,
            log = { blockHash = "block1", logIndex = "0x0" },
        },
    }
    retiring.claims.root = { root = hash }
    local view = {
        ready = true,
        head = 10,
        tip = 10,
        tip_hash = "block10",
        irreversible = 4,
        order = { root },
        events = {},
        staged = {},
        settled = { log = { blockNumber = "0x5" } },
        recovered = {},
    }
    function retiring.refresh()
        return view
    end
    -- With no jobs, tick cancels a pending transaction of the epoch
    function retiring.cancel()
        return {}
    end
    if submitter == "alice" then
        local jobs = retiring:jobs(view)
        assert(#jobs == 1 and jobs[1].kind == "tryRecoveringBond", "the signer's bond has no recovery job")
        view.irreversible = 5
        retiring:tick()
        assert(not retiring.finished, "an epoch with the signer's bond still unrecovered finished")
        view.recovered.root = true
        view.irreversible = 4
    end
    assert(#retiring:jobs(view) == 0, "a recovered or another submitter's bond left a job")
    retiring:tick()
    assert(not retiring.finished, "a settlement that is not yet irreversible finished the epoch")
    -- A transaction of the epoch mined above the irreversible head, or still pending
    view.irreversible, unfinal = 5, true
    retiring:tick()
    assert(not retiring.finished, "an epoch with a transaction a reorganization can reopen finished")
    unfinal = false
    retiring:tick()
    assert(retiring.finished, "an irreversible settlement did not finish the epoch")
end
-- A sentinel reports a job whose window is about to close or has closed, and a job without a window that
-- stays due, once each. A move is also reported once its response budget has passed since the match called
-- for it.
do
    local reports = {}
    local sentinel = bridge.new_sentinel({
        geometry = geometry,
        budgets = budgets,
        chain = {},
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = new_reporter(reports),
        label = "sentinel",
        warning_blocks = 3,
        seal_block = 0,
    })
    -- The sentinel holds the honest commitment, which must answer the match before block 10
    sentinel.claims = { root = { root = "one" } }
    local root = {
        address = "root",
        creation = { log = { blockHash = "block0", logIndex = "0x0" } },
        descriptor = { level = 0, height = geometry.mcycle_height, kind = 1, startInstant = 0, allowance = 1 },
        joined = {},
        standing = { matchCount = 1 },
    }
    local match = {
        name = "MatchCreated",
        address = "root",
        matchIdHash = "match",
        one = "one",
        two = "two",
        responderDeadline = 10,
        eliminableAt = 15,
        log = { blockHash = "block1", blockNumber = "0x1", logIndex = "0x0" },
    }
    local view = {
        ready = true,
        order = { root },
        contexts = { root = root },
        events = { match },
        matches = { ["root:match"] = match },
        deleted = {},
        recovered = {},
        -- No sentry claim is missing, and none can become overdue later
        sentry_overdue_block = 0,
    }
    function sentinel.refresh()
        return view
    end
    local expected_reports = {
        [5] = {},
        [6] = { "deadline_near at epoch 7, tournament root: advanceMatch: its window closes at block 10" },
        [7] = {},
        [9] = { "missed_deadline at epoch 7, tournament root: advanceMatch: its window closed at block 10" },
        [16] = {},
        [17] = { "stalled_action at epoch 7, tournament root: eliminateMatchByTimeout: due since block 15" },
        -- The move is overdue once the observed head, 4 blocks behind the tip, reaches block 1 + 100
        [104] = {},
        [105] = {
            "action_overdue at epoch 7, tournament root: advanceMatch: due since block 1, "
                .. "past its budget of 100 blocks",
        },
    }
    -- The sentinel asks to observe the next block at which a report could first apply
    local next_blocks = { [5] = 6, [6] = 9, [7] = 9, [9] = 17, [16] = 17, [17] = 105, [104] = 105, [105] = nil }
    for _, tip in ipairs({ 5, 6, 7, 9, 16, 17, 104, 105 }) do
        view.tip, view.head = tip, tip - 4
        local first = #reports + 1
        local _, published, next_block = sentinel:watch()
        assert(not published, "a sentinel published")
        assert(next_block == next_blocks[tip], "unexpected sentinel next block at tip " .. tip)
        assert(
            table.concat(get_report_lines(reports, first), "\n") == table.concat(expected_reports[tip], "\n"),
            "unexpected sentinel reports at tip " .. tip
        )
    end
end
-- A sentinel reports a missing root join once the backlog blocks and the response budget of level 0 have passed
-- since the seal became final, and a missing inner join once the commitment and response budgets of its level
-- have passed since the inner tournament was created. Each is reported once.
do
    local reports = {}
    local sentinel = bridge.new_sentinel({
        geometry = geometry,
        budgets = { [0] = { commitment = 50, response = 5 }, [1] = { commitment = 40, response = 3 } },
        chain = {},
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = new_reporter(reports),
        label = "sentinel",
        cleanup = false,
        seal_block = 12,
        backlog_blocks = 8,
    })
    -- The sentinel holds the honest commitment of the root and of the inner tournament its match created
    sentinel.claims = { root = { root = "one" }, inner = { root = "inner one" } }
    local root = {
        address = "root",
        creation = { log = { blockHash = "block12", blockNumber = "0xc", logIndex = "0x0" } },
        descriptor = { level = 0, startInstant = 12, allowance = 1000 },
        joined = {},
    }
    local inner = {
        address = "inner",
        parent = "root",
        parent_match = "root:match",
        creation = { one = "one", two = "two", log = { blockHash = "block15", blockNumber = "0xf", logIndex = "0x0" } },
        descriptor = { level = 1, startInstant = 15, allowance = 1000 },
        joined = {},
    }
    local view = {
        ready = true,
        order = { root, inner },
        contexts = { root = root, inner = inner },
        events = {},
        matches = {},
        deleted = {},
        recovered = {},
        -- The seal at block 12 became final at block 20, which makes the sentries' claims overdue at block 33
        final_seal_block = 20,
        sentry_overdue_block = 33,
    }
    function sentinel.refresh()
        return view
    end
    -- Each join is overdue once the observed head, 4 blocks behind the tip, reaches its due block plus its budget
    local expected_reports = {
        [20] = {},
        [36] = {},
        [37] = {
            "action_overdue at epoch 7, tournament root: joinTournament: due since block 20, "
                .. "past its budget of 13 blocks",
        },
        [61] = {},
        [62] = {
            "action_overdue at epoch 7, tournament inner: joinTournament: due since block 15, "
                .. "past its budget of 43 blocks",
        },
        [63] = {},
    }
    -- After the reports, the next is deadline_near, once the root join's window closes within 10 blocks of 1002
    local next_blocks = { [20] = 37, [36] = 37, [37] = 62, [61] = 62, [62] = 1001, [63] = 1001 }
    for _, tip in ipairs({ 20, 36, 37, 61, 62, 63 }) do
        view.tip, view.head = tip, tip - 4
        local first = #reports + 1
        local _, _, next_block = sentinel:watch()
        assert(next_block == next_blocks[tip], "unexpected sentinel next block at tip " .. tip)
        assert(
            table.concat(get_report_lines(reports, first), "\n") == table.concat(expected_reports[tip], "\n"),
            "unexpected sentinel reports at tip " .. tip
        )
    end
end
-- The InputBox is shared by every application. The listener asks only for its own application's
-- InputAdded logs, so inputs to other applications are neither downloaded nor kept.
do
    local session, calls, append, input_event = accumulating()
    local foreign = input_event(3)
    foreign.appContract = "other"
    append("inputbox", 0, foreign)
    append("inputbox", 1, input_event(3))
    assert(not session:poll() and #calls == 1 and calls[1] == "3")
    local kept = session.history.logs.inputbox
    assert(#kept == 1 and kept[1].event.appContract == "app", "an input to another application was kept")
end
-- A listener starts at the block that sealed the previous epoch. That block can hold the previous epoch's
-- last input and this epoch's first one. Only the latter is delivered.
do
    local session, calls, append, input_event = accumulating(nil, 1)
    append("inputbox", 0, input_event(2))
    append("inputbox", 1, input_event(3))
    assert(not session:poll() and #calls == 1 and calls[1] == "3")
end
-- The consensus seals at most 2^24 pending inputs, so an input past that limit belongs to a later
-- epoch and is not delivered, and a seal that takes it is refused. Delivering that many inputs is
-- infeasible, so the delivered inputs start one short of the limit.
for _, past_limit in ipairs({ false, true }) do
    local limit = 1 << cartesi.ROLLUP_LOG2_MAX_ADVANCE_STATES_PER_EPOCH
    local session, _, append, input_event, seal_event = accumulating()
    local delivered = {}
    session.player = {
        event_handler = {
            input_added = function(_, epoch_input_offset)
                delivered[#delivered + 1] = epoch_input_offset
            end,
            epoch_sealed = function(_, count)
                delivered.sealed = count
            end,
        },
    }
    local added = 0
    session.input_paths = setmetatable({}, {
        __len = function()
            return limit - 1 + added
        end,
        __newindex = function(inputs, index, data)
            added = added + 1
            rawset(inputs, index, data)
        end,
    })
    append("inputbox", 0, input_event(3 + limit - 1))
    append("inputbox", 1, input_event(3 + limit))
    local sealed = seal_event()
    sealed.inputIndexUpperBound = 3 + limit + (past_limit and 1 or 0)
    append("consensus", 2, sealed)
    if past_limit then
        assert(
            catch_fatal(session.poll, session) == errors.EXIT_CHAIN_ERROR,
            "a seal past the epoch's input limit was accepted"
        )
        assert(not delivered.sealed, "a seal past the epoch's input limit sealed the player")
    else
        assert(pcall(session.poll, session) and delivered.sealed == limit, "the capped seal was refused")
    end
    assert(#delivered == 1 and delivered[1] == limit - 1, "an input past the epoch's limit was delivered")
end
-- Depths count successors. Consensus tags use the node's block, and an
-- unavailable tag must never silently fall back to latest.
do
    local source = rpc_client.new("http://unused")
    function source.rpc(_, method, args)
        assert(method == "eth_getBlockByNumber")
        local n = ({ latest = 40, safe = 30, finalized = 20 })[args[1]] or tonumber(args[1])
        return { number = string.format("0x%x", n), hash = "block" .. n, parentHash = "block" .. (n - 1) }
    end
    local n, h, tip, _, parent_hash = source:head(4)
    assert(n == 36 and h == "block36" and tip == 40 and parent_hash == "block35")
    assert(source:head(64) == 0)
    assert(source:head(0) == 40)
    assert(source:head("safe") == 30 and source:head("finalized") == 20)
    assert(rpc_client.policy("12") == 12)
    for _, invalid in ipairs({ -1, 1.5, "latest", "-1", "1.5", "4foo", false }) do
        assert(
            catch_fatal(rpc_client.policy, invalid) == errors.EXIT_SETUP_ERROR,
            "invalid observation policy accepted"
        )
    end
    local rpc = source.rpc
    function source:rpc(method, args)
        if args[1] == "safe" then
            return require("dkjson").null
        end
        return rpc(self, method, args)
    end
    assert(not pcall(source.head, source, "safe"), "missing safe block fell back to latest")
end

-- A shallow reorg can replace an unconfirmed input without touching the
-- player. Only the replacement is delivered once it has enough successors.
do
    local session, calls, append, input_event = accumulating(4)
    local pending = append("inputbox", 0, input_event(3))
    session:poll()
    assert(#calls == 0)
    pending.event.input = cartesi.tohex("replacement")
    session.chain.tip = 4
    session:poll()
    assert(#calls == 0)
    session.chain.tip = 5
    session:poll()
    assert(#calls == 1 and calls[1] == "replacement")
    session:poll()
    assert(#calls == 1)
    pending.blockHash = "reorg"
    assert(catch_fatal(session.poll, session) == errors.EXIT_CHAIN_ERROR, "reorg beyond input policy was accepted")
end

-- Tick scheduling must not mistake a delayed observation for the current
-- inclusion block. A reverted attempt is retried on a new tip, and is not
-- permanently suppressed across replacement branches.
do
    local sends = 0
    local observed = { head = 4, hash = "block4", tip = 8, tip_hash = "block8", ready = true, order = {}, events = {} }
    local signer = { address = "alice" }
    local job = {
        key = "job",
        first = 0,
        last = 10,
        kind = "test",
        context = { address = "root" },
        event = { log = { blockHash = "block4", logIndex = "0x0" } },
    }
    local source = {
        head = function()
            return observed.tip, observed.tip_hash
        end,
        is_canonical = function()
            return true
        end,
    }
    local publisher = {
        receipt = function() end,
        pending = function() end,
        submit = function()
            sends = sends + 1
            return { rejected = { code = 3, message = "fixture revert" } }
        end,
    }
    local client = bridge.new({
        geometry = geometry,
        budgets = budgets,
        chain = source,
        transactions = publisher,
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = {},
        signer = signer,
        label = "test",
    })
    function client.observe()
        return observed
    end
    function client.jobs()
        return { job }
    end
    function client.prepare()
        return { signer = signer, to = "root", data = "0x" }
    end
    client:tick()
    client:tick()
    assert(sends == 1, "same observation resubmitted a rejected attempt")
    observed.tip_hash = "replacement8"
    client:tick()
    assert(sends == 2, "replacement branch could not retry rejected work")
    observed.tip = 9
    observed.tip_hash = "block9"
    client:tick()
    assert(sends == 2, "expired job used the delayed observation height for inclusion")
    observed.tip = 8
    observed.tip_hash = "another8"
    client.prepared = {}
    function client.prepare()
        observed.tip, observed.tip_hash = 10, "block10"
        return { signer = {}, to = "root", data = "0x" }
    end
    client:tick()
    assert(sends == 2, "work that expired during computation was submitted")
    job.first, job.last = 100000, 100010
    local _, progressed, next_block = client:tick()
    assert(not progressed and next_block == 99999, "idle interval was reduced to single-block polling")
end

-- A tick attempts the due job that expires first, whatever order the jobs were derived in.
do
    local observed = { head = 4, hash = "block4", tip = 8, tip_hash = "block8", ready = true, order = {}, events = {} }
    local signer = { address = "alice" }
    local function new_job(key, last)
        return {
            key = key,
            first = 0,
            last = last,
            kind = "test",
            context = { address = "root" },
            event = { log = { blockHash = "block4", logIndex = "0x0" } },
        }
    end
    local submitted = {}
    local client = bridge.new({
        geometry = geometry,
        budgets = budgets,
        chain = {
            head = function()
                return observed.tip, observed.tip_hash
            end,
            is_canonical = function()
                return true
            end,
        },
        transactions = {
            receipt = function() end,
            pending = function() end,
            submit = function(_, request)
                submitted[#submitted + 1] = request.key
                return { rejected = { code = 3, message = "fixture revert" } }
            end,
        },
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = {},
        signer = signer,
        label = "test",
    })
    function client.observe()
        return observed
    end
    function client.jobs()
        return { new_job("late", 30), new_job("open", math.maxinteger), new_job("early", 20) }
    end
    function client.prepare()
        return { signer = signer, to = "root", data = "0x" }
    end
    client:tick()
    assert(table.concat(submitted, ",") == "early", "a later-expiring job was attempted first")
end

-- A claim whose every leaf is the same state hash.
local function repeated_claim(state_hash, height)
    local root, siblings = state_hash, {}
    for i = 1, height do
        siblings[i] = root
        root = cartesi.keccak256(root, root)
    end
    return {
        computation_hash_left = siblings[height],
        computation_hash_right = siblings[height],
        final_state_hash_proof = {
            target_address = (1 << height) - 1,
            log2_target_size = 0,
            log2_root_size = height,
            target_hash = state_hash,
            root_hash = root,
            sibling_hashes = siblings,
        },
    }
end

-- The same child address can be recreated for another period. Rebind its
-- claim to the new descriptor, retain the old computation, and revalidate
-- contested final states even when returning to a previously computed period.
do
    local builds = 0
    local player = { event_handler = {}, geometry = geometry }
    local parent_response = repeated_claim(cartesi.keccak256("parent"), geometry.mcycle_height)
    local parent_claim = bridge.encode_claim(parent_response, geometry.mcycle_height)
    function player.event_handler.commit_mcycle_claim()
        return parent_response
    end
    function player.event_handler.commit_uarch_claim(_, epoch_input_offset, input_period_offset)
        assert(epoch_input_offset == 0)
        builds = builds + 1
        return repeated_claim(cartesi.keccak256(tostring(input_period_offset)), geometry.uarch_height)
    end
    local parent = {
        address = "root",
        creation = creation,
        descriptor = {
            initialHash = hash,
            baseCycle = evmu.bint(0),
            height = geometry.mcycle_height,
            log2Stride = geometry.uarch_height,
            level = 0,
            kind = 1,
            startInstant = 0,
            allowance = 1,
        },
        joined = { [parent_claim.root] = { submitter = "alice" } },
        standing = { matchCount = 1 },
    }
    local child = {
        address = "child",
        parent = "root",
        parent_match = "root:match",
        bond = 10,
        descriptor = {
            initialHash = hash,
            baseCycle = evmu.bint(1) << geometry.uarch_height,
            height = geometry.uarch_height,
            log2Stride = 0,
            level = 1,
            kind = 0,
            startInstant = 0,
            allowance = 100,
        },
        creation = {
            one = parent_claim.root,
            two = "other",
            contestedFinalStateOne = cartesi.tohex(cartesi.keccak256("1")),
            contestedFinalStateTwo = hash,
            log = { blockHash = "child1", logIndex = "0x0" },
        },
        joined = {},
        standing = { matchCount = 1 },
    }
    local view = {
        head = 4,
        tip = 8,
        order = { parent, child },
        contexts = { root = parent, child = child },
        events = {},
        matches = {},
        deleted = {},
        recovered = {},
    }
    local client = bridge.new({
        geometry = geometry,
        budgets = budgets,
        chain = {},
        abi = {
            -- This fixture exercises job derivation without publication.
            calldata = function()
                return "0x"
            end,
        },
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = player,
        reporter = {},
        signer = { address = "alice" },
        label = "replacement",
        transactions = {},
    })
    client.claims.root = parent_claim
    assert(#client:jobs(view) == 0 and builds == 0 and not client.claims.child, "job query computed or bound a claim")
    client:update_claims(view)
    local original = client.claims.child
    local queries = client:jobs(view)
    assert(
        #queries == 1 and queries[1].root == original.root and builds == 1,
        "job query did not use the existing claim"
    )
    assert(builds == 1 and original.final_state == child.creation.contestedFinalStateOne)
    child.descriptor.baseCycle = evmu.bint(2) << geometry.uarch_height
    child.creation.contestedFinalStateOne = cartesi.tohex(cartesi.keccak256("2"))
    child.creation.log.blockHash = "child2"
    child.bond = 17
    client:update_claims(view)
    local replacement = client:jobs(view)
    assert(builds == 2 and client.claims.child ~= original)
    assert(client.claims.child.final_state == child.creation.contestedFinalStateOne)
    assert(client:prepare(replacement[1]).value == "17", "replacement bond was not used")
    child.descriptor.baseCycle = evmu.bint(1) << geometry.uarch_height
    child.creation.contestedFinalStateOne = original.final_state
    child.creation.log.blockHash = "child1"
    client:update_claims(view)
    assert(builds == 2 and client.claims.child == original, "earlier child computation was lost")
    child.creation.contestedFinalStateOne = hash
    assert(not pcall(client.update_claims, client, view), "cached claim bypassed contested-state validation")
    child.creation.one, child.creation.two = "unrelated1", "unrelated2"
    client:update_claims(view)
    assert(not client.claims.child, "replacement match retained an ineligible claim association")
    child.creation.one, child.creation.contestedFinalStateOne = parent_claim.root, original.final_state
    client:update_claims(view)
    assert(builds == 2 and client.claims.child == original, "ineligible replacement erased reusable computation")
    view.order = { parent }
    client:update_claims(view)
    assert(not client.claims.child, "a disappeared child retained its binding")
    view.order = { parent, child }
    client:update_claims(view)
    assert(builds == 2 and client.claims.child == original, "a disappeared child lost its cached computation")

    -- Claim execution can outlive the joining window. Refresh must observe
    -- again before scheduling or deciding that pending work needs cancellation.
    child.descriptor.baseCycle = evmu.bint(3) << geometry.uarch_height
    child.creation.contestedFinalStateOne = cartesi.tohex(cartesi.keccak256("3"))
    local observations = 0
    function client.observe()
        observations = observations + 1
        local current = {}
        for k, v in pairs(view) do
            current[k] = v
        end
        current.ready, current.tip = true, observations == 1 and 8 or 100
        return current
    end
    local refreshed = client:refresh()
    assert(observations == 2 and builds == 3 and refreshed.tip == 100)
    assert(#client:jobs(refreshed) == 0, "claim execution scheduled an expired join")
end

-- A player pauses in a long computation. Running in a coroutine, the bridge yields at each pause and
-- reports falling_behind_dispute once, when the tip it is resumed with reaches the commitment budget past
-- the tip at which the computation started. Outside a coroutine, it runs the computation through. Either way
-- it builds the same claim, and an error in the player propagates.
do
    local response = repeated_claim(cartesi.keccak256("paused"), geometry.mcycle_height)
    local pauses, reports = 0, {}
    local player = { event_handler = {} }
    function player.event_handler.commit_mcycle_claim()
        for _ = 1, 3 do
            pauses = pauses + 1
            coroutine.yield()
        end
        return response
    end
    local root = {
        address = "root",
        creation = creation,
        descriptor = {
            initialHash = hash,
            baseCycle = evmu.bint(0),
            height = geometry.mcycle_height,
            log2Stride = geometry.uarch_height,
            level = 0,
            kind = 1,
            startInstant = 0,
            allowance = 100,
        },
        joined = {},
        standing = { matchCount = 1 },
    }
    local view = {
        head = 4,
        tip = 8,
        order = { root },
        contexts = { root = root },
        events = {},
        matches = {},
        deleted = {},
        recovered = {},
    }
    local function new_client()
        return bridge.new({
            geometry = geometry,
            budgets = { [0] = { commitment = 5, response = 1 }, [1] = { commitment = 5, response = 1 } },
            chain = {},
            abi = {},
            root = "root",
            factory = "factory",
            consensus = "consensus",
            epoch = 2,
            player = player,
            reporter = new_reporter(reports),
            signer = { address = "alice" },
            label = "paused",
            transactions = {},
        })
    end
    local expected = bridge.encode_claim(response, geometry.mcycle_height)
    local client = new_client()
    local task = coroutine.create(client.update_claims)
    assert(coroutine.resume(task, client, view))
    local yields = 0
    for _, tip in ipairs({ 10, 13, 20 }) do
        assert(coroutine.status(task) == "suspended", "the bridge did not yield at a player pause")
        yields = yields + 1
        assert(coroutine.resume(task, tip))
        assert(#reports == (tip >= 13 and 1 or 0), "falling_behind_dispute was not reported once at the budget")
    end
    assert(coroutine.status(task) == "dead" and yields == 3 and pauses == 3)
    assert(client.claims.root.root == expected.root, "the paused computation built another claim")
    assert(
        reports[1].kind == "falling_behind_dispute"
            and reports[1].event_handler_name == "commit_mcycle_claim"
            and reports[1].elapsed_blocks == 5
            and reports[1].budget == 5
            and reports[1].message == "at epoch 7: commit_mcycle_claim has run for 5 blocks, past its budget of 5",
        "unexpected falling_behind_dispute report"
    )
    client = new_client()
    client:update_claims(view)
    assert(pauses == 6 and #reports == 1 and client.claims.root.root == expected.root, "the unpaused run differed")
    function player.event_handler.commit_mcycle_claim()
        coroutine.yield()
        error("player failure")
    end
    local failing = new_client()
    local ok, err = pcall(failing.update_claims, failing, view)
    assert(not ok and tostring(err):find("player failure"), "a player error did not propagate")
end

-- A restarted bridge binds its claims from the chain. After the joining windows close, a fresh bridge
-- binds the root and child claims its signer joined, and binds nothing for another signer's joins.
do
    local mcycle_response = repeated_claim(cartesi.keccak256("final"), geometry.mcycle_height)
    local uarch_response = repeated_claim(cartesi.keccak256("period"), geometry.uarch_height)
    local root_claim = bridge.encode_claim(mcycle_response, geometry.mcycle_height)
    local child_claim = bridge.encode_claim(uarch_response, geometry.uarch_height)
    local function new_view(submitter, root_joined, child_joined)
        local parent = {
            address = "root",
            creation = creation,
            descriptor = {
                initialHash = hash,
                baseCycle = evmu.bint(0),
                height = geometry.mcycle_height,
                log2Stride = geometry.uarch_height,
                level = 0,
                kind = 1,
                startInstant = 0,
                allowance = 1,
            },
            joined = { [root_joined or root_claim.root] = { submitter = submitter } },
            standing = { matchCount = 1 },
        }
        local child = {
            address = "child",
            parent = "root",
            parent_match = "root:match",
            descriptor = {
                initialHash = hash,
                baseCycle = evmu.bint(1) << geometry.uarch_height,
                height = geometry.uarch_height,
                log2Stride = 0,
                level = 1,
                kind = 0,
                startInstant = 0,
                allowance = 1,
            },
            creation = {
                one = root_claim.root,
                two = "other",
                contestedFinalStateOne = child_claim.final_state,
                contestedFinalStateTwo = hash,
                log = { blockHash = "child1", logIndex = "0x0" },
            },
            joined = { [child_joined or child_claim.root] = { submitter = submitter } },
            standing = { matchCount = 1 },
        }
        return {
            head = 100,
            tip = 200,
            order = { parent, child },
            contexts = { root = parent, child = child },
            events = {},
            matches = {},
            deleted = {},
            recovered = {},
            -- The sentries' claims became overdue long ago
            sentry_overdue_block = 0,
        }
    end
    local function new_client(sentinel)
        local player = { event_handler = {}, reports = {}, builds = 0 }
        function player.event_handler.commit_mcycle_claim()
            player.builds = player.builds + 1
            return mcycle_response
        end
        function player.event_handler.commit_uarch_claim()
            player.builds = player.builds + 1
            return uarch_response
        end
        local construct = sentinel and bridge.new_sentinel or bridge.new
        return construct({
            geometry = geometry,
            budgets = budgets,
            chain = {},
            abi = {},
            root = "root",
            factory = "factory",
            consensus = "consensus",
            player = player,
            reporter = new_reporter(player.reports),
            signer = not sentinel and { address = "alice" } or nil,
            label = "restarted",
            transactions = not sentinel and {} or nil,
            seal_block = 0,
        })
    end
    local client = new_client()
    client:update_claims(new_view("alice"))
    assert(client.claims.root and client.claims.root.root == root_claim.root, "a restart lost the root claim it joined")
    assert(
        client.claims.child and client.claims.child.root == child_claim.root,
        "a restart lost the child claim it joined"
    )
    -- The player holds its commitment whoever joined it, so another signer's join binds it too.
    local other = new_client()
    other:update_claims(new_view("bob"))
    assert(
        other.claims.root and other.claims.root.root == root_claim.root,
        "a restart lost the root claim another signer joined"
    )
    assert(
        other.claims.child and other.claims.child.root == child_claim.root,
        "a restart lost the child claim another signer joined"
    )
    assert(#other.player.reports == 0, "a joined claim was reported")
    -- Joins of other commitments bind nothing, and the closed window is reported once.
    local absent = new_client()
    absent:update_claims(new_view("bob", "other root", "other child"))
    absent:update_claims(new_view("bob", "other root", "other child"))
    assert(not absent.claims.root and not absent.claims.child, "a join of another commitment bound a claim")
    local report = absent.player.reports[1]
    local unjoined_message = "at epoch 7, tournament root: local commitment "
        .. root_claim.root
        .. " was not joined before its window closed at block 1"
    assert(
        #absent.player.reports == 1
            and report.kind == "unjoined_claim"
            and report.tournament == "root"
            and report.local_commitment == root_claim.root
            and report.deadline_block == 1
            and report.message == unjoined_message,
        "the unjoined claim was not reported once"
    )

    -- Bindings and reports follow the observed window, even when the live tip is already past it.
    -- Continuing and restarted validators and sentinels agree at each boundary.
    for _, sentinel in ipairs({ false, true }) do
        for _, missing in ipairs({ "root", "child", "neither" }) do
            local view = new_view("bob")
            view.head, view.tip = 8, 8
            for _, tournament in ipairs(view.order) do
                tournament.descriptor.allowance = 10
                if missing == "root" or missing == tournament.address then
                    tournament.joined = {}
                end
            end
            local running = new_client(sentinel)
            running:update_claims(view)
            assert(running.claims.root and running.claims.child, "an open window lost a claim")
            assert(#running.player.reports == 0, "an open window reported an unjoined claim")
            view.tip = 12
            running:update_claims(view)
            local delayed = new_client(sentinel)
            delayed:update_claims(view)
            for _, current in ipairs({ running, delayed }) do
                assert(current.claims.root and current.claims.child, "the live tip prematurely unbound a claim")
                assert(#current.player.reports == 0, "the live tip prematurely reported an unjoined claim")
                assert(#current:jobs(view) == 0, "the delayed observation scheduled an expired join")
            end
            -- Block 9 is the last possible join. Once observed, every eligible join is known.
            view.head = 9
            local restarted = new_client(sentinel)
            for _, current in ipairs({ running, delayed, restarted }) do
                for _ = 1, 2 do
                    current:update_claims(view)
                end
                assert((current.claims.root ~= nil) == (missing ~= "root"), "wrong root binding after closure")
                assert((current.claims.child ~= nil) == (missing == "neither"), "wrong child binding after closure")
                local reports = current.player.reports
                if missing == "neither" then
                    assert(#reports == 0, "another signer's joins were reported as missing")
                else
                    -- A sentinel also reports the join it expected as missed, once
                    assert(
                        #reports == (sentinel and 2 or 1)
                            and reports[1].kind == "unjoined_claim"
                            and reports[1].tournament == missing,
                        "the closed window was not reported once"
                    )
                    local missed = "at epoch 7, tournament "
                        .. missing
                        .. ": joinTournament: its window closed at block 10"
                    assert(
                        not sentinel
                            or reports[2].kind == "missed_deadline"
                                and reports[2].action == "joinTournament"
                                and reports[2].deadline_block == 10
                                and reports[2].message == missed,
                        "a sentinel did not report the missed join once"
                    )
                end
            end
            assert(running.player.builds == 2, "rebinding rebuilt cached computations")
        end

        -- A restart can first see a pruned child. Binding its parent requests another observation,
        -- and building the fetched child requests a final fresh snapshot before scheduling work.
        local resumed = new_client(sentinel)
        local observations = 0
        function resumed.observe()
            observations = observations + 1
            local view = new_view("bob")
            view.ready = true
            view.contexts.child.finished = observations == 1
            return view
        end
        resumed:refresh()
        assert(observations == 3 and resumed.player.builds == 2, "a pruned child was not refreshed and built")
        assert(resumed.claims.root and resumed.claims.child, "a refreshed child lost its binding")
    end

    -- Compare every observed join with the local computation, including when the local claim can no
    -- longer join. Reports identify log occurrences, so a reorg's replacement join is a new report.
    local function join(view, address, commitment, block_hash, index)
        local joined = {
            name = "CommitmentJoined",
            address = address,
            commitment = commitment,
            finalStateHash = "final of " .. commitment,
            submitter = "bob",
            log = { blockHash = block_hash, logIndex = index },
        }
        view.events[#view.events + 1] = joined
        view.contexts[address].joined[commitment] = joined
    end
    for _, sentinel in ipairs({ false, true }) do
        local view = new_view("bob")
        join(view, "root", root_claim.root, "branch-a", "0x0")
        join(view, "child", child_claim.root, "branch-a", "0x1")
        local running = new_client(sentinel)
        running:update_claims(view)
        assert(#running.player.reports == 0, "matching commitments were reported as conflicts")

        join(view, "root", "other root", "branch-a", "0x2")
        join(view, "child", "other child", "branch-a", "0x3")
        for _ = 1, 2 do
            running:update_claims(view)
        end
        local reports = running.player.reports
        assert(#reports == 2, "conflicts were missed or reported more than once")
        for index, address in ipairs({ "root", "child" }) do
            local claim = address == "root" and root_claim or child_claim
            local conflict = reports[index]
            assert(
                conflict.kind == "conflicting_claim"
                    and conflict.tournament == address
                    and conflict.commitment == "other " .. address
                    and conflict.final_state_hash == "final of other " .. address
                    and conflict.submitter == "bob"
                    and conflict.local_commitment == claim.root
                    and conflict.local_final_state_hash == claim.final_state
            )
            assert(
                conflict.message
                    == string.format(
                        "at epoch 7, tournament %s: other %s ending in final of other %s by bob, "
                            .. "locally computed %s ending in %s",
                        address,
                        address,
                        address,
                        claim.root,
                        claim.final_state
                    )
            )
        end
        assert(running.claims.root and running.claims.child, "reporting a conflict lost the local claims")
        assert(running.player.builds == 2, "reporting conflicts rebuilt cached computations")

        -- The replacement branch has no conflicting join. A new bridge must report nothing from the
        -- removed branch. The running bridge retains only the memory of reports it already delivered.
        local replacement = new_view("bob")
        running:update_claims(replacement)
        local restarted = new_client(sentinel)
        restarted:update_claims(replacement)
        assert(#reports == 2 and #restarted.player.reports == 0, "a removed join produced a report")
        join(replacement, "root", "other root", "branch-b", "0x2")
        for _ = 1, 2 do
            running:update_claims(replacement)
            restarted:update_claims(replacement)
        end
        assert(#reports == 3 and #restarted.player.reports == 1, "replacement join was not reported once")
        assert(reports[3].message == reports[1].message)
        local after_join = new_client(sentinel)
        after_join:update_claims(replacement)
        assert(#after_join.player.reports == 1, "restart missed an already observed conflict")

        local late = new_view("bob", "other root", "other child")
        join(late, "root", "other root", "late", "0x0")
        local unjoined = new_client(sentinel)
        for _ = 1, 2 do
            unjoined:update_claims(late)
        end
        assert(not unjoined.claims.root, "a closed window bound an absent local claim")
        local kinds = {}
        for _, anomaly in ipairs(unjoined.player.reports) do
            kinds[anomaly.kind] = (kinds[anomaly.kind] or 0) + 1
        end
        assert(kinds.unjoined_claim == 1 and kinds.conflicting_claim == 1, "unbound computation missed its conflict")

        local unavailable = new_client(sentinel)
        unavailable.player.event_handler.commit_mcycle_claim = function()
            return "nothing"
        end
        unavailable:update_claims(late)
        assert(#unavailable.player.reports == 0, "an unavailable computation was compared with a join")
    end

    -- Loss reporting belongs to observation processing, shared by validators and sentinels.
    -- Exercise both public passes, including a deletion first seen after the move's window closed.
    local function deletion(address, root, side, winner, block_hash)
        return {
            name = "MatchDeleted",
            address = address,
            matchIdHash = "match",
            one = side == 1 and root or "other",
            two = side == 2 and root or "other",
            winnerCommitment = evmu.bint(winner),
            log = { blockHash = block_hash, logIndex = "0x0" },
        }
    end
    for _, sentinel in ipairs({ false, true }) do
        for _, address in ipairs({ "root", "child" }) do
            local root = address == "root" and root_claim.root or child_claim.root
            for side = 1, 2 do
                for winner = 0, 2 do
                    local view = new_view("bob")
                    view.ready = true
                    view.events = { deletion(address, root, side, winner, "deleted") }
                    view.deleted[address .. ":match"] = true
                    local checking = new_client(sentinel)
                    function checking.observe()
                        return view
                    end
                    -- No transactions are needed to observe a loss.
                    function checking.jobs()
                        return {}
                    end
                    if not sentinel then
                        function checking.transactions.pending()
                            return nil
                        end
                    end
                    for _ = 1, 2 do
                        checking:tick()
                    end
                    local reports = checking.player.reports
                    if winner == side then
                        assert(#reports == 0, "a winning local commitment was reported as lost")
                    else
                        assert(#reports == 1 and reports[1].kind == "lost_match", "a lost match was not reported once")
                        local outcome = winner == 0 and "eliminated" or "lost"
                        local result = outcome == "eliminated" and "was eliminated with its opponent"
                            or "lost to its opponent"
                        assert(
                            reports[1].tournament == address
                                and reports[1].local_commitment == root
                                and reports[1].outcome == outcome
                                and reports[1].message
                                    == string.format(
                                        "at epoch 7, tournament %s: local commitment %s %s",
                                        address,
                                        root,
                                        result
                                    )
                        )
                    end
                    assert(checking.claims.root and checking.claims.child, "loss reporting changed claim bindings")
                    assert(checking.player.builds == 2, "loss reporting rebuilt cached computations")
                end
            end
        end
        local view = new_view("bob")
        view.events = {
            deletion("root", "unrelated", 1, 2, "unrelated"),
            deletion("another tournament", root_claim.root, 1, 2, "foreign"),
        }
        local checking = new_client(sentinel)
        checking:update_claims(view)
        assert(#checking.player.reports == 0, "an unrelated match was reported as lost")
        view.events = { deletion("root", root_claim.root, 1, 2, "branch-a") }
        checking:update_claims(view)
        local restarted = new_client(sentinel)
        restarted:update_claims(view)
        assert(
            #checking.player.reports == 1 and #restarted.player.reports == 1,
            "restart missed an already observed loss"
        )
        local replacement = new_view("bob")
        checking:update_claims(replacement)
        local after_reorg = new_client(sentinel)
        after_reorg:update_claims(replacement)
        assert(
            #checking.player.reports == 1 and #after_reorg.player.reports == 0,
            "a removed deletion produced a loss report"
        )
        replacement.events = { deletion("root", root_claim.root, 1, 2, "branch-b") }
        for _ = 1, 2 do
            checking:update_claims(replacement)
            after_reorg:update_claims(replacement)
        end
        assert(
            #checking.player.reports == 2 and #after_reorg.player.reports == 1,
            "a replacement deletion was not reported once"
        )
        local unavailable = new_client(sentinel)
        unavailable.player.event_handler.commit_mcycle_claim = function()
            return "nothing"
        end
        unavailable:update_claims(view)
        assert(#unavailable.player.reports == 0, "an unavailable computation was reported as lost")
    end

    -- Sentry claims belong to the consensus and epoch, and are compared with the root computation
    -- even when it has no tournament binding. Captured reports exercise validators and sentinels alike.
    local function sentry_claim(view, number, final_state, block_hash, address, sentry)
        view.events[#view.events + 1] = {
            name = "SentryClaim",
            address = address,
            epochNumber = evmu.bint(number),
            sentry = sentry,
            postEpochMachineStateHash = final_state,
            log = { blockHash = block_hash, logIndex = "0x0" },
        }
    end
    for _, sentinel in ipairs({ false, true }) do
        local view = new_view("bob")
        sentry_claim(view, 7, root_claim.final_state, "matching", "consensus", "bob")
        sentry_claim(view, 6, hash, "previous", "consensus", "alice")
        sentry_claim(view, 8, hash, "next", "consensus", "alice")
        sentry_claim(view, 7, hash, "foreign", "another consensus", "alice")
        local checking = new_client(sentinel)
        checking.epoch = evmu.bint(7)
        checking:update_claims(view)
        assert(#checking.player.reports == 0, "matching or unrelated sentry claim was reported")

        sentry_claim(view, 7, hash, "conflicting", "consensus", "alice")
        for _ = 1, 2 do
            checking:update_claims(view)
        end
        local reports = checking.player.reports
        local message = "at epoch 7: sentry alice claimed " .. hash .. ", locally computed " .. root_claim.final_state
        assert(#reports == 1 and reports[1].kind == "sentry_claim_mismatch", "sentry mismatch not reported once")
        assert(reports[1].message == message, "sentry mismatch lacks its context")
        assert(checking.claims.root and checking.claims.child, "sentry reporting changed claim bindings")
        assert(checking.player.builds == 2, "sentry reporting rebuilt the computation")

        local restarted = new_client(sentinel)
        restarted.epoch = evmu.bint(7)
        restarted:update_claims(view)
        assert(#restarted.player.reports == 1 and restarted.player.reports[1].message == message)
        view.contexts.root.joined = {}
        local unjoined = new_client(sentinel)
        unjoined.epoch = evmu.bint(7)
        unjoined:update_claims(view)
        -- The unjoined claim, the missed join a sentinel expected, and the sentry mismatch
        local unjoined_reports = unjoined.player.reports
        assert(not unjoined.claims.root and #unjoined_reports == (sentinel and 3 or 2))
        assert(
            unjoined_reports[#unjoined_reports].message == message,
            "an unbound local claim missed the sentry mismatch"
        )

        local replacement = new_view("bob")
        checking:update_claims(replacement)
        assert(#reports == 1, "a removed sentry claim produced a new report")
        sentry_claim(replacement, 7, hash, "replacement", "consensus", "alice")
        checking:update_claims(replacement)
        checking:update_claims(replacement)
        assert(#reports == 2 and reports[2].message == message, "replacement sentry claim not reported once")

        local unavailable = new_client(sentinel)
        unavailable.epoch = evmu.bint(7)
        unavailable.player.event_handler.commit_mcycle_claim = function()
            return "nothing"
        end
        unavailable:update_claims(replacement)
        assert(#unavailable.player.reports == 0, "sentry claim compared without a local computation")
    end

    -- Staging is compared with the local final state and the root in the machine's outputs proof.
    -- Acceptance requires an explicit match, whether or not the local claim joined the tournament.
    local outputs = cartesi.keccak256("outputs")
    local other_hash = cartesi.tohex(cartesi.keccak256("other result"))
    local function staged_view(state_hash, outputs_merkle_root, block_hash)
        local view = new_view("bob")
        view.ready = true
        view.staged = {
            stagedPostEpochMachineStateHash = state_hash,
            stagedPostEpochOutputsMerkleRoot = outputs_merkle_root,
            log = { blockHash = block_hash, blockNumber = "0x14", logIndex = "0x0" },
        }
        return view
    end
    local function staged_client(sentinel)
        local checker = new_client(sentinel)
        checker.epoch, checker.claim_staging_period = evmu.bint(7), 10
        checker.player.event_handler.prove_outputs_merkle_root = function()
            return { tx_buffer_data = outputs }
        end
        return checker
    end
    local function acceptance(checker, view)
        for _, job in ipairs(checker:jobs(view)) do
            if job.kind == "acceptStagedTournamentResult" then
                return job
            end
        end
    end
    for _, sentinel in ipairs({ false, true }) do
        for _, changed in ipairs({ "neither", "state", "outputs", "both" }) do
            local state_hash = (changed == "state" or changed == "both") and other_hash or root_claim.final_state
            local outputs_merkle_root = (changed == "outputs" or changed == "both") and other_hash
                or cartesi.tohex(outputs)
            local view = staged_view(state_hash, outputs_merkle_root, "staging")
            local checker = staged_client(sentinel)
            assert(not acceptance(checker, view), "acceptance scheduled before comparing the staged result")
            for _ = 1, 2 do
                checker:update_claims(view)
            end
            local agrees = changed == "neither"
            assert((acceptance(checker, view) ~= nil) == agrees, "acceptance ignored " .. changed .. " mismatch")
            assert(#checker.player.reports == (agrees and 0 or 1), "wrong staging report frequency")
            if not agrees then
                local anomaly = checker.player.reports[1]
                assert(anomaly.kind == "staged_tournament_result_mismatch")
                assert(anomaly.message:find("at epoch 7:", 1, true))
                for _, value in ipairs({
                    state_hash,
                    outputs_merkle_root,
                    root_claim.final_state,
                    cartesi.tohex(outputs),
                }) do
                    assert(anomaly.message:find(value, 1, true), "staging report omitted a compared hash")
                end
            end
            local restarted = staged_client(sentinel)
            restarted:update_claims(view)
            assert(#restarted.player.reports == (agrees and 0 or 1), "restart missed the staged mismatch")

            -- An absent tournament binding does not erase the locally computed result.
            view.contexts.root.joined = {}
            checker:update_claims(view)
            assert(not checker.claims.root)
            assert((acceptance(checker, view) ~= nil) == agrees, "acceptance depended on local claim ownership")
        end

        local checker = staged_client(sentinel)
        local good = staged_view(root_claim.final_state, cartesi.tohex(outputs), "good")
        checker:update_claims(good)
        assert(acceptance(checker, good))
        local bad = staged_view(other_hash, cartesi.tohex(outputs), "bad")
        checker:update_claims(bad)
        checker:update_claims(bad)
        assert(not acceptance(checker, bad) and #checker.player.reports == 1, "reorg retained acceptance")
        checker:update_claims(good)
        assert(acceptance(checker, good) and #checker.player.reports == 1, "matching replacement did not recover")
        bad.staged.log.blockHash = "replacement"
        checker:update_claims(bad)
        assert(not acceptance(checker, bad) and #checker.player.reports == 2, "replacement staging did not report")

        local unknown = staged_client(sentinel)
        unknown.player.event_handler.prove_outputs_merkle_root = function()
            return "nothing"
        end
        unknown:update_claims(good)
        assert(not acceptance(unknown, good) and #unknown.player.reports == 0, "missing outputs allowed acceptance")
        unknown:update_claims(bad)
        assert(#unknown.player.reports == 1, "known state mismatch was hidden by unavailable outputs")
        local unavailable = staged_client(sentinel)
        unavailable.player.event_handler.commit_mcycle_claim = function()
            return "nothing"
        end
        unavailable:update_claims(good)
        assert(not acceptance(unavailable, good), "missing local computation allowed acceptance")
    end

    -- A validator whose signer is a registered sentry claims the root computation's final state for the epoch
    -- once, until the epoch settles, even after its joining window closed without its join. Once a result is
    -- staged, the claim's window ends with the claim staging period. Another sentry's claim does not count as its
    -- own.
    do
        local function sentry_claim_job(claimant, view)
            for _, job in ipairs(claimant:jobs(view)) do
                if job.kind == "submitSentryClaim" then
                    return job
                end
            end
        end
        local view = new_view("alice")
        view.sentry_claims = {}
        local sentry = new_client()
        sentry.epoch = evmu.bint(7)
        sentry.abi = {
            calldata = function(_, name, arguments)
                return { name = name, arguments = arguments }
            end,
        }
        sentry:update_claims(view)
        assert(not sentry_claim_job(sentry, view), "a signer that is not a sentry claimed")
        view.sentry_id = 2
        local job = assert(sentry_claim_job(sentry, view), "a sentry did not claim")
        assert(job.root == root_claim.root and job.first == 0 and job.last == math.maxinteger)
        local transaction = assert(sentry:prepare(job, view.tip))
        assert(transaction.to == "consensus" and transaction.data.name == "submitSentryClaim")
        assert(
            transaction.data.arguments[1] == sentry.epoch and transaction.data.arguments[2] == root_claim.final_state,
            "the sentry claim is not the root computation's final state"
        )
        view.contexts.root.joined = {}
        sentry:update_claims(view)
        assert(not sentry.claims.root and sentry_claim_job(sentry, view), "an unjoined root claim was not claimed")
        view.sentry_claims[1] = {}
        assert(sentry_claim_job(sentry, view), "another sentry's claim counted as the signer's")
        view.sentry_claims[2] = {}
        assert(not sentry_claim_job(sentry, view), "a sentry claimed twice")
        view.sentry_claims[2] = nil
        sentry.claim_staging_period = 10
        view.staged = { log = { blockHash = "staging", blockNumber = "0x14", logIndex = "0x0" } }
        job = assert(sentry_claim_job(sentry, view), "a staged result stopped the sentry claim")
        assert(job.last == 30, "the sentry claim outlasted the claim staging period")
        view.staged = nil
        view.settled = {}
        assert(not sentry_claim_job(sentry, view), "a sentry claimed a settled epoch")
        local unbuilt = new_client()
        assert(not sentry_claim_job(unbuilt, new_view("alice")), "a sentry claimed before computing the root claim")
    end

    -- A prepared acceptance is rechecked against the refreshed branch before publication. An already
    -- pending acceptance becomes obsolete when a replacement staging event disagrees with local execution.
    do
        local checker = staged_client(false)
        local view = staged_view(root_claim.final_state, cartesi.tohex(outputs), "good")
        checker:update_claims(view)
        local job = assert(acceptance(checker, view))
        checker.prepared[job.key] = { signer = checker.signer, to = "consensus", data = "accept" }
        local replacement = staged_view(other_hash, cartesi.tohex(outputs), "bad")
        function checker.observe()
            return replacement
        end
        local cancellations = 0
        function checker.transactions.submit(_, candidate)
            assert(candidate == nil, "a disagreeing result was submitted for acceptance")
            cancellations = cancellations + 1
            return { published = true }
        end
        local _, result = checker:attempt(job, view)
        assert(not result and cancellations == 0, "prepared acceptance survived the refreshed comparison")
        function checker.transactions.pending()
            return { job = job.key, context = { epoch = "7" } }
        end
        checker:tick()
        assert(cancellations == 1, "pending acceptance was not cancelled after disagreement")
    end
end

-- Terminal proof failures reach the anomaly handler before the existing stop, without publishing.
do
    local monitored_epoch = evmu.bint(1) << 80
    local observed = { head = 4, hash = "block4", tip = 8, tip_hash = "block8", ready = true }
    local function new_checker(kind)
        local reports, submissions = {}, 0
        local checking = bridge.new({
            geometry = geometry,
            budgets = budgets,
            epoch = monitored_epoch,
            root = "root",
            factory = "factory",
            consensus = "consensus",
            chain = {
                head = function()
                    return observed.tip
                end,
                is_canonical = function()
                    return true
                end,
            },
            abi = {
                calldata = function()
                    return "0x"
                end,
            },
            player = { event_handler = {} },
            reporter = new_reporter(reports),
            signer = { address = "alice" },
            label = "proof",
            transactions = {
                pending = function() end,
                receipt = function() end,
                submit = function()
                    submissions = submissions + 1
                    return { published = true }
                end,
            },
        })
        local work = {
            key = "proof-job",
            kind = kind,
            context = { address = "root" },
            event = { log = { blockHash = "block4", logIndex = "0x0" } },
            first = 0,
            last = 20,
        }
        function checking.refresh()
            return observed
        end
        function checking.jobs()
            return { work }
        end
        return checking, work, reports, function()
            return submissions
        end
    end
    local machine <close> = cartesi.machine({ ram = { length = 4096 } })
    machine:write_reg("iflags_Y", 1)
    machine:write_reg(
        "htif_tohost",
        (cartesi.HTIF_DEV_YIELD << 56)
            | (cartesi.HTIF_YIELD_CMD_MANUAL << 48)
            | (cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED << 32)
    )
    local response = {}
    local word_size = 1 << cartesi.HASH_TREE_LOG2_WORD_SIZE
    for name, address in pairs({
        iflags_y = cartesi.machine:get_reg_address("iflags_Y"),
        htif_tohost = cartesi.machine:get_reg_address("htif_tohost"),
        tx_buffer = cartesi.AR_CMIO_TX_BUFFER_START,
    }) do
        address = address & ~(word_size - 1)
        response[name .. "_data"] = machine:read_memory(address, word_size)
        response[name .. "_proof"] = machine:get_proof(address, cartesi.HASH_TREE_LOG2_WORD_SIZE)
    end
    local final_state = cartesi.tohex(machine:get_root_hash())
    for _, valid in ipairs({ false, true }) do
        -- A genuine proof offered against a different winning state must still be rejected.
        for _ = 1, 2 do -- A fresh bridge reports again after restart.
            local checking, _, reports, submissions = new_checker("stageTournamentResult")
            checking.claims.root = { final_state = valid and final_state or hash }
            checking.player.event_handler.prove_outputs_merkle_root = function()
                return response
            end
            checking:tick()
            if valid then
                assert(
                    submissions() == 1 and #reports == 0 and not checking.terminal,
                    "valid staging was reported or stopped"
                )
            else
                assert(submissions() == 0 and checking.terminal:find("machine word proof root mismatch", 1, true))
                assert(
                    #reports == 1 and reports[1].kind == "staging_proof_failed",
                    "staging failure bypassed the handler"
                )
                assert(
                    reports[1].tournament == "root"
                        and reports[1].error:find("machine word proof root mismatch", 1, true)
                        and reports[1].message:find("at epoch 7, tournament root: ", 1, true)
                        and reports[1].message:find(reports[1].error, 1, true),
                    "staging failure lacks its context"
                )
                checking:tick()
                assert(#reports == 1 and submissions() == 0, "terminal staging failure repeated or published")
            end
        end
    end
    for _, native_valid in ipairs({ false, true }) do
        for _, solidity_valid in ipairs({ false, true }) do
            for _ = 1, 2 do -- A new process must not inherit suppression of a fatal report.
                local checking, work, reports, submissions = new_checker("winLeafMatch")
                checking.prepared[work.key] = {
                    signer = checking.signer,
                    to = "root",
                    data = "0x",
                    proof_check = { valid = native_valid, expected = "expected hash", obtained = "native result" },
                }
                function checking.chain.simulate(_, _, _, _, _, block)
                    assert(block.blockHash == observed.hash and block.requireCanonical)
                    if solidity_valid then
                        return "0x"
                    end
                    return nil, { code = 3, message = "proof rejected" }
                end
                for _ = 1, 2 do
                    local ok, err = pcall(checking.attempt, checking, work, observed)
                    if native_valid == solidity_valid then
                        assert(ok and #reports == 0, "agreement was reported as a verification mismatch")
                    else
                        assert(
                            not ok
                                and tostring(err):find("native and Solidity transition verification disagree", 1, true),
                            "verification disagreement did not stop"
                        )
                        local report = reports[1]
                        assert(
                            #reports == 1 and report.kind == "transition_verification_mismatch",
                            "verification disagreement bypassed the handler or repeated"
                        )
                        assert(
                            report.tournament == "root"
                                and report.block_hash == "block4"
                                and report.native_accepted == native_valid
                                and report.solidity_accepted == solidity_valid
                                and report.expected_final_state_hash == "expected hash"
                                and report.obtained_final_state_hash == "native result",
                            "verification report lacks its fields"
                        )
                        for _, text in ipairs({
                            "at epoch 7, tournament root: ",
                            "block4",
                            "expected hash",
                            "native result",
                        }) do
                            assert(reports[1].message:find(text, 1, true), "verification report omitted context")
                        end
                    end
                end
                assert(
                    submissions() == (native_valid and solidity_valid and 2 or 0),
                    "an unverified proof was published"
                )
            end
        end
    end
    -- An RPC failure or reorganized simulation is not evidence of verifier disagreement.
    for _, fault in ipairs({ "rpc", "reorg" }) do
        local checking, work, reports, submissions = new_checker("winLeafMatch")
        checking.prepared[work.key] =
            { signer = checking.signer, to = "root", data = "0x", proof_check = { valid = true } }
        function checking.chain.simulate()
            return nil, { code = fault == "rpc" and -32000 or 3 }
        end
        function checking.chain.is_canonical()
            return fault ~= "reorg"
        end
        local ok, result = pcall(checking.attempt, checking, work, observed)
        if fault == "rpc" then
            assert(not ok and tostring(result):find("proof simulation RPC failure", 1, true))
        else
            assert(ok and result == nil, "an orphaned simulation was used")
        end
        assert(#reports == 0 and submissions() == 0, "an RPC failure or reorg produced a mismatch or publication")
    end
end

-- A transaction the player cannot publish is reported once each time the reason changes.
do
    local reports = {}
    local client = bridge.new({
        geometry = geometry,
        budgets = budgets,
        chain = {},
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = new_reporter(reports),
        signer = { address = "alice" },
        label = "blocked",
        transactions = {},
    })
    local short = { blocked = "insufficient_funds", nonce = 3, needed = "10", available = "1" }
    client:report_blocked(short)
    client:report_blocked(short)
    client:report_blocked({ blocked = "fee_ceiling", nonce = 3 })
    client:report_blocked({ published = true })
    client:report_blocked(short)
    assert(
        #reports == 3
            and reports[1].kind == "insufficient_funds"
            and reports[1].nonce == 3
            and reports[1].needed == "10"
            and reports[1].available == "1"
            and reports[1].message == "at epoch 7: nonce 3: needs 10 wei, has 1 wei"
            and reports[2].kind == "fee_ceiling"
            and reports[2].message == "at epoch 7: nonce 3"
            and reports[3].kind == "insufficient_funds",
        "blocked transactions were not reported once per change"
    )
end

-- Pending actions are revalidated on every observation, including when no new
-- action can be prepared. A failed replacement cannot strand obsolete work.
do
    local signer = { address = "alice" }
    local observed = { head = 4, hash = "block4", tip = 8, tip_hash = "block8", ready = true, order = {}, events = {} }
    local pending = { job = "live" }
    local calls = {}
    local jobs = {}
    local publisher = {
        receipt = function() end,
        -- The journal belongs to the bridge's signer, alice
        pending = function()
            return pending
        end,
        submit = function(_, intent)
            calls[#calls + 1] = intent and intent.key or "cancel"
            if not intent then
                return { published = true }
            end
            if intent.key == "live" then
                return { waiting = true }
            end
            return { rejected = { code = 3, message = "replacement is already done at the live tip" } }
        end,
    }
    local client = bridge.new({
        geometry = geometry,
        budgets = budgets,
        chain = {
            head = function()
                return observed.tip, observed.tip_hash
            end,
            is_canonical = function()
                return true
            end,
        },
        transactions = publisher,
        abi = {},
        root = "root",
        factory = "factory",
        consensus = "consensus",
        player = {},
        reporter = {},
        signer = signer,
        label = "pending",
    })
    function client.observe()
        return observed
    end
    function client.jobs()
        return jobs
    end
    function client.prepare()
        return { signer = signer, to = "root", data = "0x" }
    end
    local function job(key)
        return {
            key = key,
            kind = key,
            first = 0,
            last = 10,
            context = { address = "root" },
            event = { log = { blockHash = "block4", logIndex = "0x0" } },
        }
    end
    jobs = { job("other"), job("live") }
    client:tick()
    assert(table.concat(calls, ",") == "live", "pending work oscillated between eligible jobs")
    jobs = { job("other") }
    client:tick()
    assert(calls[#calls] == "other")
    client:tick()
    assert(calls[#calls] == "cancel", "failed replacement stranded obsolete work")
    calls = {}
    jobs = { job("live") }
    jobs[1].last = 9
    client:tick()
    assert(table.concat(calls, ",") == "cancel", "expired pending work was not canceled")

    -- A waiting attempt can discover a new head. Do not apply cancellation
    -- decisions made before that observation to its replacement branch.
    calls = {}
    jobs = { job("other") }
    function client.prepare()
        observed = { head = 5, hash = "block5", tip = 9, tip_hash = "block9", ready = true, order = {}, events = {} }
        return { signer = signer, to = "root", data = "0x" }
    end
    client.prepared, client.rejected = {}, {}
    function publisher.submit(_, intent)
        calls[#calls + 1] = intent and intent.key or "cancel"
        return { waiting = true }
    end
    jobs[1].last = 20
    client:tick()
    assert(table.concat(calls, ",") == "other", "head change reused obsolete cancellation decisions")
end

-- Every epoch's bridge shares the signer's nonce. A settled epoch's bridge, idle or with a bond recovery
-- due, leaves the live epoch's pending transaction alone, and the live epoch keeps working on it.
do
    local signer = { address = "alice" }
    local observed = { head = 4, hash = "block4", tip = 8, tip_hash = "block8", ready = true, order = {}, events = {} }
    local pending = { job = "join", context = { epoch = "1" } }
    local calls, receipts = {}, {}
    local publisher = {
        receipt = function(_, key)
            return receipts[key]
        end,
        pending = function()
            return pending
        end,
        submit = function(_, intent)
            calls[#calls + 1] = intent and intent.key or "cancel"
            return { waiting = true }
        end,
    }
    local function new_client(epoch_number, keys, lasts)
        local client = bridge.new({
            geometry = geometry,
            budgets = budgets,
            chain = {
                head = function()
                    return observed.tip, observed.tip_hash
                end,
                is_canonical = function()
                    return true
                end,
            },
            transactions = publisher,
            abi = {},
            root = "root",
            factory = "factory",
            consensus = "consensus",
            player = {},
            reporter = {},
            signer = signer,
            label = "epoch " .. epoch_number,
            epoch = epoch_number,
        })
        function client.refresh()
            return observed
        end
        function client.jobs()
            local jobs = {}
            for _, key in ipairs(keys) do
                jobs[#jobs + 1] = {
                    key = key,
                    kind = key,
                    first = 0,
                    last = lasts and lasts[key] or math.maxinteger,
                    context = { address = "root" },
                    event = { log = { blockHash = "block4", logIndex = "0x0" } },
                }
            end
            return jobs
        end
        function client.prepare()
            return { signer = signer, to = "root", data = "0x" }
        end
        return client
    end
    new_client(0, {}):tick()
    assert(#calls == 0, "an idle settled epoch replaced the live epoch's transaction")
    new_client(0, { "recover" }):tick()
    assert(#calls == 0, "a settled epoch's recovery replaced the live epoch's transaction")
    new_client(1, { "join" }):tick()
    assert(table.concat(calls, ",") == "join", "the live epoch stopped working on its own transaction")
    -- A live epoch's move outbids a pending recovery of a settled epoch or of its own epoch.
    -- The submission only waits, so cancelling the recovery would add a cancel to calls.
    calls = {}
    pending = { job = "recover", context = { epoch = "0" } }
    new_client(1, { "advance" }, { advance = 20 }):tick()
    assert(table.concat(calls, ",") == "advance", "a settled epoch's recovery held back the live epoch's move")
    calls = {}
    pending = { job = "recover", context = { epoch = "1" } }
    new_client(1, { "recover", "advance" }, { advance = 20 }):tick()
    assert(table.concat(calls, ",") == "advance", "a pending recovery held back its own epoch's move")
    -- A settled epoch's recovery does not outbid the live epoch's pending move. A move outbids a pending
    -- recovery whose stored window end reads back as 2^63.
    calls = {}
    pending = { job = "advance", last = 20, context = { epoch = "1" } }
    new_client(0, { "recover" }):tick()
    assert(#calls == 0, "a settled epoch's recovery replaced the live epoch's move")
    pending = { job = "recover", last = 2.0 ^ 63, context = { epoch = "0" } }
    new_client(1, { "advance" }, { advance = 20 }):tick()
    assert(table.concat(calls, ",") == "advance", "a recovery stored without a window end held back a move")
    -- A move mined after the observed head, or rejected at this tip, cannot be submitted, so it does not
    -- keep a later move from outbidding a pending recovery of its own epoch or of a settled epoch.
    receipts.mined = { blockNumber = "0x6" }
    for _, epoch_number in ipairs({ "1", "0" }) do
        calls = {}
        pending = { job = "recover", context = { epoch = epoch_number } }
        new_client(1, { "recover", "mined", "advance" }, { mined = 10, advance = 20 }):tick()
        assert(table.concat(calls, ",") == "advance", "a move awaiting observation held back a later move")
    end
    receipts.mined = nil
    calls = {}
    pending = { job = "recover", context = { epoch = "1" } }
    local client = new_client(1, { "recover", "mined", "advance" }, { mined = 10, advance = 20 })
    client.rejected.mined = observed.tip_hash
    client:tick()
    assert(table.concat(calls, ",") == "advance", "a move rejected at this tip held back a later move")
end

-- Missing sentry claims use the registry and epoch bitmap at the observed block,
-- including votes made before address rotation. Nothing is reported from partial reads.
-- The claims are overdue once the backlog blocks and the response budget of level 0
-- have passed since the seal became final, whether or not the epoch is staged.
do
    local monitored_epoch = evmu.bint(1) << 80
    local addresses = { "0x" .. string.rep("11", 20), "0x" .. string.rep("22", 20) }
    local replacement = "0x" .. string.rep("33", 20)
    -- The finalized block is lag blocks behind the tip
    local state =
        { head = 12, tip = 16, lag = 14, branch = "", votes = {}, addresses = { table.unpack(addresses) }, calls = 0 }
    local function new_monitor(backlog)
        local anomalies = {}
        local chain = {
            head = function(_, policy)
                if policy == "finalized" then
                    -- A node that answers the finalized block past the tip gives no head
                    if state.finalized_past_tip then
                        return nil
                    end
                    local finalized = state.tip - state.lag
                    return finalized, "block" .. finalized .. state.branch, state.tip, "tip"
                end
                return state.head, "block" .. state.head .. state.branch, state.tip, "tip"
            end,
            is_canonical = function(_, number, block_hash)
                return not (state.reorg_during_read and state.calls > 0)
                    and block_hash == "block" .. number .. state.branch
            end,
            logs = function(_, requested, last, first)
                local result = {}
                local function add(address, number, index, decoded)
                    if number < first or number > last then
                        return
                    end
                    local item = {
                        address = address,
                        blockNumber = string.format("0x%x", number),
                        blockHash = "block" .. number .. state.branch,
                        logIndex = string.format("0x%x", index),
                        removed = false,
                        event = decoded,
                    }
                    decoded.address, decoded.log = address, item
                    result[#result + 1] = item
                end
                for _, address in ipairs(type(requested) == "table" and requested or { requested }) do
                    if address == "factory" then
                        add(address, 1, 0, {
                            name = "TournamentCreated",
                            tournament = "root",
                            bondValue = 1,
                            descriptor = { initialHash = hash, baseCycle = evmu.bint(0) },
                        })
                    elseif address == "consensus" then
                        add(address, 1, 1, {
                            name = "EpochSealed",
                            tournament = "root",
                            initialMachineStateHash = hash,
                            epochNumber = monitored_epoch,
                        })
                        if not state.unstaged then
                            add(address, 10, 0, { name = "EpochStaged", epochNumber = monitored_epoch })
                        end
                        if state.settled then
                            add(
                                address,
                                14,
                                0,
                                { name = "EpochSealed", tournament = "next", epochNumber = monitored_epoch + 1 }
                            )
                        end
                    end
                end
                return result
            end,
            call = function(_, address, data, block)
                assert(address == "consensus")
                assert(block.blockHash == "block" .. state.head .. state.branch and block.requireCanonical)
                -- Whether the sentries agree with the staged result only schedules acceptance, which this test
                -- does not check, so the read is not counted
                if data.name == "canAcceptStagedTournamentResult" then
                    return cartesi.tohex(
                        evmu.encode_abi(
                            "(bool,bool,bool,uint256,bytes32,bytes32)",
                            { true, false, false, monitored_epoch, hash, hash }
                        )
                    )
                end
                state.calls = state.calls + 1
                local name, arguments = data.name, data.arguments
                if name == "getNumberOfSentries" then
                    assert(#arguments == 0)
                    return cartesi.tohex(evmu.encode_abi("(uint256)", { #state.addresses }))
                elseif name == "hasSentryClaimedInEpoch" then
                    assert(arguments[1] == monitored_epoch, "epoch was narrowed to a Lua integer")
                    local id = arguments[2]
                    assert(id >= 1 and id <= #state.addresses)
                    if state.fail and id == 2 then
                        return nil, "sentry read failed"
                    end
                    return cartesi.tohex(evmu.encode_abi("(bool)", { state.votes[id] or false }))
                end
                assert(name == "getSentryById")
                return cartesi.tohex(evmu.encode_abi("(address)", { assert(state.addresses[arguments[1]]) }))
            end,
        }
        local monitor = bridge.new_sentinel({
            geometry = geometry,
            budgets = { [0] = { commitment = 5, response = 1 }, [1] = { commitment = 5, response = 1 } },
            chain = chain,
            abi = {
                event = function(_, item)
                    return item.event
                end,
                calldata = function(_, name, arguments)
                    return { name = name, arguments = arguments }
                end,
            },
            root = "root",
            factory = "factory",
            consensus = "consensus",
            epoch = monitored_epoch,
            initial_hash = hash,
            seal_block = 1,
            seal_hash = "block1",
            backlog_blocks = backlog or 2,
            label = "sentinel",
            player = {},
            reporter = new_reporter(anomalies),
        })
        -- Isolate monitoring from local computation and the validator's transaction jobs.
        function monitor.update_claims()
            return false
        end
        function monitor.jobs()
            return {}
        end
        return monitor, anomalies
    end
    local monitor, anomalies = new_monitor()
    -- Without the finality lag, the observation is rejected and read again at the next pass
    state.finalized_past_tip = true
    assert(not monitor:observe(), "an observation without the finality lag was accepted")
    state.finalized_past_tip = nil
    local _, _, next_block = monitor:watch()
    -- The seal at block 1 became final at block 15, so the claims are overdue once the observed head, 4 blocks
    -- behind the tip, reaches block 15 + 2 + 1
    assert(
        next_block == 22 and #anomalies == 0 and state.calls == 0,
        "the claims were read before the observed head reached the overdue block"
    )
    state.head, state.tip = 18, 22
    monitor:watch()
    assert(#anomalies == 2, "missing claims were not reported at the threshold")
    for id, anomaly in ipairs(anomalies) do
        assert(anomaly.kind == "sentry_claim_missing")
        assert(
            anomaly.sentry_address == addresses[id]
                and anomaly.sentry_id == id
                and anomaly.message:find("at epoch 7: sentry " .. addresses[id], 1, true)
        )
    end
    monitor:watch()
    state.addresses[1] = replacement
    monitor:watch()
    assert(#anomalies == 2, "a repeat observation or rotation repeated a missing claim")
    local restarted, restarted_reports = new_monitor()
    restarted:watch()
    assert(
        #restarted_reports == 2 and restarted_reports[1].message:find(replacement, 1, true),
        "restart did not report the current sentry address"
    )
    state.votes[1] = true
    local partial = assert(monitor:watch())
    assert(
        #partial.missing_sentry_claims == 1 and partial.missing_sentry_claims[1].id == 2,
        "one sentry's vote hid another sentry's missing claim"
    )
    state.votes[2] = true
    local late = assert(monitor:watch())
    assert(#late.missing_sentry_claims == 0 and #anomalies == 2, "late votes remained missing")
    state.addresses[2] = addresses[1]
    local rotated, rotated_reports = new_monitor()
    rotated:watch()
    assert(#rotated_reports == 0, "rotation discarded a vote made under the old address")
    state.votes = {}
    monitor:watch()
    assert(#anomalies == 2, "a sentry's missing claim was reported twice")
    state.head, state.tip, state.settled = 18, 22, true
    state.calls = 0
    local settled, settled_reports = new_monitor()
    settled:watch()
    assert(#settled_reports == 0 and state.calls == 0, "settled epochs still expected sentry claims")
    state.settled, state.unstaged = false, true
    local unstaged, unstaged_reports = new_monitor()
    unstaged:watch()
    assert(#unstaged_reports == 2, "an unstaged epoch did not expect sentry claims")
    state.unstaged, state.addresses, state.calls = false, {}, 0
    local empty, empty_reports = new_monitor()
    empty:watch()
    assert(#empty_reports == 0 and state.calls == 1, "an empty registry produced missing claims")
    state.addresses, state.fail = addresses, true
    local failing, failed_reports = new_monitor()
    local ok, err = pcall(failing.watch, failing)
    assert(not ok and tostring(err):find("sentry read failed", 1, true))
    assert(#failed_reports == 0, "a failed read reported a partial set of missing claims")
    state.fail = false
    failing:watch()
    assert(#failed_reports == 2, "a failed read prevented reporting after recovery")
    state.calls, state.reorg_during_read = 0, true
    local reorganized, reorg_reports = new_monitor()
    assert(
        reorganized:watch() == nil and #reorg_reports == 0,
        "an observation reorganized during sentry reads produced reports"
    )
    state.reorg_during_read = false
    reorganized:watch()
    assert(#reorg_reports == 2, "a rejected observation prevented reporting after recovery")
    -- Before the seal is final, the claims are due from the seal's block plus the current finality lag
    state.head, state.tip, state.lag, state.calls = 12, 16, 30, 0
    local unfinal, unfinal_reports = new_monitor()
    local _, _, unfinal_next = unfinal:watch()
    assert(
        unfinal_next == 38 and #unfinal_reports == 0 and state.calls == 0,
        "claims were expected before the seal was final"
    )
    state.lag = 14
    local immediate, immediate_reports = new_monitor(0)
    state.head, state.tip = 16, 20
    immediate:watch()
    assert(#immediate_reports == 2, "zero backlog blocks did not report one response budget after finality")
end

print("PRT bridge encoding, scheduling, input streaming, and process-boundary tests passed.")
