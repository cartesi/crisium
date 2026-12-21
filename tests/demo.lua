-- Stream both fixture epochs through Dave, preserving normal empty epoch zero.
local cartesi = require("cartesi")
local fs = require("cartesi.filesystem")
local util = require("cartesi.util")
local json = require("dkjson")
local command = require("crisium.command")
local rpc_client = require("crisium.rpc")
local eth = require("crisium.ethereum")
local socket = require("socket")
local http = require("socket.http")
local ltn12 = require("ltn12")
local prt = require("crisium.player")
local bridge = require("crisium.bridge")
local initial_hash = assert(arg[1], "missing template hash")
assert(#cartesi.fromhex(initial_hash) == 32, "invalid template hash")
-- Smoke mode plays the honest player alone. Disputes mode adds the adversaries.
local mode = arg[2] or "disputes"
assert(mode == "smoke" or mode == "disputes", "unknown mode: " .. mode)
local rpc_url = os.getenv("PRT_RPC_URL") or "http://127.0.0.1:8545"
local chain = rpc_client.new(rpc_url)
-- Mining is the orchestrator's own request and may take as long as the node needs.
local miner = rpc_client.new(rpc_url, false)
local input_policy = rpc_client.policy(os.getenv("PRT_INPUT_CONFIRMATIONS") or "8")
local dispute_policy = rpc_client.policy(os.getenv("PRT_DISPUTE_CONFIRMATIONS") or "4")
local test_reorg = os.getenv("PRT_TEST_REORG") == "yes"
local test_restart = os.getenv("PRT_TEST_RESTART") == "yes"
-- With PRT_TEST_SENTINEL set to a drill, the honest side fails on purpose, and the run succeeds once the
-- sentinel reports the drill's anomaly kinds.
local test_sentinel = os.getenv("PRT_TEST_SENTINEL") or "no"
local sentinel_drills = {
    no = {},
    ["stop-honest"] = { "action_overdue", "deadline_near", "missed_deadline" },
    ["stop-cleanup"] = { "stalled_action" },
}
local expected_reports = assert(sentinel_drills[test_sentinel], "unknown sentinel drill: " .. test_sentinel)
assert(test_sentinel ~= "stop-honest" or mode ~= "smoke", "stop-honest needs an opponent, so it needs disputes")

-- Each block's timestamp is its parent's plus 12 seconds, however long the host takes, and Anvil derives
-- prevRandao from the chain. After the deployment, the chain mines only when the demo asks, so the
-- transactions sent between two blocks go into the next one. Anvil orders a block by fee, and every player
-- and the demo's inputs pay a different priority fee, so a run repeats exactly.
assert(miner:rpc("anvil_setBlockTimestampInterval", { 12 }))
local deploy = require("deploy")
-- Each player signs with the same account in every epoch, so its journal follows one account.
local SIGNER_INDICES = {
    vandal = 1,
    tamperer = 2,
    fabulist = 3,
    ["no-rollback"] = 4,
    forger = 5,
    honest = 6,
    vandal_1 = 7,
    vandal_2 = 8,
}
-- The account of every player, and the player each account belongs to.
local signer = deploy.signer
local signers, labels = {}, {}
for label, index in pairs(SIGNER_INDICES) do
    signers[label] = signer(index)
    labels[signers[label].address] = label
end
-- The honest validator is the application's only sentry, so every epoch it settles needs its sentry claim, and
-- the sentinel expects it
local deployment = deploy.deploy(chain, initial_hash, { signers.honest.address })
assert(miner:rpc("evm_setAutomine", { false }))
local deployer, abi = deployment.deployer, deployment.abi
local factory, input_box = deployment.factory, deployment.input_box
local app, consensus, staging_period = deployment.app, deployment.consensus, deployment.staging_period
fs.write_file(
    json.encode({
        factory = factory,
        input_box = input_box,
        app = app,
        consensus = consensus,
        initial_hash = initial_hash,
        uarch_pristine_hash = deployment.uarch_pristine_hash,
        input_policy = input_policy,
        dispute_policy = dispute_policy,
    }, { indent = true }),
    "deployment.json"
)
-- checkpoints/epoch-N/ holds the machine every player starts epoch N from. The honest player stores epoch 0's
-- from the template, in the stored machine named after its hash, and each next one at its seal.
local function get_checkpoint_directory(number)
    return "checkpoints/epoch-" .. number
end

-- Every player runs as its own process, with the first epoch it plays. A scripted adversary replaces
-- the honest player with its module in crisium.adversary. The adversaries play the fixture epochs and
-- leave the cleanup transactions to the honest player.
local players = { { label = "honest", first_epoch = 0 } }
if mode ~= "smoke" then
    for _, player in ipairs({
        { label = "vandal", player = "crisium.adversary.vandal" },
        {
            label = "tamperer",
            player = "crisium.adversary.tamperer:2:" .. (fs.read_file("input-2-notice"):gsub(" ", ":")) .. ":42",
        },
        { label = "fabulist", player = "crisium.adversary.fabulist:2:forged-input-2.bin" },
        { label = "forger", player = "crisium.adversary.forger:2:forged-input-2.bin" },
        -- Claims the state a rejected input leaves, so it disputes the rejection
        { label = "no-rollback", player = "crisium.adversary.no-rollback" },
        { label = "vandal_1", player = "crisium.adversary.vandal" },
        { label = "vandal_2", player = "crisium.adversary.vandal" },
    }) do
        player.first_epoch, player.cleanup = 1, "no"
        players[#players + 1] = player
    end
end
-- A sentinel signs nothing. It watches every epoch and reports the adversaries' conflicting claims.
players[#players + 1] = { label = "sentinel", mode = "sentinel", first_epoch = 0 }
-- Without the honest player's cleanup, nobody accepts a staged result
if test_sentinel == "stop-cleanup" then
    players[1].cleanup = "no"
end

-- Each player keeps its state in players/<label>/ and runs under a supervisor that relaunches it
-- when it exits. Stopping the supervisors stops the players.
local crisium_directory = assert(os.getenv("CRISIUM_DIR"), "missing CRISIUM_DIR")
local supervisors = {}
-- A process may already be gone when it is killed
local try_kill = util.protect(function(...)
    return command.run({ "kill", ... })
end)
local function stop_players()
    for _, pid in ipairs(supervisors) do
        try_kill(pid)
    end
end
local _ <close> = setmetatable({}, { __close = stop_players })
local function read_pid(player)
    local path = "players/" .. player.label .. "/pid"
    return fs.exists(path) and fs.read_file(path):gsub("%s+$", "") or nil
end
-- Every player connects to the demo's Unix-domain socket, names itself, and sends its status after every
-- pass. Statuses are progress reports, not run artifacts, so the socket lives in the container's own
-- filesystem.
local status_path = fs.create_temporary_directory(os.getenv("TMPDIR") or "/tmp", "cartesi-prt-") .. "/status"
local status_server = assert(require("socket.unix").stream())
assert(status_server:bind(status_path))
assert(status_server:listen(#players))
status_server:settimeout(0)
-- Every player also answers health checks on a port of its own. The system picks the ports among the free ones,
-- and the probes that hold them stay open until every port is picked, so no two players get the same port.
do
    local probes = {}
    for _, player in ipairs(players) do
        local probe = assert(socket.bind("127.0.0.1", 0))
        probes[#probes + 1] = probe
        player.port = select(2, probe:getsockname())
    end
    for _, probe in ipairs(probes) do
        probe:close()
    end
end
fs.create_directory("players")
for index, player in ipairs(players) do
    local directory = "players/" .. player.label
    fs.create_directory(directory)
    -- A sentinel computes its own checkpoints, from the template on, as one without a validator would
    local checkpoints = player.mode == "sentinel" and directory .. "/checkpoints" or "checkpoints"
    local arguments = {
        "--mode=" .. (player.mode or "validator"),
        "--rpc=" .. rpc_url,
        "--application=" .. app,
        "--state=" .. directory,
        "--checkpoints=" .. checkpoints,
        "--template=" .. initial_hash,
        "--dave=" .. deploy.dave_directory,
        "--label=" .. player.label,
        "--first-epoch=" .. player.first_epoch,
        "--cleanup=" .. (player.cleanup or "yes"),
        "--input-policy=" .. tostring(input_policy),
        "--dispute-policy=" .. tostring(dispute_policy),
        "--status-socket=" .. status_path,
        "--health-check-address=127.0.0.1:" .. player.port,
        "--ws=" .. rpc_url:gsub("^http", "ws"),
    }
    if player.mode ~= "sentinel" then
        -- The honest validator signs with the mnemonic the wallets come from, and the others with their
        -- keystores, so both kinds of account sign disputes.
        local wallet_index = assert(SIGNER_INDICES[player.label], "player has no account")
        local account = player.label == "honest"
                and { "--mnemonic=wallets/mnemonic", "--mnemonic-index=" .. wallet_index }
            or { "--keystore=wallets/player-" .. wallet_index, "--password-file=wallets/password" }
        table.move(account, 1, 2, #arguments + 1, arguments)
        table.move({
            "--bump-blocks=" .. (os.getenv("PRT_FEE_BUMP_BLOCKS") or "3"),
            "--bump-percent=" .. (os.getenv("PRT_FEE_BUMP_PERCENT") or "15"),
            "--max-fee=" .. (os.getenv("PRT_MAX_FEE_PER_GAS") or "100000000000"),
            -- Above Anvil's suggested 1 gwei, which the demo's inputs pay, by the player's own amount
            "--min-priority-fee=" .. (1000000000 + index),
            "--max-priority-fee=" .. (os.getenv("PRT_MAX_PRIORITY_FEE_PER_GAS") or "10000000000"),
        }, 1, 5, #arguments + 1, arguments)
        if player.player then
            arguments[#arguments + 1] = "--player=" .. player.player
        end
        -- Every validator would claim as a sentry, but only the honest one is registered, so the others claim
        -- nothing
        arguments[#arguments + 1] = "--sentry"
    end
    local supervisor = command.run({
        "sh",
        "-c",
        '"$@" > "$0" 2>&1 < /dev/null & echo $!',
        directory .. "/log.txt",
        "bash",
        crisium_directory .. "/src/crisium-avert.sh",
        directory .. "/pid",
        "lua5.4",
        crisium_directory .. "/src/crisium.lua",
        table.unpack(arguments),
    })
    supervisors[#supervisors + 1] = supervisor:gsub("%s+$", "")
end

-- The connection of each running player, the player of each connection, and the last status each running
-- player sent. A player is relaunched only if it exits, which closes its connection and fails the run, so
-- the demo drops a connection itself before it kills that player.
local connections, connection_labels, statuses_by_label, stopped = {}, {}, {}, {}
local function drop_connection(label)
    local connection = connections[label]
    if connection then
        connection:close()
        connections[label], connection_labels[connection], statuses_by_label[label] = nil, nil, nil
    end
end

-- Lines arrive whole, since each player sends each of them at once
local STATUS_LINE_TIMEOUT = 10

-- Accepts new connections and reads the lines that arrive within the timeout. The first line of a
-- connection names its player, and each later line is that player's latest status.
local function receive_statuses(timeout)
    local sockets = { status_server }
    for connection in pairs(connection_labels) do
        sockets[#sockets + 1] = connection
    end
    for _, ready in ipairs((socket.select(sockets, nil, timeout))) do
        if ready == status_server then
            local connection = status_server:accept()
            if connection then
                connection:settimeout(STATUS_LINE_TIMEOUT)
                connection_labels[connection] = false
            end
        else
            local line, err = ready:receive("*l")
            local label = connection_labels[ready]
            assert(line or err == "closed", "status read failed: " .. tostring(err))
            assert(line, tostring(label or "a player") .. " exited; see players/" .. tostring(label) .. "/log.txt")
            local message = assert(json.decode(line))
            if not label then
                label = message.label
                assert(not connections[label], label .. " connected twice")
                connections[label], connection_labels[ready] = ready, label
            else
                assert(not message.terminal, label .. ": " .. tostring(message.terminal))
                statuses_by_label[label] = message
            end
        end
    end
end

-- How long the demo waits for an answer to a single health check
local HEALTH_CHECK_TIMEOUT = 0.5

-- The code of the player's answer to a health check of the path, or nil if it does not answer in time
local function check_health(player, path)
    local _, code = http.request({
        url = "http://127.0.0.1:" .. player.port .. path,
        sink = ltn12.sink.null(),
        create = function()
            local tcp = socket.tcp()
            tcp:settimeout(HEALTH_CHECK_TIMEOUT)
            return tcp
        end,
    })
    return math.type(code) == "integer" and code or nil
end

-- Only the demo mines, so the tip stays put while it waits
local STATUS_TIMEOUT = 600

-- How often the slow health check sends another header line, much more often than the player's timeout for the
-- whole request
local SLOW_HEADER_INTERVAL = 0.2

-- A player drops a health check whose request does not arrive whole in time, without an answer, however often
-- its lines arrive
local function check_slow_health_check(player, deadline)
    local client = assert(socket.connect("127.0.0.1", player.port))
    client:settimeout(SLOW_HEADER_INTERVAL)
    assert(client:send("GET /livez HTTP/1.1\r\n"))
    local count, err = 0, "timeout"
    while err == "timeout" do
        assert(socket.gettime() < deadline, "the sentinel does not drop a slow health check")
        count = count + 1
        local answer
        if client:send("X-Slow: " .. count .. "\r\n") then
            answer, err = client:receive(1)
        else
            err = "closed"
        end
        assert(not answer, "the sentinel answered a health check that did not arrive whole")
    end
    client:close()
end

-- A player answers /livez with 200, and an unknown path with 404, and drops a slow health check. The sentinel,
-- which no drill stops, is checked once, when every player first follows the chain. It answers between its
-- turns, so a check that times out is repeated.
local health_paths_checked = false
local function check_health_paths()
    local sentinel = players[#players]
    local deadline = socket.gettime() + STATUS_TIMEOUT
    check_slow_health_check(sentinel, deadline)
    for path, expected in pairs({ ["/livez"] = 200, ["/unknown"] = 404 }) do
        local code = check_health(sentinel, path)
        while not code do
            assert(socket.gettime() < deadline, "the sentinel does not answer health checks")
            code = check_health(sentinel, path)
        end
        assert(code == expected, path .. " answered " .. code .. " instead of " .. expected)
    end
    health_paths_checked = true
end

-- Waits until every player has passed over the current tip without publishing. It returns their
-- statuses and the earliest block any of them needs. It fails when a player exits, or when some player
-- has not passed the tip within the timeout.
local function await_players()
    local _, tip_hash = chain:head()
    local deadline = socket.gettime() + STATUS_TIMEOUT
    while true do
        local statuses, next_block, waiting = {}, nil, {}
        for _, player in ipairs(players) do
            if not stopped[player.label] then
                local status = statuses_by_label[player.label]
                if not status or status.tip_hash ~= tip_hash or status.published or status.retry then
                    waiting[#waiting + 1] = player.label
                else
                    statuses[player.label] = status
                    if status.next_block then
                        next_block = math.min(next_block or status.next_block, status.next_block)
                    end
                end
            end
        end
        if #waiting == 0 then
            if not health_paths_checked then
                check_health_paths()
            end
            return statuses, next_block
        end
        local remaining = deadline - socket.gettime()
        assert(remaining > 0, "no pass over " .. tip_hash .. " from " .. table.concat(waiting, ", "))
        receive_statuses(remaining)
    end
end

-- With PRT_TEST_RESTART=yes, the honest player is killed once at each restart point, as a crash would
-- end it. Its connection and last status are dropped, so the orchestrator waits for its relaunched process
-- to connect and pass.
local restarts = {}
local function restart_honest(point)
    if not test_restart or restarts[point] then
        return
    end
    local honest = players[1]
    local pid = assert(read_pid(honest), "the honest player has no process")
    drop_connection(honest.label)
    command.run({ "kill", "-9", pid })
    restarts[point] = true
    io.stderr:write("Killed the honest player ", point, ".\n")
    return true
end

-- With PRT_TEST_SENTINEL=stop-honest, the honest player and its supervisor are stopped for good, and the
-- orchestrator no longer waits for it.
-- The tip at which the stop-honest drill stopped the honest player, if it did
local honest_stop_block
local function stop_honest()
    local honest = players[1]
    if test_sentinel ~= "stop-honest" or stopped[honest.label] then
        return
    end
    drop_connection(honest.label)
    try_kill(supervisors[1])
    local pid = read_pid(honest)
    if pid then
        try_kill("-9", pid)
    end
    stopped[honest.label] = true
    honest_stop_block = chain:head()
    io.stderr:write("Stopped the honest player for good.\n")
    return true
end

-- Whether the sentinel has reported every anomaly kind its drill expects. The default anomaly handler
-- prints each anomaly as a line starting with the player's label and the kind.
local function sentinel_drilled()
    if #expected_reports == 0 then
        return false
    end
    local log = fs.read_file("players/sentinel/log.txt")
    for _, kind in ipairs(expected_reports) do
        if not log:find("\nsentinel: " .. kind .. " ", 1, true) and not log:find("^sentinel: " .. kind .. " ") then
            return false
        end
    end
    return true
end

-- How far the players of an epoch are: the fewest of its inputs any of them received, and whether
-- every one of them has seen its seal.
local function get_progress(statuses, number)
    local inputs, sealed = math.huge, true
    for _, player in ipairs(players) do
        if player.first_epoch <= number and not stopped[player.label] then
            local progress = statuses[player.label].epochs[tostring(number)]
            inputs = math.min(inputs, progress and progress.inputs or 0)
            sealed = sealed and progress ~= nil and progress.sealed
        end
    end
    return inputs, sealed
end

-- With PRT_PROFILE=yes, every player times its RPC calls by method, log decoding, each player
-- handler, and its listener polls and bridge ticks, and reports the totals in its status. As each
-- epoch is accepted, the demo prints the time spent since the previous report, summed over the
-- honest player and over the others.
local profiling, reported = os.getenv("PRT_PROFILE") == "yes", {}
local function report_profile(epoch_number, statuses)
    if not profiling then
        return
    end
    local totals, names = {}, {}
    for _, player in ipairs(players) do
        for name, entry in pairs(statuses[player.label].profile or {}) do
            local key = name .. (player.label == "honest" and " honest" or " others")
            local total = totals[key] or { seconds = 0, calls = 0 }
            total.seconds, total.calls = total.seconds + entry.seconds, total.calls + entry.calls
            totals[key] = total
        end
    end
    for name, total in pairs(totals) do
        local previous = reported[name] or { seconds = 0, calls = 0 }
        names[#names + 1] = { name, total.seconds - previous.seconds, total.calls - previous.calls }
    end
    table.sort(names, function(a, b)
        return a[2] > b[2]
    end)
    for _, entry in ipairs(names) do
        io.stderr:write(string.format("Epoch %d profile: %-40s %9.2f s %8d calls\n", epoch_number, table.unpack(entry)))
    end
    reported = totals
end

-- The orchestrator keeps one session per epoch: the inputs it posted and the consensus's seal.
-- Everything else it knows comes from the chain, the checkpoints, and the players' statuses.
local function new_session(number)
    return { epoch = number, inputs = {} }
end

-- The consensus's seal of an epoch.
local function get_seal(number)
    for _, log in ipairs(chain:logs(consensus, (chain:head()))) do
        local event = abi:event(log)
        if event and event.name == "EpochSealed" and eth.small(event.epochNumber) == number then
            return event
        end
    end
end

-- Whether every player's account has nothing pending.
local function accounts_idle()
    for _, account in pairs(signers) do
        local pending = assert(chain:rpc("eth_getTransactionCount", { account.address, "pending" }))
        if pending ~= assert(chain:rpc("eth_getTransactionCount", { account.address, "latest" })) then
            return false
        end
    end
    return true
end

-- The claims that conflict with the honest one, by tournament and commitment, with the honest commitment
-- of their tournament. Every player that computes claims must report each of them.
local conflicts = {}
-- The players that joined a conflicting claim, which every adversary must do, or it tests nothing.
local conflicting_players = {}

-- Checks a settled epoch's dispute in the tournaments that hold the honest claim: the root, whose honest
-- claim is the winner the settlement accepted, and each child tournament of a match the honest claim plays.
-- Any player may join the honest claim first, as the fabulist does at the root, so in a child tournament the
-- honest claim is the winner its bond went to. A join by the honest player's account must be that winner,
-- every other claim must be eliminated or lose, and the players must report each of them against the winner
-- (check_reports). Children of matches between other claims are left to those claims.
local function check_dispute(session, snapshot, winner)
    local root = session.seal.tournament
    -- The winner each tournament paid its bond to. Recovery pays once.
    local paid = {}
    for _, event in ipairs(snapshot.events) do
        if event.name == "BondRecovered" then
            assert(not paid[event.address], "a second bond recovery at " .. event.address)
            paid[event.address] = event.commitment
        end
    end
    assert(paid[root] == winner, "the root's bond did not go to its winner")
    -- A child tournament is created after its parent's claims join, so events in order find every one
    local honest_claims, joins, losers = { [root] = winner }, {}, {}
    for _, event in ipairs(snapshot.events) do
        local honest_claim = honest_claims[event.address]
        if not honest_claim then
            goto continue
        end
        if event.name == "NewInnerTournament" then
            if event.one == honest_claim or event.two == honest_claim then
                local child = event.childTournament
                honest_claims[child] = assert(paid[child], "no bond recovered at " .. child)
            end
        elseif event.name == "CommitmentJoined" then
            joins[#joins + 1] = event
            if labels[event.submitter] == "honest" then
                assert(event.commitment == honest_claim, "the honest player's claim lost at " .. event.address)
            end
        elseif event.name == "MatchDeleted" then
            local winner_side = eth.small(event.winnerCommitment)
            if winner_side ~= 1 then
                losers[event.address .. ":" .. event.one] = true
            end
            if winner_side ~= 2 then
                losers[event.address .. ":" .. event.two] = true
            end
        end
        ::continue::
    end
    for _, event in ipairs(joins) do
        local key = event.address .. ":" .. event.commitment
        local honest_claim = honest_claims[event.address]
        if event.commitment == honest_claim then
            assert(not losers[key], "the honest claim lost at " .. event.address)
        else
            assert(
                losers[key],
                (labels[event.submitter] or event.submitter) .. "'s claim survived at " .. event.address
            )
            conflicts[key:lower()] = honest_claim:lower()
            conflicting_players[labels[event.submitter] or event.submitter] = true
        end
    end
end

-- Checks the anomalies a player reported, which the default anomaly handler prints as lines of the form
-- "<label>: <kind> <message>", where the message starts with where the anomaly occurred. Anomaly kinds are
-- lowercase words joined by underscores. The player must report every conflicting claim, against the honest claim
-- of its tournament, and nothing else. A player reports a claim once per log that joins it and per process, so a
-- reorg or a restart may repeat a report.
local function check_reports(label, repeats)
    local seen = {}
    for line in fs.read_file("players/" .. label .. "/log.txt"):gmatch("[^\n]+") do
        local kind = line:match("^" .. label .. ": ([a-z_]+) ")
        if kind then
            local tournament, observed, computed = line:match(
                ": conflicting_claim at epoch %d+, tournament (0x%x+): (0x%x+) ending in 0x%x+ by 0x%x+, "
                    .. "locally computed (0x%x+) ending in 0x%x+$"
            )
            assert(tournament, label .. " reported an unexpected anomaly: " .. line)
            local key = tournament:lower() .. ":" .. observed:lower()
            assert(conflicts[key], label .. " reported a claim that does not conflict: " .. line)
            assert(conflicts[key] == computed:lower(), label .. " computed another honest claim: " .. line)
            assert(repeats or not seen[key], label .. " repeated a report: " .. line)
            seen[key] = true
        end
    end
    for key in pairs(conflicts) do
        assert(seen[key], label .. " did not report the conflicting claim " .. key)
    end
end

-- A failed mining request is reported with how long it took, whether it raised or the node refused it
local try_mine = util.protect(function(blocks)
    return miner:rpc("anvil_mine", { string.format("0x%x", blocks) })
end)
-- A player can start a pass on any block of a step, since every block's header is pushed to it. A real chain
-- grows by a block or so during a pass, so the demo mines at most this many blocks before the players have
-- observed them: anvil's safe block, which lags the latest by 32, and its finalized block, which lags it by
-- 64, then never pass a tip a player sampled earlier in its pass, and the state of every block it observed
-- stays within the 256 blocks anvil keeps (--prune-history in demo.sh).
local MINING_STEP_BLOCKS = 32

-- The transactions sent since the last block go into a block of their own, so every player observes them before
-- the demo skips ahead. Each caller waits for the players and mines again until it reaches its block. A longer
-- skip goes in steps, and the players observe each one.
local function mine_to(number)
    local tip = chain:head()
    while number > tip do
        local pending = tonumber(assert(chain:rpc("txpool_status", {})).pending)
        local blocks = pending > 0 and 1 or math.min(number - tip, MINING_STEP_BLOCKS)
        local start = socket.gettime()
        local result, failure = try_mine(blocks)
        assert(
            result,
            string.format(
                "mining %d blocks after block %d failed after %.1f s, at %s: %s",
                blocks,
                tip,
                socket.gettime() - start,
                os.date("!%H:%M:%S"),
                tostring(type(failure) == "table" and json.encode(failure) or failure)
            )
        )
        if pending > 0 then
            return
        end
        tip = tip + blocks
        if tip < number then
            await_players()
        end
    end
end

-- Only the disposable-chain harness advances time to satisfy confirmations. It mines straight to
-- the block where an event in a given block has the input policy's depth, and one block at a time
-- under a policy the node decides, such as finalized.
local function get_confirmed_block(block)
    local next_block = chain:head() + 1
    if math.type(input_policy) == "integer" then
        return math.max(block + input_policy, next_block)
    end
    return next_block
end

local function await_inputs(session, count)
    for _ = 1, 1000 do
        local inputs, sealed = get_progress(await_players(), session.epoch)
        assert(not sealed, "input was not processed before sealing")
        if inputs == count then
            if session.epoch == 1 then
                restart_honest("after an input")
            end
            return
        end
        mine_to(get_confirmed_block(session.inputs[count].block))
    end
    error("input observation policy did not advance")
end

local function await_seal(session)
    for _ = 1, 1000 do
        if select(2, get_progress(await_players(), session.epoch)) then
            session.seal = assert(get_seal(session.epoch), "players saw a seal the consensus did not emit")
            if session.epoch == 1 then
                restart_honest("after the seal")
            end
            return
        end
        local seal = get_seal(session.epoch)
        mine_to(seal and get_confirmed_block(eth.small(seal.log.blockNumber)) or chain:head() + 1)
    end
    error("epoch seal observation policy did not advance")
end

-- The orchestrator's own view of a sealed epoch's dispute, at an observation policy.
local function new_observer(seal, observation_policy)
    return bridge.new_observer({
        chain = chain,
        abi = abi,
        root = seal.tournament,
        factory = factory,
        consensus = consensus,
        epoch = seal.epochNumber,
        initial_hash = seal.initialMachineStateHash,
        claim_staging_period = staging_period,
        observation_policy = observation_policy,
        seal_block = eth.small(seal.log.blockNumber),
        seal_hash = seal.log.blockHash,
    })
end

-- The block of the event that triggers the test reorg, if the view holds it.
local function get_trigger_block(view)
    for _, event in ipairs(view.events) do
        if event.name == "NewInnerTournament" or (mode == "smoke" and event.name == "CommitmentJoined") then
            return eth.small(event.log.blockNumber)
        end
    end
end

local function play(session)
    local seal = session.seal
    local root = seal.tournament
    local observer = new_observer(seal, dispute_policy)
    -- With PRT_TEST_REORG=yes, epoch 1's dispute is reorganized once its players have observed the
    -- trigger event. The chain reverts to its snapshot from before the trigger's block, which is
    -- deeper than the players' dispute confirmations and shallower than finality. The players act on
    -- each new block, so the snapshot is taken before the orchestrator mines.
    local reorg = test_reorg and session.epoch == 1 and { snapshots = {}, tip_observer = new_observer(seal, 0) }
    local reorganized = false
    for observation = 1, 10000 do
        local statuses, next_block = await_players()
        if sentinel_drilled() then
            return true
        end
        local snapshot = observer:observe()
        local progressed = false
        -- Epoch 1's dispute restarts the honest player during a bisection, after it joins a uarch
        -- tournament, and once the root has a winner whose result is not staged yet.
        if session.epoch == 1 and snapshot and snapshot.ready then
            for _, event in ipairs(snapshot.events) do
                if event.name == "MatchAdvanced" and event.address == root then
                    progressed = restart_honest("during a bisection") or progressed
                    progressed = stop_honest() or progressed
                elseif
                    event.name == "CommitmentJoined"
                    and event.address ~= root
                    and labels[event.submitter] == "honest"
                then
                    progressed = restart_honest("after a uarch claim") or progressed
                end
            end
            local context = snapshot.contexts[root]
            local standing = context and context.standing
            if
                standing
                and eth.small(standing.matchCount) == 0
                and standing.dangling ~= eth.zero
                and not snapshot.staged
            then
                progressed = restart_honest("before staging") or progressed
            end
        end
        -- Once the honest player removes epoch 0's files, epoch 2's dispute restarts it. Its relaunch starts
        -- from the oldest checkpoint left.
        if restarts["after a removal"] then
            assert(not statuses[players[1].label].epochs["0"], "the relaunched honest player reopened a removed epoch")
        elseif session.epoch == 2 and not fs.exists(get_checkpoint_directory(0)) then
            assert(not fs.exists("players/honest/epoch-0"), "epoch 0's directory outlived its checkpoint")
            progressed = restart_honest("after a removal") or progressed
        end
        if reorg and not reorg.trigger_block then
            local tip_view = reorg.tip_observer:observe()
            reorg.trigger_block = tip_view and get_trigger_block(tip_view)
        end
        if reorg and reorg.trigger_block and snapshot and get_trigger_block(snapshot) then
            local old_tip, old_hash = chain:head()
            local target
            for _, saved in ipairs(reorg.snapshots) do
                if saved.block < reorg.trigger_block then
                    target = saved
                end
            end
            local finalized = assert(chain:rpc("eth_getBlockByNumber", { "finalized", false }))
            assert(target and target.block > eth.small(finalized.number), "the test reorg would cross finality")
            assert(chain:rpc("evm_revert", { target.id }))
            mine_to(chain:head() + 1)
            fs.write_file(
                json.encode({
                    old_tip = old_tip,
                    old_hash = old_hash,
                    replacement_tip = chain:head(),
                    observation_block = snapshot.head,
                    depth = old_tip - target.block,
                }, { indent = true }),
                "reorg.json"
            )
            io.stderr:write("Epoch 1: replaced the observed dispute branch ", old_tip - target.block, " blocks deep.\n")
            reorg, reorganized = nil, true
            progressed = true
        end
        if not progressed then
            local context = snapshot and snapshot.contexts[root]
            local standing = context and context.standing
            if snapshot and snapshot.settled and snapshot.recovered[root] and accounts_idle() then
                assert(not test_reorg or session.epoch ~= 1 or reorganized, "dispute reorg was not exercised")
                for _, point in ipairs({
                    "after an input",
                    "after the seal",
                    "during a bisection",
                    "after a uarch claim",
                    "before staging",
                }) do
                    assert(not test_restart or session.epoch ~= 1 or restarts[point], "never restarted " .. point)
                end
                assert(
                    not test_restart or session.epoch ~= 2 or restarts["after a removal"],
                    "never restarted after a removal"
                )
                local _, _, manifest = prt.load_epoch_checkpoint(get_checkpoint_directory(session.epoch + 1))
                assert(
                    snapshot.settled.initialMachineStateHash == manifest.final_state_hash,
                    "settled machine differs from checkpoint"
                )
                assert(
                    snapshot.settled.outputsMerkleRoot == manifest.outputs_merkle_root,
                    "settled outputs differ from checkpoint"
                )
                -- The settled result is the honest player's, so the winner holds the honest claim
                check_dispute(session, snapshot, assert(standing, "the settled root has no winner").dangling)
                -- The honest validator, the only sentry, claimed the settled machine, so the staged result was
                -- accepted before the claim staging period ended
                local sentry_claim = assert(snapshot.sentry_claims[1], "the honest sentry did not claim the epoch")
                assert(
                    sentry_claim.postEpochMachineStateHash == snapshot.settled.initialMachineStateHash,
                    "the honest sentry claimed another machine"
                )
                assert(
                    eth.small(snapshot.settled.log.blockNumber) - eth.small(snapshot.staged.log.blockNumber)
                        < staging_period,
                    "the staged result waited the claim staging period"
                )
                io.stderr:write(
                    "Epoch ",
                    session.epoch,
                    ": accepted and bonds recovered after ",
                    observation,
                    " observations.\n"
                )
                report_profile(session.epoch, statuses)
                return
            end
            if reorg then
                local block = chain:head()
                reorg.snapshots[#reorg.snapshots + 1] = { id = assert(chain:rpc("evm_snapshot", {})), block = block }
            end
            -- A mined trigger is followed block by block until the players observe it.
            if reorg and reorg.trigger_block then
                mine_to(chain:head() + 1)
            else
                mine_to(math.max(next_block or 0, chain:head() + 1))
            end
        end
    end
    error("epoch exceeded the observation limit")
end

-- The chain mines only when the demo asks, so the demo sends its inputs through a transaction journal of its own,
-- as the players do, and mines the block that includes each.
local input_transactions = require("crisium.transactions").new({
    chain = chain,
    signer = deployer,
    path = "input-journal.json",
})
local function post_inputs(session, expressions)
    for _, expression in ipairs(expressions) do
        local key = "input " .. (#session.inputs + 1) .. " of epoch " .. session.epoch
        local head, head_hash = chain:head()
        local sent = input_transactions:submit({
            key = key,
            kind = "addInput",
            to = input_box,
            data = abi:calldata("addInput", { app, cartesi.tohex(expression .. "\n") }),
            first = 0,
            last = math.maxinteger,
        }, { head = head, hash = head_hash })
        assert(sent.published and not sent.publication_error, json.encode(sent))
        mine_to(head + 1)
        local receipt = assert(input_transactions:receipt(key), "the input was not mined")
        assert(tonumber(receipt.status) == 1, "the input reverted")
        for _, log in ipairs(receipt.logs) do
            local event = abi:event(log)
            if event and event.name == "InputAdded" then
                session.inputs[#session.inputs + 1] = { block = eth.small(log.blockNumber) }
            end
        end
        await_inputs(session, #session.inputs)
    end
end

-- A drill ends as soon as the sentinel has reported what it expects
local function drill_done()
    -- The honest player makes each join and move within its budget while it runs, so an action can only be
    -- overdue after the drill stopped it
    for line in fs.read_file("players/sentinel/log.txt"):gmatch("[^\n]+") do
        local due_block, budget =
            line:match("^sentinel: action_overdue .*: due since block (%d+), past its budget of (%d+)")
        if due_block then
            assert(
                honest_stop_block and tonumber(due_block) + tonumber(budget) > honest_stop_block,
                "the sentinel reported an action of the running honest player as overdue: " .. line
            )
        end
    end
    print(
        "PRT_TEST_SENTINEL="
            .. test_sentinel
            .. ": the sentinel reported "
            .. table.concat(expected_reports, " and ")
            .. "."
    )
end
local bootstrap = new_session(0)
await_seal(bootstrap)
local first = new_session(1)
post_inputs(first, { "6*2^1024 + 3*2^512", "invalid input", "2^2048" })
if play(bootstrap) then
    return drill_done()
end
await_seal(first)
local second = new_session(2)
post_inputs(second, { "(2^256 - 1) * (2^256 - 1)", "2^0.5", "355/113" })
if play(first) then
    return drill_done()
end
await_seal(second)
if play(second) then
    return drill_done()
end
assert(test_sentinel == "no", "the sentinel never reported " .. table.concat(expected_reports, " and "))

local _, _, manifest = prt.load_epoch_checkpoint(get_checkpoint_directory(second.epoch + 1))
assert(manifest.output_count == 5, "fixture output history did not continue")
local _, _, watched = prt.load_epoch_checkpoint("players/sentinel/checkpoints/epoch-" .. (second.epoch + 1))
assert(
    watched.final_state_hash == manifest.final_state_hash
        and watched.outputs_merkle_root == manifest.outputs_merkle_root,
    "the sentinel computed another final state"
)
for _, player in ipairs(players) do
    assert(not player.player or conflicting_players[player.label], player.label .. " made no conflicting claim")
end
-- The sentinel is never restarted, and the honest player is only in the restart drill
check_reports("sentinel", test_reorg)
check_reports("honest", test_reorg or test_restart)
print("Both fixture epochs accepted; checkpoints preserve outputs 0 through 4.")
