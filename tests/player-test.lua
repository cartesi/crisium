-- Checks crisium's player with synthetic state. It covers computation-hash builders, trees and bundles,
-- fixed points, replay through rejected inputs and terminal machines, output monitoring, bisection
-- responses, machine leaks, and the anomaly handler. When given an initial machine hash, its three inputs,
-- and the mcycle and uarch computation hashes the CLI computes for them, it also checks replay and the
-- stored player's epoch directory against a real machine. Exits nonzero on the first failure.

local cartesi = require("cartesi")
local hash_tree = require("cartesi.hash-tree")
local util = require("cartesi.util")
local fs = require("cartesi.filesystem")
local prt = require("crisium.player")
local ephemeral_driver = require("crisium.ephemeral-driver")
local durable_driver = require("crisium.durable-driver")
local errors = require("crisium.errors")
local catch_fatal = require("catch-fatal")

local temporary_directory = fs.create_temporary_directory(os.getenv("TMPDIR") or "/tmp", "cartesi-prt-test-")
local _ <close> = setmetatable({}, {
    __close = function()
        fs.remove_directory(temporary_directory)
    end,
})

local keccak = cartesi.keccak256
local LOG2_BUNDLE_MCYCLE_COUNT = prt.LOG2_BUNDLE_MCYCLE_COUNT
local LOG2_BUNDLE_UARCH_CYCLE_COUNT = prt.LOG2_BUNDLE_UARCH_CYCLE_COUNT

local function new_fake_machine(root_hash, mcycle, counts, outputs_merkle_root)
    counts = counts or { live = 0 }
    counts.live = counts.live + 1
    local machine = {
        root_hash = root_hash,
        mcycle = mcycle or 0,
        counts = counts,
        outputs_merkle_root = outputs_merkle_root
            or hash_tree.frontier_get_root_hash(hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")),
    }
    function machine:fork_server()
        assert(not self.fail_clone, "injected clone failure")
        return new_fake_machine(self.root_hash, self.mcycle, counts, self.outputs_merkle_root)
    end
    function machine.set_cleanup_call() end
    function machine.get_server_address()
        return "fake"
    end
    function machine.rebind_server() end
    function machine:read_reg(name)
        if name == "iflags_Y" then
            return 1
        elseif name == "htif_tohost_dev" then
            return cartesi.HTIF_DEV_YIELD
        elseif name == "htif_tohost_cmd" then
            return cartesi.HTIF_YIELD_CMD_MANUAL
        elseif name == "htif_tohost_reason" then
            return cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED
        end
        return self.mcycle
    end
    function machine.get_node_hash(_, address, log2_size)
        assert(address == cartesi.UARCH_STATE_START_ADDRESS and log2_size == cartesi.UARCH_STATE_LOG2_SIZE)
        return cartesi.UARCH_PRISTINE_STATE_HASH
    end
    function machine:get_root_hash()
        return self.root_hash
    end
    function machine:shutdown_server()
        if not self.shutdown then
            self.shutdown = true
            counts.live = counts.live - 1
        end
    end
    function machine:swap(other)
        self.root_hash, other.root_hash = other.root_hash, self.root_hash
        self.mcycle, other.mcycle = other.mcycle, self.mcycle
        self.outputs_merkle_root, other.outputs_merkle_root = other.outputs_merkle_root, self.outputs_merkle_root
        self.shutdown, other.shutdown = other.shutdown, self.shutdown
    end
    function machine.run()
        return cartesi.BREAK_REASON_YIELDED_MANUALLY
    end
    function machine.receive_cmio_request()
        local frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
        return cartesi.HTIF_YIELD_CMD_MANUAL,
            cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED,
            hash_tree.frontier_get_root_hash(frontier)
    end
    function machine:read_memory(address)
        if address == cartesi.AR_CMIO_TX_BUFFER_START then
            return self.outputs_merkle_root
        end
        return string.rep("\0", 32)
    end
    function machine.get_proof()
        return {}
    end
    function machine:send_cmio_response(_, data, revert_root_hash)
        assert(revert_root_hash == self.root_hash, "revert root hash does not match the machine root hash")
        self.root_hash = data
    end
    function machine:collect_mcycle_root_hashes(_, _, phase, bundle_height)
        local hash, siblings = self.root_hash, {}
        for level = 1, bundle_height do
            siblings[level] = hash
            hash = keccak(hash, hash)
        end
        return {
            hashes = { hash, hash },
            final_bundle_sibling_hashes = siblings,
            mcycle_phase = phase,
            break_reason = cartesi.BREAK_REASON_YIELDED_MANUALLY,
        }
    end
    function machine:collect_mcycle_bundle(_, _, log2_bundle_mcycle_count)
        local hash = #self.root_hash == 32 and self.root_hash or keccak(self.root_hash)
        local hashes = {}
        for i = 1, 1 << log2_bundle_mcycle_count do
            hashes[i] = hash
        end
        return hashes
    end
    return setmetatable(machine, { __close = machine.shutdown_server })
end

-- Keep fixture-owned players and files alive through every replay and proof.
local fixture_owners <close> = setmetatable({}, {
    __close = function(self)
        for i = #self, 1, -1 do
            getmetatable(self[i]).__close(self[i])
        end
    end,
})

-- Forks the test machine and checks the fork's root hash.
local function fork_test_machine(machine, root_hash)
    local loaded = assert(machine:fork_server())
    local ok, err = pcall(function()
        assert(loaded:get_root_hash() == root_hash, "initial machine snapshot hash mismatch")
    end)
    if not ok then
        loaded:shutdown_server()
        error(err, 0)
    end
    return loaded
end

-- The ephemeral driver over a machine the test hands over, cheap when it is a fake machine. The machine stands for
-- the stored machine the epoch starts from. The epoch's first machine is a fork of it, checked against the
-- contract's initial state hash, and the machine itself is shut down, even when loading fails. The driver
-- records that it released the machine.
local function new_test_driver(machine)
    local driver = setmetatable({}, { __index = ephemeral_driver })
    function driver.load_machine(root_hash)
        local ok, loaded = pcall(fork_test_machine, machine, root_hash)
        machine:shutdown_server()
        driver.released = true
        if not ok then
            error(loaded, 0)
        end
        return loaded
    end
    return driver
end

-- Builds a player over the test machine, by default a new fake machine, with the strategy's construct. A
-- construction that fails before loading the machine releases it. Returns the player and its machine cache.
local function with_test_machine(construct, geometry, machine)
    local defaults = prt.new_geometry(10)
    for key, value in pairs(geometry or {}) do
        defaults[key] = value
    end
    machine = machine or new_fake_machine(keccak("fixture initial"))
    local driver = new_test_driver(machine)
    local ok, player = pcall(construct, {
        geometry = defaults,
        initial_state_hash = machine:get_root_hash(),
    }, driver)
    if not ok then
        if not driver.released then
            machine:shutdown_server()
        end
        error(player, 0)
    end
    fixture_owners[#fixture_owners + 1] = player
    return player, player.machine_cache
end

-- A reporter that keeps each anomaly the player reports in anomalies, if given, or prints its kind and detail.
-- Given a kind, it keeps only anomalies of that kind. Given outputs, it keeps there each output the player
-- reports.
local function new_reporter(anomalies, kind, outputs)
    return {
        report_anomaly = function(_, anomaly)
            if not anomalies then
                io.stderr:write(anomaly.kind, " ", anomaly.detail, "\n")
            elseif not kind or anomaly.kind == kind then
                anomalies[#anomalies + 1] = anomaly
            end
        end,
        report_output = function(_, output)
            if outputs then
                outputs[#outputs + 1] = output
            end
        end,
    }
end

-- An honest player at genesis, with an empty outputs frontier unless the options give one. Its cache keeps 8
-- entries unless the options say otherwise, so the cases exercise eviction.
local function new_test_player(geometry, machine, options)
    return with_test_machine(function(dapp_contract, driver)
        local player_options = {
            driver = driver,
            reporter = new_reporter(),
            machine_cache_capacity = 8,
            previous_outputs_frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256"),
        }
        for name, value in pairs(options or {}) do
            player_options[name] = value
        end
        return prt.new_player(dapp_contract, player_options)
    end, geometry, machine)
end

-- A player on the durable driver in the epoch directory, with new_player's other options. It starts at genesis,
-- with an empty outputs frontier, unless the options give one.
local function new_stored_player(contract, label, epoch_directory, options)
    local player_options = {
        driver = durable_driver,
        reporter = new_reporter(),
        label = label,
        epoch_directory = epoch_directory,
        previous_outputs_frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256"),
    }
    for name, value in pairs(options or {}) do
        player_options[name] = value
    end
    return prt.new_player(contract, player_options)
end

-- Removes an epoch directory as crisium removes a finished epoch's files. The tests store no checkpoint beside it.
local function remove_epoch_directory(directory)
    prt.remove_epoch_files(directory .. ".checkpoint", directory)
end

-- A no-rollback player over the test machine.
local function new_no_rollback_player(geometry, machine)
    local new_no_rollback = require("crisium.adversary.no-rollback")
    return with_test_machine(function(dapp_contract, driver)
        return new_no_rollback(dapp_contract, { driver = driver, reporter = new_reporter() })
    end, geometry, machine)
end

local function new_input_file(data)
    local owner, path = fs.write_scope_temp_file(data)
    return path, owner
end

local function fixture_input(data)
    local path, owner = new_input_file(data)
    fixture_owners[#fixture_owners + 1] = owner
    return path
end

-- Delivers an input and runs it in idle time.
local function add_input(player, epoch_input_offset, path)
    player.event_handler.input_added(player, epoch_input_offset, path)
    repeat
    until not player.event_handler.idle(player)
end

local function seed_inputs(player, inputs)
    for i, data in ipairs(inputs) do
        player.input_paths[i] = fixture_input(data)
    end
    player.input_count = #inputs
end

-- Fixtures can seed inputs for replay. Forward builds deliver the seeded files through the
-- player's event handlers.
local function process_epoch(player)
    if player.mcycle_forest then
        return
    end
    local paths = { table.unpack(player.input_paths) }
    for i = #player.input_paths, 1, -1 do
        player.input_paths[i] = nil
    end
    player.input_count = 0
    for index, path in ipairs(paths) do
        player.event_handler.input_added(player, index - 1, path)
    end
    player.event_handler.epoch_sealed(player, #paths)
end

local function new_mcycle_tree(player)
    process_epoch(player)
    return player:new_mcycle_tree()
end

-- Coordinates remain zero-based across input boundaries and fit in separate 64-bit integers.
do
    local geometry = prt.new_geometry(10)
    local periods = geometry.periods_per_input
    for _, case in ipairs({ { 0, 0 }, { 0, periods - 1 }, { 1, 0 }, { (1 << 24) - 1, periods - 1 } }) do
        local epoch_period = prt.combine_epoch_period_offset(periods, case[1], case[2])
        local epoch_input_offset, input_period_offset = prt.split_epoch_period_offset(periods, epoch_period)
        assert(
            epoch_input_offset == case[1] and input_period_offset == case[2],
            "epoch period conversion changed the coordinates"
        )
    end
    local period_mcycle_offset, uarch_cycle = prt.split_state_transition_offset((1 << geometry.uarch_height) - 1)
    assert(period_mcycle_offset == geometry.mcycles_per_period - 1 and uarch_cycle == cartesi.UARCH_CYCLE_MAX)
    assert(
        prt.combine_input_mcycle_offset(geometry.mcycles_per_period, periods - 1, period_mcycle_offset)
            == (1 << cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE) - 1
    )
    period_mcycle_offset, uarch_cycle = prt.split_state_transition_offset(cartesi.UARCH_CYCLE_MAX + 1)
    assert(period_mcycle_offset == 1 and uarch_cycle == 0, "transition split missed the next mcycle")
end

--------------------------------------------------------------------------------
-- Computation hashes, bundles and fixed points
--------------------------------------------------------------------------------

-- Collector results include a final padding root at a fixed point. It is not an extra
-- ordinary bundle when the requested coverage is already full.
for _, case in ipairs({
    -- one full input bundle, plus the unused padding descriptor
    { log2_period = cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - LOG2_BUNDLE_MCYCLE_COUNT, ordinary = 1 },
    -- one completed bundle, followed by one padding bundle
    { log2_period = cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - LOG2_BUNDLE_MCYCLE_COUNT - 1, ordinary = 1 },
}) do
    local ordinary, state_hash = keccak("ordinary bundle"), keccak("final state")
    local padding = state_hash
    for _ = 1, LOG2_BUNDLE_MCYCLE_COUNT do
        padding = keccak(padding, padding)
    end
    local machine = { mcycle = 100 }
    function machine:read_reg(name)
        if name == "iflags_Y" then
            return 0
        end
        assert(name == "mcycle")
        return self.mcycle
    end
    function machine.get_root_hash()
        return state_hash
    end
    function machine.collect_mcycle_root_hashes()
        local hashes = {}
        for i = 1, case.ordinary do
            hashes[i] = ordinary
        end
        hashes[#hashes + 1] = padding
        return { hashes = hashes, break_reason = cartesi.BREAK_REASON_MCYCLE_OVERFLOW, mcycle_phase = 0 }
    end
    local builder = prt.new_mcycle_computation_hash_builder(case.log2_period)
    builder:begin_epoch(machine)
    builder:begin_input(machine, 0)
    assert(builder:run(machine, cartesi.MCYCLE_MAX) == cartesi.BREAK_REASON_MCYCLE_OVERFLOW)
    builder:end_input(machine)
    local forest = builder:end_epoch()
    for i = 0, builder.max_bundles_per_input - 1 do
        local obtained =
            hash_tree.frontier_forest_get_node_hash(forest, i << builder.bundle_height, builder.bundle_height)
        assert(obtained == (i < case.ordinary and ordinary or padding), "fixed-point padding changed a bundle")
    end
    local last_leaf = (1 << builder.frontier.height) - (1 << builder.bundle_height)
    assert(
        hash_tree.frontier_forest_get_node_hash(forest, last_leaf, builder.bundle_height) == padding,
        "fixed-point padding has the wrong final sample"
    )
end

-- A collection that spans several chunks pauses after each one when it runs in a coroutine, and builds
-- the same forest as one that runs outside a coroutine and never pauses.
do
    local state_hash = keccak("final state")
    local padding = state_hash
    for _ = 1, LOG2_BUNDLE_MCYCLE_COUNT do
        padding = keccak(padding, padding)
    end
    -- One bundle per 2^31-mcycle chunk, three ordinary bundles, and then the fixed point
    local log2_period = 31 - LOG2_BUNDLE_MCYCLE_COUNT
    local function build()
        local machine, calls = { mcycle = 0 }, 0
        function machine:read_reg(name)
            if name == "iflags_Y" then
                return 0
            end
            assert(name == "mcycle")
            return self.mcycle
        end
        function machine.get_root_hash()
            return state_hash
        end
        function machine:collect_mcycle_root_hashes(mcycle_end)
            -- The epoch starts at the fixed point of the previous one
            if mcycle_end == self.mcycle then
                return { hashes = { padding }, break_reason = cartesi.BREAK_REASON_YIELDED_MANUALLY, mcycle_phase = 0 }
            end
            calls = calls + 1
            self.mcycle = mcycle_end
            if calls <= 3 then
                return {
                    hashes = { keccak("bundle " .. calls) },
                    break_reason = cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE,
                    mcycle_phase = 0,
                }
            end
            return { hashes = { padding }, break_reason = cartesi.BREAK_REASON_MCYCLE_OVERFLOW, mcycle_phase = 0 }
        end
        local builder = prt.new_mcycle_computation_hash_builder(log2_period)
        builder:begin_epoch(machine)
        builder:begin_input(machine, 0)
        assert(builder:run(machine, cartesi.MCYCLE_MAX) == cartesi.BREAK_REASON_MCYCLE_OVERFLOW)
        builder:end_input(machine)
        return hash_tree.frontier_forest_get_root_hash(builder:end_epoch()), calls
    end
    local unpaused_root, unpaused_calls = build()
    local task, pauses = coroutine.create(build), 0
    local ok, paused_root, paused_calls = coroutine.resume(task)
    while coroutine.status(task) == "suspended" do
        pauses = pauses + 1
        ok, paused_root, paused_calls = coroutine.resume(task)
    end
    assert(ok, paused_root)
    assert(unpaused_calls == 4 and paused_calls == 4 and pauses == 4, "the collection did not pause after each chunk")
    assert(paused_root == unpaused_root, "pausing changed the computation hash")
end

-- A fully occupied epoch retains the final execution bundle's path, including when the
-- collector ends at a fixed point and its separate padding descriptor is unused.
for _, ending in ipairs({ "target", "halt", "rejected" }) do
    local height = LOG2_BUNDLE_MCYCLE_COUNT + 1
    local leaves, bundles = {}, {}
    for i = 1, 1 << height do
        leaves[i] = keccak("sample " .. i)
    end
    local reference = hash_tree.frontier_forest(height, "keccak256")
    hash_tree.frontier_forest_append(reference, leaves)
    for i = 1, 2 do
        bundles[i] = hash_tree.frontier_forest(LOG2_BUNDLE_MCYCLE_COUNT, "keccak256")
        hash_tree.frontier_forest_append(
            bundles[i],
            leaves,
            ((i - 1) << LOG2_BUNDLE_MCYCLE_COUNT) + 1,
            (i << LOG2_BUNDLE_MCYCLE_COUNT) + 1
        )
    end
    local machine = new_fake_machine(leaves[1])
    local _ <close> = machine
    local collect = machine.collect_mcycle_root_hashes
    local calls = 0
    function machine:collect_mcycle_root_hashes(target, ...)
        if target == 0 then
            return collect(self, target, ...)
        end
        calls = calls + 1
        self.mcycle = target
        self.root_hash = leaves[calls << LOG2_BUNDLE_MCYCLE_COUNT]
        local last = calls == 2
        local collected = {
            hashes = { hash_tree.frontier_forest_get_root_hash(bundles[calls]) },
            mcycle_phase = 0,
            break_reason = last and ending ~= "target" and cartesi.BREAK_REASON_HALTED
                or cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE,
        }
        if last then
            collected.final_bundle_sibling_hashes =
                hash_tree.frontier_forest_get_siblings(bundles[calls], (1 << LOG2_BUNDLE_MCYCLE_COUNT) - 1, 0)
            if ending ~= "target" then
                local padding = self.root_hash
                for _ = 1, LOG2_BUNDLE_MCYCLE_COUNT do
                    padding = keccak(padding, padding)
                end
                collected.hashes[2] = padding
            end
            if ending == "rejected" then
                self.root_hash = keccak("rejected machine")
                self.read_reg = function(_, name)
                    if name == "mcycle" then
                        return target
                    end
                    if name == "iflags_Y" then
                        return 1
                    end
                    if name == "htif_tohost_dev" then
                        return cartesi.HTIF_DEV_YIELD
                    end
                    if name == "htif_tohost_cmd" then
                        return cartesi.HTIF_YIELD_CMD_MANUAL
                    end
                    assert(name == "htif_tohost_reason")
                    return cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED
                end
            end
        end
        return collected
    end
    function machine.read_revert_root_hash()
        return leaves[#leaves]
    end
    local builder = prt.new_mcycle_computation_hash_builder(cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - height)
    builder.height = height
    builder:begin_epoch(machine)
    builder:begin_input(machine, 0)
    builder:run(machine, 1)
    builder:run(machine, 2)
    builder:end_input()
    local tree = prt.new_tree(height, LOG2_BUNDLE_MCYCLE_COUNT, builder:end_epoch(), function(_, _, index)
        return bundles[index + 1]
    end)
    local proof = tree:get_proof(nil, #leaves - 1)
    assert(proof.root_hash == hash_tree.frontier_forest_get_root_hash(reference))
    assert(proof.target_hash == leaves[#leaves])
    hash_tree.verify_slice(proof)
    proof = tree:get_proof(nil, 1 << LOG2_BUNDLE_MCYCLE_COUNT)
    hash_tree.verify_slice(proof)
    assert(tree:get_proof(nil, #leaves - 1).target_hash == leaves[#leaves])
end

-- Uarch fixed-point groups describe padding, even when ordinary mcycles already fill the period.
for ordinary = 0, 2 do
    local builder = prt.new_uarch_cycle_computation_hash_builder(1, 0)
    builder:begin_epoch()
    local halted, reset, pad_halted, pad_reset =
        keccak("halted"), keccak("reset"), keccak("pad halt"), keccak("pad reset")
    local hashes, offsets = {}, { 1 }
    for _ = 1, ordinary do
        hashes[#hashes + 1], hashes[#hashes + 2] = halted, reset
        offsets[#offsets + 1] = #hashes + 1
    end
    hashes[#hashes + 1], hashes[#hashes + 2] = pad_halted, pad_reset
    offsets[#offsets + 1] = #hashes + 1
    builder:push_collected({
        hashes = hashes,
        mcycle_hash_offsets = offsets,
        break_reason = cartesi.BREAK_REASON_HALTED,
    })
    local forest = builder:end_epoch()
    -- An mcycle is one bundle, whose value is the mcycle's reset-ending entry.
    local mcycle_span = 1 << cartesi.ROLLUP_LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
    for mcycle = 0, 1 do
        assert(
            hash_tree.frontier_forest_get_node_hash(forest, mcycle * mcycle_span, builder.bundle_height)
                == (mcycle < ordinary and reset or pad_reset),
            "fixed-point padding did not complete the period"
        )
    end
end

-- A minimal cache and input boundary for exercising the player's direct bundle collectors.
local function new_bundle_player(machine)
    machine.mcycle, machine.root_hash = 0, "virgin"
    function machine:read_reg(name)
        assert(name == "mcycle")
        return self.mcycle
    end
    function machine:get_root_hash()
        return self.root_hash
    end
    function machine:send_cmio_response()
        self.delivered, self.root_hash = true, "delivered"
    end
    function machine:receive_cmio_request()
        if self.rejected then
            return cartesi.HTIF_YIELD_CMD_MANUAL, cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED, ""
        end
        return cartesi.HTIF_YIELD_CMD_AUTOMATIC, cartesi.HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT, ""
    end
    machine.run = machine.run
        or function(self, target)
            self.mcycle = target
            return cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE
        end
    local player = new_test_player()
    getmetatable(player).__close(player)
    function player.new_machine_pair_at_epoch_input_offset(_, epoch_input_offset)
        assert(epoch_input_offset == 0)
        local pair = prt.new_machine_pair(ephemeral_driver, machine)
        function pair:snapshot()
            self.saved_mcycle, self.saved_root = machine.mcycle, machine.root_hash
            self.backup_machine = true
        end
        function pair:commit()
            self.backup_machine = nil
        end
        function pair:close()
            self.backup_machine = nil
        end
        function pair:revert()
            machine.mcycle, machine.root_hash = self.saved_mcycle, self.saved_root
            machine.rejected, machine.delivered, machine.rolled_back = false, false, true
            self.backup_machine = nil
        end
        return setmetatable(pair, {
            __index = getmetatable(pair).__index,
            __close = function(value)
                value:close()
            end,
        })
    end
    seed_inputs(player, { "input" })
    return player
end

-- Uarch replay of a period past a rejected input rolls the input back before collecting. The bundle is
-- the whole mcycle, collected compressed: its transient leaves, halt padding, and the reset-ending leaf.
do
    local first, second, halted, reset =
        keccak("uarch first"), keccak("uarch second"), keccak("halted"), keccak("reset")
    local tail = { first, second, halted, reset }
    local machine = { replay_calls = 0 }
    function machine:run(target)
        assert(self.delivered and target == 1026)
        self.replay_calls = self.replay_calls + 1
        if self.replay_calls == 1 then
            self.mcycle = 1
            return cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY
        end
        self.mcycle, self.rejected = 2, true
        return cartesi.BREAK_REASON_YIELDED_MANUALLY
    end
    function machine:collect_uarch_cycle_root_hashes(target, height, revert_tail)
        assert(height == 0)
        if target == cartesi.MCYCLE_MAX then
            assert(not self.delivered and not self.rolled_back and revert_tail == nil)
            return { hashes = tail }
        end
        assert(revert_tail == tail)
        assert(self.rolled_back and self.mcycle == 0 and target == 1, "collection did not start from the rollback")
        return { hashes = { first, second, halted, reset }, mcycle_hash_offsets = { 1, 5 } }
    end
    local player = new_bundle_player(machine)
    local forest = player:collect_uarch_cycle_bundle(0, 1, 2)
    local last_leaf = (1 << LOG2_BUNDLE_UARCH_CYCLE_COUNT) - 1
    assert(forest.height == LOG2_BUNDLE_UARCH_CYCLE_COUNT)
    assert(hash_tree.frontier_forest_get_node_hash(forest, 0, 0) == first)
    assert(hash_tree.frontier_forest_get_node_hash(forest, 1, 0) == second)
    assert(hash_tree.frontier_forest_get_node_hash(forest, 2, 0) == halted)
    assert(hash_tree.frontier_forest_get_node_hash(forest, last_leaf - 1, 0) == halted)
    assert(hash_tree.frontier_forest_get_node_hash(forest, last_leaf, 0) == reset)
end

-- An input ending before the selected period supplies its fixed-point uarch history after commit or rollback.
for _, outcome in ipairs({ "accepted", "rejected", "halted" }) do
    local halted, reset = keccak("fixed halt"), keccak("fixed reset")
    local break_reason = outcome == "halted" and cartesi.BREAK_REASON_HALTED or cartesi.BREAK_REASON_YIELDED_MANUALLY
    local machine = {}
    function machine:run(target)
        assert(self.delivered and target == 1024)
        self.mcycle, self.rejected = 2, outcome == "rejected"
        return break_reason
    end
    local player = new_bundle_player(machine)
    function machine.receive_cmio_request()
        return cartesi.HTIF_YIELD_CMD_MANUAL,
            outcome == "rejected" and cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED
                or cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED,
            ""
    end
    function machine:collect_uarch_cycle_root_hashes(target, height, revert_tail)
        assert(target == cartesi.MCYCLE_MAX and revert_tail == nil)
        if height == 0 then
            assert(not self.delivered)
            return { hashes = { keccak("virgin tail") } }
        end
        assert(height == LOG2_BUNDLE_UARCH_CYCLE_COUNT)
        if outcome == "rejected" then
            assert(self.rolled_back and self.mcycle == 0 and self.root_hash == "virgin")
        else
            assert(not self.rolled_back and self.mcycle == 2 and self.root_hash == "delivered")
        end
        return { hashes = { halted, reset }, mcycle_hash_offsets = { 1, 3 }, break_reason = break_reason }
    end
    local forest = player:build_uarch_cycle_computation_hash(0, 1)
    local height = LOG2_BUNDLE_UARCH_CYCLE_COUNT
    -- Each mcycle is one bundle whose value is the mcycle's root, here the reset-ending entry.
    assert(hash_tree.frontier_forest_get_node_hash(forest, 0, height) == reset)
    assert(hash_tree.frontier_forest_get_node_hash(forest, (1 << forest.height) - (1 << height), height) == reset)
end

--------------------------------------------------------------------------------
-- Epoch claims and continuation
--------------------------------------------------------------------------------

-- The mcycle claim over an epoch is each input's final state for its periods, in input order, padded with
-- the last input's final state.
do
    local first, second = keccak("first input"), keccak("second input")
    local player = new_test_player(prt.new_geometry(10), new_fake_machine(keccak("initial")))
    add_input(player, 0, fixture_input(first))
    add_input(player, 1, fixture_input(second))
    player.event_handler.epoch_sealed(player, 2)
    local tree = player:new_mcycle_tree()
    local expected, padding = first, second
    local input_height = cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - player.geometry.log2_mcycles_per_period
    for _ = 1, input_height do
        expected, padding = keccak(expected, expected), keccak(padding, padding)
    end
    for _ = input_height + 1, tree.height do
        expected, padding = keccak(expected, padding), keccak(padding, padding)
    end
    assert(tree:get_root_hash() == expected, "streamed claim changed its input order or padding")
end

-- A continuation frontier must be an outputs frontier. A frontier whose root is not this machine's
-- output root, or none for a machine with an output history, is reported and the player still starts.
do
    local frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
    hash_tree.frontier_push_back(frontier, keccak("first"))
    hash_tree.frontier_push_back(frontier, keccak("last"))
    local root_hash = hash_tree.frontier_get_root_hash(frontier)
    local short = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT - 1, "keccak256")
    do
        local initial = new_fake_machine(keccak("fixture initial"), nil, nil, hash_tree.frontier_get_root_hash(short))
        assert(
            not pcall(
                new_test_player,
                nil,
                initial,
                { label = "invalid continuation", previous_outputs_frontier = short }
            ),
            "a frontier of another height was accepted"
        )
        assert(initial.counts.live == 0, "failed continuation leaked its machines")
    end
    for _, case in ipairs({
        { frontier = frontier, root = keccak("other history") },
        { root = root_hash },
    }) do
        local initial = new_fake_machine(keccak("fixture initial"), nil, nil, case.root)
        local reports = {}
        local player = new_test_player(nil, initial, {
            label = "mismatched continuation",
            previous_outputs_frontier = case.frontier,
            reporter = new_reporter(reports),
        })
        getmetatable(player).__close(player)
        local report = reports[1]
        assert(
            #reports == 1 and report.kind == "outputs_merkle_root_mismatch" and report.epoch_boundary == "start",
            "a mismatched continuation was not reported"
        )
    end
    local player = new_test_player(
        nil,
        new_fake_machine(keccak("fixture initial"), nil, nil, root_hash),
        { label = "empty continuation", previous_outputs_frontier = frontier }
    )
    assert(player.previous_outputs_frontier ~= frontier, "player shares the caller's frontier")
    player.event_handler.epoch_sealed(player, 0)
    assert(
        hash_tree.frontier_get_root_hash(player.outputs_frontier) == root_hash,
        "empty epoch discarded its inherited output history"
    )
end

--------------------------------------------------------------------------------
-- Outputs and anomalies
--------------------------------------------------------------------------------

-- An accept whose root is not the root of the input's outputs is reported, and the player still seals. A
-- player without an outputs frontier, whose template commits to outputs it does not know, reports no mismatch
-- at the epoch's start or at an input.
for _, check in ipairs({ true, false }) do
    local reports = {}
    local player
    if check then
        player = new_test_player(nil, nil, { reporter = new_reporter(reports) })
    else
        player = with_test_machine(function(dapp_contract, driver)
            return prt.new_player(dapp_contract, { driver = driver, reporter = new_reporter(reports) })
        end, nil, new_fake_machine(keccak("fixture initial"), nil, nil, keccak("template outputs")))
    end
    local machine = player.epoch_pair.machine
    local send = machine.send_cmio_response
    function machine:send_cmio_response(...)
        send(self, ...)
        self.outputs_merkle_root = keccak("not the outputs Merkle root")
    end
    -- The fake machine takes the delivered input as its root hash
    player.event_handler.input_added(player, 0, fixture_input(keccak("input")))
    player.event_handler.epoch_sealed(player, 1)
    if check then
        local report = reports[1]
        assert(
            #reports == 1
                and report.kind == "outputs_merkle_root_mismatch"
                and report.epoch_input_offset == 0
                and report.epoch_boundary == nil
                and report.outputs_merkle_root == cartesi.tohex(keccak("not the outputs Merkle root"))
                and report.outputs_frontier_root_hash == cartesi.tohex(
                    hash_tree.frontier_get_root_hash(player.outputs_frontier)
                )
                and report.detail
                    == string.format(
                        "the outputs Merkle root is %s, but the outputs hash to %s",
                        report.outputs_merkle_root,
                        report.outputs_frontier_root_hash
                    ),
            "the mismatch was not reported once"
        )
    else
        assert(#reports == 0, "a player that does not check the outputs Merkle root reported a mismatch")
    end
    getmetatable(player).__close(player)
end

-- Output monitoring classifies only the first four bytes. It neither decodes the payload nor
-- changes the output frontier, and replay does not collect or report the outputs again. The player reports each
-- output of an accepted input, with its offset in the input and its index in the application's outputs tree,
-- which a player without an outputs frontier does not know.
do
    local evmu = require("cartesi.evmu")
    local destination = "0x" .. string.rep("11", 20)
    local delegate = evmu.encode_calldata("DelegateCallVoucher(address,bytes)", { destination, evmu.raw("payload") })
    local selector = delegate:sub(1, 4)
    local outputs = {
        "",
        selector:sub(1, 1),
        selector:sub(1, 2),
        selector:sub(1, 3),
        evmu.encode_calldata("Voucher(address,uint256,bytes)", { destination, 0, evmu.raw(delegate) }),
        evmu.encode_calldata("Notice(bytes)", { evmu.raw(delegate) }),
        "x" .. delegate,
        delegate,
        selector,
    }
    local reports, delivered = {}, {}
    local player = new_test_player(nil, nil, { label = "delegate", reporter = new_reporter(reports, nil, delivered) })
    local expected = hash_tree.frontier_copy(player.outputs_frontier)
    -- Exercise the real input driver with synthetic automatic yields and an accepted boundary.
    local function output_builder(rejected)
        local builder = prt.new_null_computation_hash_builder()
        local cursor = 0
        function builder.begin_input(_, machine)
            cursor = -1
            function machine.receive_cmio_request()
                if cursor == 0 then
                    return cartesi.HTIF_YIELD_CMD_AUTOMATIC, cartesi.HTIF_YIELD_AUTOMATIC_REASON_TX_REPORT, delegate
                elseif cursor <= #outputs then
                    return cartesi.HTIF_YIELD_CMD_AUTOMATIC,
                        cartesi.HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT,
                        outputs[cursor]
                end
                return cartesi.HTIF_YIELD_CMD_MANUAL,
                    rejected and cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED
                        or cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED,
                    machine.outputs_merkle_root
            end
        end
        function builder.run(_, machine)
            cursor = cursor + 1
            if cursor <= #outputs then
                return cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY
            end
            machine.outputs_merkle_root = hash_tree.frontier_get_root_hash(expected)
            return cartesi.BREAK_REASON_YIELDED_MANUALLY
        end
        return builder
    end
    player.epoch_builder = output_builder()
    for input = 0, 1 do
        for _, data in ipairs(outputs) do
            hash_tree.frontier_push_back(expected, keccak(data))
        end
        add_input(player, input, fixture_input(keccak("input " .. input)))
        assert(#reports == 2 * (input + 1), "delegate selector reports were missing, duplicated or overbroad")
        for index = 1, 2 do
            local anomaly = reports[2 * input + index]
            assert(
                anomaly.kind == "delegate_call_voucher"
                    and anomaly.epoch_input_offset == input
                    and anomaly.input_output_offset == 6 + index
                    and anomaly.detail
                        == string.format("output %d is a voucher with the delegate-call selector", 6 + index)
            )
        end
        assert(hash_tree.frontier_get_root_hash(player.outputs_frontier) == hash_tree.frontier_get_root_hash(expected))
        assert(player.output_count == #outputs * (input + 1), "monitoring discarded an output")
        assert(#delivered == #outputs * (input + 1), "the accepted outputs were not reported once")
        for index, data in ipairs(outputs) do
            local output = delivered[#outputs * input + index]
            assert(
                output.epoch_input_offset == input
                    and output.input_output_offset == index - 1
                    and output.output_index == #outputs * input + index - 1
                    and output.output_data == data,
                "an accepted output was reported with the wrong position or data"
            )
        end
    end
    -- Repeated delivery of completed inputs must not execute or report them again.
    add_input(player, 0, fixture_input(keccak("input 0")))
    assert(#reports == 4, "redelivery repeated output reports")
    local pair <close> = player:new_machine_pair_at_epoch_input_offset(0)
    player:run_to_input_mcycle_offset(
        output_builder(),
        pair,
        0,
        keccak("input 0"),
        1 << cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE
    )
    assert(#reports == 4, "proof replay repeated output reports")
    assert(#delivered == 2 * #outputs, "redelivery or proof replay reported the outputs again")
    player.epoch_builder = output_builder(true)
    add_input(player, 2, fixture_input(keccak("rejected input")))
    assert(#reports == 6, "rejected input emission was not reported")
    assert(#delivered == 2 * #outputs, "the outputs of a rejected input were reported")
    assert(reports[5].epoch_input_offset == 2 and reports[5].input_output_offset == 7)
    assert(reports[6].epoch_input_offset == 2 and reports[6].input_output_offset == 8)
    assert(player.output_count == 2 * #outputs, "a rejected input retained its outputs")
    assert(hash_tree.frontier_get_root_hash(player.outputs_frontier) == hash_tree.frontier_get_root_hash(expected))
    local unindexed = {}
    local frontierless = with_test_machine(function(dapp_contract, driver)
        return prt.new_player(dapp_contract, { driver = driver, reporter = new_reporter(nil, nil, unindexed) })
    end)
    frontierless.epoch_builder = output_builder()
    add_input(frontierless, 0, fixture_input(keccak("input 0")))
    assert(#unindexed == #outputs, "a player without an outputs frontier did not report its outputs")
    for index, output in ipairs(unindexed) do
        assert(
            output.input_output_offset == index - 1 and output.output_index == nil,
            "a player without an outputs frontier reported an output index"
        )
    end
    getmetatable(frontierless).__close(frontierless)
end

-- A player keeps inputs pending and runs them in idle time, one per call and in order. The seal runs any still
-- pending, and the claim matches a player that runs each input as it arrives. The player counts the inputs
-- still pending.
do
    local inputs = {}
    for i = 1, 5 do
        inputs[i] = keccak("deferred input " .. i)
    end
    local function new_player()
        return new_test_player()
    end
    local deferring, immediate = new_player(), new_player()
    local handlers = deferring.event_handler
    local root = deferring.epoch_pair.machine:get_root_hash()
    for i = 1, 3 do
        handlers.input_added(deferring, i - 1, fixture_input(inputs[i]))
    end
    handlers.input_added(deferring, 0, fixture_input(keccak("repeated input")))
    assert(deferring.input_count == 0 and deferring.pending_input_count == 3, "an input ran or was lost while pending")
    assert(deferring.epoch_pair.machine:get_root_hash() == root, "a pending input changed the machine")
    assert(deferring:get_pending_input_count() == 3, "the pending inputs were not counted")
    assert(handlers.idle(deferring) and deferring.input_count == 1, "idle did not run one input")
    assert(deferring.epoch_pair.machine:get_root_hash() == inputs[1], "idle ran the wrong input")
    assert(handlers.idle(deferring) and deferring.input_count == 2, "idle stopped with inputs remaining")
    assert(deferring:get_pending_input_count() == 1, "a run input is still counted as pending")
    for i = 4, 5 do
        handlers.input_added(deferring, i - 1, fixture_input(inputs[i]))
    end
    assert(deferring:get_pending_input_count() == 3, "a new pending input was not counted")
    handlers.epoch_sealed(deferring, 5)
    assert(deferring.input_count == 5 and not handlers.idle(deferring), "the seal left inputs unrun")
    assert(deferring:get_pending_input_count() == 0, "the seal left inputs counted as pending")
    for i, input in ipairs(inputs) do
        add_input(immediate, i - 1, fixture_input(input))
    end
    immediate.event_handler.epoch_sealed(immediate, 5)
    assert(
        deferring:new_mcycle_tree():get_root_hash() == immediate:new_mcycle_tree():get_root_hash(),
        "deferring inputs changed the claim"
    )
    getmetatable(deferring).__close(deferring)
    getmetatable(immediate).__close(immediate)
end

--------------------------------------------------------------------------------
-- Forward execution, replay and rollback
--------------------------------------------------------------------------------

-- Accepted and rejected inputs report nothing. The first input that stops the machine reports it once, later
-- inputs run nothing, and the epoch still seals and proves its outputs. Throughout, the player holds only its
-- working machine and its cache entries, and the seal releases the working machine.
do
    local accepted, rejected, terminal = keccak("accepted"), keccak("rejected"), keccak("terminal")
    local function configure(machine)
        function machine:fork_server()
            return configure(new_fake_machine(self.root_hash, self.mcycle, self.counts))
        end
        local receive = machine.receive_cmio_request
        function machine:receive_cmio_request()
            if self.root_hash == rejected then
                return cartesi.HTIF_YIELD_CMD_MANUAL, cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED, ""
            elseif self.root_hash == terminal then
                return cartesi.HTIF_YIELD_CMD_MANUAL, cartesi.HTIF_YIELD_MANUAL_REASON_TX_EXCEPTION, ""
            end
            return receive(self)
        end
        return machine
    end
    local initial = configure(new_fake_machine(keccak("initial")))
    local stopped = {}
    local player, cache = new_test_player(
        prt.new_geometry(10),
        initial,
        { machine_cache_capacity = 1, reporter = new_reporter(stopped, "execution_stopped") }
    )
    for index, data in ipairs({ accepted, rejected, rejected, accepted, terminal, accepted }) do
        add_input(player, index - 1, fixture_input(data))
        assert(#stopped == (index >= 5 and 1 or 0), "terminal report repeated or acceptance/rejection reported")
        assert(initial.counts.live == #cache.entries + 1, "forward execution leaked a machine")
    end
    assert(
        stopped[1].kind == "execution_stopped"
            and stopped[1].epoch_input_offset == 4
            and stopped[1].cause == "application exception"
            and stopped[1].detail == "the machine stopped: application exception"
    )
    assert(player.epoch_pair.machine:get_root_hash() == terminal, "an input ran after the machine stopped")
    player.event_handler.epoch_sealed(player, 6)
    assert(initial.counts.live == #cache.entries, "sealing kept the working machine")
    assert(player.event_handler.prove_outputs_merkle_root(player), "the stopped epoch cannot prove its outputs")
    assert(not pcall(player.event_handler.input_added, player, 6, fixture_input(accepted)))
    assert(#stopped == 1, "sealing or proving outputs repeated the terminal report")
end

-- A missing file fails the input event before the input is pending, and leaves the open execution as it was.
do
    local initial = new_fake_machine(keccak("initial"))
    local player, cache = new_test_player(prt.new_geometry(10), initial)
    local root = player.epoch_pair.machine:get_root_hash()
    local path = temporary_directory .. "/missing-input"
    assert(not pcall(player.event_handler.input_added, player, 0, path), "missing input file was accepted")
    assert(
        initial.counts.live == #cache.entries + 1
            and player.epoch_pair
            and player.epoch_builder
            and player.epoch_pair.machine:get_root_hash() == root
            and player.pending_input_count == 0
            and player.input_count == 0,
        "failed input read changed the open execution"
    )
end

-- Soft yields and console breaks must not end an input. Automatic yields are serviced, and
-- the terminal reason still determines whether the epoch can close at a fixed point.
for _, terminal in ipairs({
    cartesi.BREAK_REASON_YIELDED_MANUALLY,
    cartesi.BREAK_REASON_HALTED,
    cartesi.BREAK_REASON_MCYCLE_OVERFLOW,
    cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE,
}) do
    local initial = new_fake_machine(keccak("initial"))
    local reasons = {
        cartesi.BREAK_REASON_YIELDED_SOFTLY,
        cartesi.BREAK_REASON_CONSOLE_OUTPUT,
        cartesi.BREAK_REASON_CONSOLE_INPUT,
        cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY,
        terminal,
    }
    local runs, automatic_reads, manual_reads, ended_inputs = 0, 0, 0, 0
    local player, cache = new_test_player(prt.new_geometry(10), initial)
    seed_inputs(player, { "accepted" })
    do
        local builder = prt.new_null_computation_hash_builder()
        builder.run = function(_, _, mcycle_end)
            assert(
                mcycle_end == 1 << cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE,
                "builder received the wrong cycle limit"
            )
            runs = runs + 1
            return assert(reasons[runs], "builder resumed past its terminal reason")
        end
        local function receive_cmio_request()
            if reasons[runs] == cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY then
                automatic_reads = automatic_reads + 1
                return cartesi.HTIF_YIELD_CMD_AUTOMATIC, cartesi.HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT, "output"
            end
            manual_reads = manual_reads + 1
            local frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
            hash_tree.frontier_push_back(frontier, keccak("output"))
            return cartesi.HTIF_YIELD_CMD_MANUAL,
                cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED,
                hash_tree.frontier_get_root_hash(frontier)
        end
        builder.begin_input = function(_, machine)
            machine.receive_cmio_request = receive_cmio_request
        end
        builder.end_input = function()
            ended_inputs = ended_inputs + 1
        end
        builder.end_epoch = function()
            error("epoch complete")
        end
        player.epoch_builder = builder
    end
    local ok, err = pcall(new_mcycle_tree, player)
    local at_target = terminal == cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE
    local expected = at_target and "input stopped outside a fixed point" or "epoch complete"
    assert(not ok and err:find(expected, 1, true), "input did not stop for its terminal reason")
    assert(runs == #reasons and automatic_reads == 1, "input did not resume through intermediate breaks")
    assert(
        manual_reads == (terminal == cartesi.BREAK_REASON_YIELDED_MANUALLY and 1 or 0),
        "delivery read the boundary yield"
    )
    assert(ended_inputs == (at_target and 0 or 1), "input finalization did not respect the terminal reason")
    assert(initial.counts.live == #cache.entries, "input execution leaked a working machine or backup")
end

-- Acceptance establishes the next boundary. Rejection must restore that same hash, including
-- when it is the last input replayed before returning a machine to the caller.
-- Replay skips automatic yields without reading their output payloads.
for _, corrupt in ipairs({ false, true }) do
    local initial = new_fake_machine(keccak("initial"))
    local player, cache = new_test_player(prt.new_geometry(10), initial)
    if corrupt then
        -- Every pair a replay opens from entry zero restores the wrong boundary on revert
        local entry_machine = cache.entries[1].forked_server
        local fork = entry_machine.fork_server
        function entry_machine.fork_server(source)
            local machine = fork(source)
            local swap = machine.swap
            function machine:swap(other)
                swap(self, other)
                self.root_hash = "wrong boundary"
            end
            return machine
        end
    end
    seed_inputs(player, { "first", "second" })
    function player.new_null_computation_hash_builder()
        local builder = prt.new_null_computation_hash_builder()
        local epoch_input_offset
        builder.begin_input = function(_, machine, index)
            epoch_input_offset = index
            machine.receive_cmio_request = function()
                assert(machine.root_hash ~= "automatic", "replay read an automatic yield")
                local reason = machine.root_hash == "rejected" and cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED
                    or cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED
                return cartesi.HTIF_YIELD_CMD_MANUAL, reason, ""
            end
        end
        builder.run = function(_, machine)
            if machine.root_hash ~= "automatic" then
                machine.root_hash = "automatic"
                return cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY
            end
            machine.root_hash = epoch_input_offset == 0 and "accepted" or "rejected"
            return cartesi.BREAK_REASON_YIELDED_MANUALLY
        end
        return builder
    end
    function player.new_uarch_cycle_computation_hash_builder(_)
        error("replay complete")
    end
    local ok, err = pcall(player.new_uarch_tree, player, 2, 0)
    local expected = corrupt and "rollback did not restore the input boundary" or "replay complete"
    assert(not ok and err:find(expected, 1, true), "replay lost its expected boundary hash")
    assert(initial.counts.live == (#cache.entries + 1), "replay left a working machine or backup alive")
end

--------------------------------------------------------------------------------
-- Machine leaks
--------------------------------------------------------------------------------

-- Every machine a player acquires is a forked server, a process of its own, so a validator that runs for
-- months must release each one: when construction fails at any step, when the player closes in any state,
-- when a pair fails to start, and when replay or forward execution fails. A failure propagates its error.
do
    for _, phase in ipairs({ "clone", "hash", "cache_fork", "begin_epoch" }) do
        local template = new_fake_machine(keccak("initial"))
        local fork = template.fork_server
        template.fork_server = function(self)
            assert(phase ~= "clone", "injected clone failure")
            local machine = fork(self)
            if phase == "hash" then
                machine.root_hash = keccak("wrong initial state")
            elseif phase == "cache_fork" then
                machine.fork_server = function()
                    error("injected cache bootstrap fork failure")
                end
            elseif phase == "begin_epoch" then
                machine.collect_mcycle_root_hashes = function()
                    error("injected begin_epoch failure")
                end
            end
            return machine
        end
        assert(not pcall(new_test_player, prt.new_geometry(10), template), phase .. " failure was accepted")
        assert(template.counts.live == 0, phase .. " construction failure leaked a machine")
    end
    for _, phase in ipairs({ "constructed", "input", "snapshot", "sealed" }) do
        local initial = new_fake_machine(keccak("initial"))
        do
            local player <close> = new_test_player(prt.new_geometry(10), initial)
            if phase ~= "constructed" then
                add_input(player, 0, fixture_input(keccak("input")))
            end
            if phase == "snapshot" then
                local pair <close> = player:new_machine_pair_at_epoch_input_offset(player.input_count)
                pair:snapshot()
            elseif phase == "sealed" then
                player.event_handler.epoch_sealed(player, 1)
            end
        end
        assert(initial.counts.live == 0, "closing a player " .. phase .. " leaked a machine")
    end
    do
        local machine = new_fake_machine("initial")
        machine.get_root_hash = function()
            error("injected pair root hash failure")
        end
        local ok, err = pcall(prt.new_machine_pair, ephemeral_driver, machine)
        assert(not ok and tostring(err):find("injected pair root hash failure", 1, true))
        assert(machine.counts.live == 0, "failed pair construction leaked its machine")
    end
    for _, phase in ipairs({ "factory", "begin_epoch", "begin_input", "run", "end_input", "end_epoch" }) do
        local initial = new_fake_machine(keccak("initial"))
        local player, cache = new_test_player(prt.new_geometry(10), initial, { machine_cache_capacity = 2 })
        seed_inputs(player, { "accepted" })
        function player.new_null_computation_hash_builder()
            assert(phase ~= "factory", "injected factory failure")
            local builder = prt.new_null_computation_hash_builder()
            builder[phase] = function()
                error("injected " .. phase .. " failure")
            end
            return builder
        end
        local ok, err = pcall(player.new_uarch_tree, player, 1, 0)
        assert(not ok and err:find("injected " .. phase .. " failure"), "replay did not propagate the original error")
        assert(initial.counts.live == #cache.entries + 1, phase .. " replay failure leaked a machine")
    end
    for _, phase in ipairs({ "begin_input", "run", "end_input" }) do
        local initial = new_fake_machine(keccak("initial"))
        local player, cache = new_test_player(prt.new_geometry(10), initial)
        seed_inputs(player, { keccak("accepted") })
        player.epoch_builder[phase] = function()
            error("injected " .. phase .. " failure")
        end
        local ok, err = pcall(new_mcycle_tree, player)
        assert(not ok and err:find("injected " .. phase .. " failure"), "builder failure was not propagated")
        assert(initial.counts.live == #cache.entries, phase .. " forward failure leaked a machine")
    end
end

--------------------------------------------------------------------------------
-- Trees and bisection responses
--------------------------------------------------------------------------------

local HEIGHT = 5
local LEAVES = 1 << HEIGHT
local INITIAL_STATE_HASH = keccak("initial")

-- A claim over leaves that repeat `base_state_hash` except at `lie`, which holds
-- `fake_state_hash`. Built either
-- flat or bundled 2^2 leaves per stored bundle, so the bundle collection path is exercised too.
local function new_synthetic_claim(base_state_hash, lie, fake_state_hash, bundled)
    local leaves = {}
    for i = 0, LEAVES - 1 do
        leaves[i] = i == lie and fake_state_hash or base_state_hash
    end
    local function build_leaf_forest(first, log2_count)
        local forest = hash_tree.frontier_forest(log2_count, "keccak256")
        for i = first, first + (1 << log2_count) - 1 do
            hash_tree.frontier_forest_push_back(forest, leaves[i])
        end
        return forest
    end
    local tree
    if bundled then
        local bundle_height = 2
        local forest = hash_tree.frontier_forest(HEIGHT, "keccak256")
        for bundle_index = 0, (LEAVES >> bundle_height) - 1 do
            local bundle = build_leaf_forest(bundle_index << bundle_height, bundle_height)
            hash_tree.frontier_forest_push_back(forest, hash_tree.frontier_forest_get_root_hash(bundle), bundle_height)
        end
        tree = forest
    else
        tree = build_leaf_forest(0, HEIGHT)
    end
    local bundle_height = bundled and 2 or 0
    tree = prt.new_tree(HEIGHT, bundle_height, tree, function(_, _, bundle_index)
        return build_leaf_forest(bundle_index << bundle_height, bundle_height)
    end)
    local computation_hash_left, computation_hash_right = tree:get_child_hashes(nil, 0, HEIGHT)
    local proof = tree:get_proof(nil, LEAVES - 1)
    hash_tree.verify_slice(proof)
    assert(
        proof.target_address == LEAVES - 1
            and proof.log2_target_size == 0
            and proof.log2_root_size == HEIGHT
            and #proof.sibling_hashes == HEIGHT
            and proof.root_hash == tree:get_root_hash(),
        "wrong final-state proof"
    )
    return {
        computation_hash = tree:get_root_hash(),
        computation_hash_left = computation_hash_left,
        computation_hash_right = computation_hash_right,
        final_state_hash = proof.target_hash,
        tree = tree,
        leaves = leaves,
    }
end

-- The walk's oracle, a model of the contracts' bisection.

-- The other turn in a two-claim match.
local function get_other_turn_index(turn_index)
    return 3 - turn_index
end

-- Creates a match between two claims of the given height, with the first claim on turn.
local function new_match(claim1, claim2, height)
    return {
        claims = { claim1, claim2 },
        turn_index = 1,
        turn_parent_node = claim1.computation_hash,
        other_left_node = claim2.computation_hash_left,
        other_right_node = claim2.computation_hash_right,
        height = height,
        position = 0,
    }
end

-- Applies a validated bisection response, descending one level toward the leftmost divergent leaf
-- and passing the turn.
local function advance_bisection(match, response)
    assert(match.height > 1, "match not bisecting")
    match.height = match.height - 1
    local descend_left = response.turn_left_node ~= match.other_left_node
    if descend_left then
        match.turn_parent_node = match.other_left_node
    else
        match.turn_parent_node = match.other_right_node
        match.position = match.position + (1 << match.height)
    end
    match.other_left_node = response.turn_next_left_node
    match.other_right_node = response.turn_next_right_node
    match.turn_index = get_other_turn_index(match.turn_index)
end

-- Validates an internal-node bisection response.
local function validate_bisection_response(match, response)
    assert(match.height > 1, "match not bisecting")
    assert(keccak(response.turn_left_node, response.turn_right_node) == match.turn_parent_node, "wrong children")
    local turn_child_node = (response.turn_left_node ~= match.other_left_node) and response.turn_left_node
        or response.turn_right_node
    assert(keccak(response.turn_next_left_node, response.turn_next_right_node) == turn_child_node, "wrong next nodes")
    return response
end

-- Validates a seal-divergence response and returns the divergence. Past leaf zero, the on-turn claim
-- proves the agreed state hash against its computation hash.
local function validate_seal_response(tournament, match, response)
    assert(match.height == 1, "match not ready to seal")
    assert(keccak(response.turn_left_node, response.turn_right_node) == match.turn_parent_node, "wrong leaves")
    local descend_left = response.turn_left_node ~= match.other_left_node
    local leaf_index = match.position + (descend_left and 0 or 1)
    local agreed_state_hash
    if leaf_index ~= 0 then
        local proof = response.agreed_state_hash_proof
        assert(proof.target_address == leaf_index - 1, "agreed state proof not at leaf before divergence")
        assert(proof.log2_target_size == 0, "agreed state proof target not a leaf")
        assert(proof.log2_root_size == tournament.height, "agreed state proof height mismatch")
        assert(#proof.sibling_hashes == tournament.height, "agreed state proof sibling count mismatch")
        assert(proof.root_hash == match.claims[match.turn_index].computation_hash, "agreed state proof root mismatch")
        assert(descend_left or proof.target_hash == response.turn_left_node, "wrong agreed state")
        hash_tree.verify_slice(proof)
        agreed_state_hash = proof.target_hash
    else
        agreed_state_hash = tournament.initial_state_hash
    end
    local turn_state_hash = descend_left and response.turn_left_node or response.turn_right_node
    local other_state_hash = descend_left and match.other_left_node or match.other_right_node
    local next_state_hashes = {}
    next_state_hashes[match.turn_index] = turn_state_hash
    next_state_hashes[get_other_turn_index(match.turn_index)] = other_state_hash
    return {
        leaf_index = leaf_index,
        agreed_state_hash = agreed_state_hash,
        next_state_hashes = next_state_hashes,
    }
end

-- Exercise the actual player responses against the oracle's synthetic walk.
local function new_bisection_response(match)
    local tree = match.claims[match.turn_index].tree
    local player = new_test_player()
    player.trees[tree:get_root_hash()] = tree
    return player.event_handler.reveal_bisection(
        player,
        tree:get_root_hash(),
        match.position,
        match.height,
        match.other_left_node
    )
end

local function new_seal_response(match)
    local tree = match.claims[match.turn_index].tree
    local player = new_test_player()
    player.trees[tree:get_root_hash()] = tree
    return player.event_handler.seal_divergence(player, tree:get_root_hash(), match.position, match.other_left_node)
end

local function swap_turn_children(response)
    return {
        turn_left_node = response.turn_right_node,
        turn_right_node = response.turn_left_node,
        turn_next_left_node = response.turn_next_left_node,
        turn_next_right_node = response.turn_next_right_node,
        agreed_state_hash_proof = response.agreed_state_hash_proof,
    }
end

-- Walks a match to its divergence, checking every response validates and a corrupted one does not.
local function walk(claim1, claim2)
    local match = new_match(claim1, claim2, HEIGHT)
    local tournament = { height = HEIGHT, initial_state_hash = INITIAL_STATE_HASH }
    while match.height > 1 do
        local response = new_bisection_response(match)
        validate_bisection_response(match, response)
        local valid = pcall(validate_bisection_response, match, swap_turn_children(response))
        assert(not valid or response.turn_left_node == response.turn_right_node, "a swapped response validated")
        advance_bisection(match, response)
    end
    local response = new_seal_response(match)
    local valid = pcall(validate_seal_response, tournament, match, swap_turn_children(response))
    assert(not valid or response.turn_left_node == response.turn_right_node, "a swapped seal validated")
    return validate_seal_response(tournament, match, response)
end

-- Trees made before a player moves collect through the player passed to each query, with the coordinates of
-- the bundle, including a period past zero.
do
    local function repeated_forest(height, value, value_height)
        local forest = hash_tree.frontier_forest(height, "keccak256")
        hash_tree.frontier_forest_pad_back(forest, value, 1 << (height - value_height), value_height)
        return forest
    end
    local mcycle_bundle = repeated_forest(LOG2_BUNDLE_MCYCLE_COUNT, keccak("mcycle leaf"), 0)
    local uarch_bundle = repeated_forest(LOG2_BUNDLE_UARCH_CYCLE_COUNT, keccak("uarch leaf"), 0)
    -- Four bundles per input and sixteen in the epoch
    local mcycle_height = LOG2_BUNDLE_MCYCLE_COUNT + 4
    local player = new_test_player({
        mcycle_height = mcycle_height,
        uarch_height = 22,
        periods_per_input = 4 << LOG2_BUNDLE_MCYCLE_COUNT,
    })
    -- Keep only roots so the queries must collect their bundles.
    player.mcycle_forest =
        repeated_forest(mcycle_height, hash_tree.frontier_forest_get_root_hash(mcycle_bundle), LOG2_BUNDLE_MCYCLE_COUNT)
    local uarch_forest =
        repeated_forest(22, hash_tree.frontier_forest_get_root_hash(uarch_bundle), LOG2_BUNDLE_UARCH_CYCLE_COUNT)
    local mcycle = player:new_mcycle_tree()
    local uarch = player:new_uarch_tree(3, 5, uarch_forest)
    local moved <close> = player:move()
    function moved:collect_mcycle_bundle(input, bundle)
        assert(self == moved and input == 2 and bundle == 0, "wrong mcycle collector context")
        return mcycle_bundle
    end
    function moved:collect_uarch_cycle_bundle(input, period, mcycle_offset)
        assert(self == moved and input == 3 and period == 5 and mcycle_offset == 2, "wrong uarch collector context")
        return uarch_bundle
    end
    -- The ninth bundle is the first of input 2
    hash_tree.verify_slice(mcycle:get_proof(moved, 8 << LOG2_BUNDLE_MCYCLE_COUNT))
    local position = 2 << LOG2_BUNDLE_UARCH_CYCLE_COUNT
    local left, right = uarch:get_child_hashes(moved, position, 1)
    assert(left == keccak("uarch leaf") and right == left, "wrong uarch children")
    hash_tree.verify_slice(uarch:get_proof(moved, position))
end

local base_state_hash, fake_state_hash = keccak("base"), keccak("fake")

-- A failed reconstruction must leave the commitment opaque and allow a valid retry.
do
    local bundle = hash_tree.frontier_forest(2, "keccak256")
    hash_tree.frontier_forest_pad_back(bundle, base_state_hash, 4)
    local tree = hash_tree.frontier_forest(2, "keccak256")
    hash_tree.frontier_forest_push_back(tree, hash_tree.frontier_forest_get_root_hash(bundle), 2)
    local replacement = hash_tree.frontier_forest(2, "keccak256")
    hash_tree.frontier_forest_pad_back(replacement, fake_state_hash, 4)
    tree = prt.new_tree(tree.height, 2, tree, function()
        return replacement
    end)
    local root = tree:get_root_hash()
    assert(not pcall(tree.get_proof, tree, nil, 0), "a mismatched bundle was installed")
    local hash, err = hash_tree.frontier_forest_get_node_hash(tree.forest, 0, 0)
    assert(hash == nil and err == "the node is below an opaque hash", "a failed expansion exposed a leaf")
    assert(not pcall(tree.get_node_hash, tree, nil, 0, 0), "a node query installed a mismatched bundle")
    assert(tree:get_root_hash() == root, "a failed expansion changed the commitment")
    replacement = bundle
    hash_tree.verify_slice(tree:get_proof(nil, 0))
end

for _, lie in ipairs({ 0, 1, 4, 6, 13, LEAVES - 1 }) do
    for _, bundled in ipairs({ false, true }) do
        local honest = new_synthetic_claim(base_state_hash, nil, nil, bundled)
        local liar = new_synthetic_claim(base_state_hash, lie, fake_state_hash, bundled)
        assert(honest.computation_hash ~= liar.computation_hash)
        -- honest opens first
        local divergence = walk(honest, liar)
        assert(divergence.leaf_index == lie, "walk missed the divergent state")
        assert(
            divergence.next_state_hashes[1] == base_state_hash and divergence.next_state_hashes[2] == fake_state_hash,
            "walk misattributed the states"
        )
        -- liar opens first: the same leaf, the claims swapped
        local mirrored = walk(liar, honest)
        assert(
            mirrored.leaf_index == lie
                and mirrored.next_state_hashes[1] == fake_state_hash
                and mirrored.next_state_hashes[2] == base_state_hash,
            "walk is not symmetric"
        )
        if lie == 0 then
            assert(
                divergence.agreed_state_hash == INITIAL_STATE_HASH and mirrored.agreed_state_hash == INITIAL_STATE_HASH,
                "wrong initial agreed state"
            )
        else
            assert(
                divergence.agreed_state_hash == honest.leaves[lie - 1]
                    and mirrored.agreed_state_hash == divergence.agreed_state_hash,
                "wrong agreed state"
            )
        end
    end
end

--------------------------------------------------------------------------------
-- Machine cache replay
--------------------------------------------------------------------------------

-- A real machine loaded from the stored machine named after its root hash.
local function load_real_machine(root_hash)
    return ephemeral_driver.load_machine(root_hash, cartesi.tohex(root_hash))
end

-- A real machine loaded from the contract's stored machine, and a copy of the contract's inputs.
local function new_contract_machine(contract)
    return { table.unpack(contract.inputs) }, load_real_machine(contract.initial_state_hash)
end

if arg[1] then
    local initial_state_hash = cartesi.fromhex(arg[1])
    local inputs = {}
    for i = 2, 4 do
        inputs[#inputs + 1] = fs.read_file(arg[i])
    end
    assert(#inputs >= 3, "machine cache tests require three inputs")
    local dapp_contract = {
        initial_state_hash = initial_state_hash,
        inputs = inputs,
        geometry = prt.new_geometry(10),
    }

    -- Epoch 0 starts from the template's checkpoint, which loads like a seal's checkpoint: the
    -- template machine with an empty output history. It replaces a leftover temporary checkpoint
    -- and keeps an existing one.
    do
        local checkpoint_directory = temporary_directory .. "/initial-checkpoint"
        local temporary_checkpoint = checkpoint_directory .. ".tmp"
        local _ <close> = setmetatable({}, {
            __close = function()
                for _, directory in ipairs({ checkpoint_directory, temporary_checkpoint }) do
                    if fs.exists(directory) then
                        for _, name in ipairs({ "epoch.json", "outputs-frontier.json", "leftover" }) do
                            if fs.exists(directory .. "/" .. name) then
                                fs.remove_file(directory .. "/" .. name)
                            end
                        end
                        if #fs.list_directory(directory) == 0 then
                            fs.remove_directory(directory)
                        else
                            cartesi.machine:remove_stored(directory)
                        end
                    end
                end
            end,
        })
        fs.create_directory(temporary_checkpoint)
        fs.write_file("leftover", temporary_checkpoint .. "/leftover")
        local template_directory = cartesi.tohex(initial_state_hash)
        prt.store_first_epoch_checkpoint(
            template_directory,
            dapp_contract.geometry,
            checkpoint_directory,
            initial_state_hash
        )
        assert(not fs.exists(temporary_checkpoint), "the template checkpoint left a temporary checkpoint")
        local manifest_text = fs.read_file(checkpoint_directory .. "/epoch.json")
        local template_dapp_contract, outputs_frontier, manifest = prt.load_epoch_checkpoint(checkpoint_directory)
        assert(template_dapp_contract.initial_state_hash == initial_state_hash, "checkpoint lost the template")
        assert(
            template_dapp_contract.geometry.log2_mcycles_per_period == dapp_contract.geometry.log2_mcycles_per_period,
            "checkpoint lost the geometry"
        )
        assert(
            manifest.input_count == 0
                and manifest.output_count == 0
                and hash_tree.frontier_get_leaf_count(outputs_frontier) == 0,
            "template checkpoint has a history"
        )
        do
            local started <close> = prt.new_player(template_dapp_contract, {
                driver = ephemeral_driver,
                reporter = new_reporter(),
                label = "template checkpoint",
                previous_outputs_frontier = outputs_frontier,
            })
            assert(started.epoch_pair.machine:get_root_hash() == initial_state_hash, "player did not start from it")
        end
        prt.store_first_epoch_checkpoint(
            template_directory,
            prt.new_geometry(11),
            checkpoint_directory,
            initial_state_hash
        )
        assert(
            fs.read_file(checkpoint_directory .. "/epoch.json") == manifest_text,
            "storing again replaced the checkpoint"
        )
    end

    -- A clone is durable only after its sync, so the template checkpoint is synced before its rename. A copy
    -- of crisium.player whose cartesi.machine records its stored-machine calls checks the order.
    do
        local checkpoint_directory = temporary_directory .. "/synced-checkpoint"
        local temporary_checkpoint = checkpoint_directory .. ".tmp"
        local _ <close> = setmetatable({}, {
            __close = function()
                if fs.exists(checkpoint_directory) then
                    fs.remove_file(checkpoint_directory .. "/epoch.json")
                    fs.remove_file(checkpoint_directory .. "/outputs-frontier.json")
                    cartesi.machine:remove_stored(checkpoint_directory)
                end
            end,
        })
        local calls = {}
        local recording_machine = setmetatable({}, {
            __call = function(_, ...)
                return cartesi.machine(...)
            end,
            __index = function(_, name)
                return function(_, ...)
                    calls[#calls + 1] = table.concat({ name, ... }, " ")
                    return cartesi.machine[name](cartesi.machine, ...)
                end
            end,
        })
        local loaded_player_module, loaded_cartesi = package.loaded["crisium.player"], package.loaded.cartesi
        package.loaded["crisium.player"] = nil
        package.loaded.cartesi = setmetatable({ machine = recording_machine }, { __index = cartesi })
        local loaded, recording_player_module = pcall(require, "crisium.player")
        package.loaded["crisium.player"], package.loaded.cartesi = loaded_player_module, loaded_cartesi
        assert(loaded, recording_player_module)
        recording_player_module.store_first_epoch_checkpoint(
            cartesi.tohex(initial_state_hash),
            dapp_contract.geometry,
            checkpoint_directory,
            initial_state_hash
        )
        local synced, renamed
        for i, call in ipairs(calls) do
            if call == "sync_stored " .. temporary_checkpoint then
                synced = synced or i
            elseif call == "rename_stored " .. temporary_checkpoint .. " " .. checkpoint_directory then
                renamed = i
            end
        end
        assert(renamed, "the template checkpoint was not renamed into place")
        assert(synced and synced < renamed, "the template checkpoint was renamed before its clone was synced")
    end

    -- The template was not produced by the player, so its hash is that of its contents rather than of its
    -- cached hash tree. Changing a byte of a copy's RAM leaves a cached hash tree that still describes the
    -- template the application names, and the copy is refused without a checkpoint.
    do
        local template_directory = temporary_directory .. "/stale-template"
        local checkpoint_directory = temporary_directory .. "/stale-template-checkpoint"
        local _ <close> = setmetatable({}, {
            __close = function()
                if fs.exists(checkpoint_directory .. ".tmp") then
                    cartesi.machine:remove_stored(checkpoint_directory .. ".tmp")
                end
                if fs.exists(template_directory) then
                    cartesi.machine:remove_stored(template_directory)
                end
            end,
        })
        cartesi.machine:clone_stored(cartesi.tohex(initial_state_hash), template_directory)
        local ram_filename
        do
            local template <close> = cartesi.machine(template_directory)
            ram_filename = template:get_initial_config().ram.backing_store.data_filename
        end
        local ram = assert(io.open(ram_filename, "r+b"))
        local byte = assert(ram:read(1), "template RAM is empty")
        assert(ram:seek("set", 0))
        assert(ram:write(string.char(~string.byte(byte) & 0xff)))
        assert(ram:close())
        local contents_hash
        do
            local template <close> = cartesi.machine(template_directory, { clear_hash_tree = true })
            contents_hash = template:get_root_hash()
        end
        assert(contents_hash ~= initial_state_hash, "changing the template RAM kept its hash")
        local code = catch_fatal(
            prt.store_first_epoch_checkpoint,
            template_directory,
            dapp_contract.geometry,
            checkpoint_directory,
            initial_state_hash
        )
        assert(
            code == errors.EXIT_SETUP_ERROR and not fs.exists(checkpoint_directory),
            "a template whose contents differ from its cached hash tree was accepted"
        )
    end

    -- The honest player whose claims the cases below compare against. Its cache keeps only entry zero, so
    -- every input lies in one gap.
    local honest_inputs, honest_machine = new_contract_machine(dapp_contract)
    local honest = new_test_player(dapp_contract.geometry, honest_machine, { machine_cache_capacity = 1 })
    seed_inputs(honest, honest_inputs)
    local honest_tree = new_mcycle_tree(honest)
    -- In a dispute, a forked player advances its agreed pair in idle time to the boundary where the dispute
    -- interval starts, and units start from that boundary.
    do
        local handlers = honest.event_handler
        local periods = dapp_contract.geometry.periods_per_input
        local mcycle_hash = honest_tree:get_root_hash()
        local boundary
        do
            local pair <close> = honest:new_machine_pair_at_epoch_input_offset(2)
            boundary = pair.machine:get_root_hash()
        end
        handlers.commit_mcycle_claim(honest)
        handlers.seal_divergence(honest, mcycle_hash, 2 * periods, keccak("other"))
        repeat
        until not handlers.idle(honest)
        assert(honest.agreed_entry.root_hash == boundary, "the forked pair reached a different boundary")
        do
            local pair <close> = honest:new_machine_pair_at_epoch_input_offset(2)
            assert(pair.machine:get_root_hash() == boundary, "a unit started from the wrong boundary")
        end
        handlers.reveal_bisection(honest, mcycle_hash, 0, dapp_contract.geometry.mcycle_height, keccak("other"))
        repeat
        until not handlers.idle(honest)
    end
    -- A cache too small for every boundary evicts some, and the claim does not change.
    local cached_inputs, cached_machine = new_contract_machine(dapp_contract)
    local cached = new_test_player(dapp_contract.geometry, cached_machine, { machine_cache_capacity = 2 })
    seed_inputs(cached, cached_inputs)
    local cached_tree = new_mcycle_tree(cached)
    assert(cached_tree:get_root_hash() == honest_tree:get_root_hash(), "cache policy changed the mcycle root")
    assert(honest_tree:get_root_hash() == fs.read_file(assert(arg[5])), "mcycle root differs from CLI")
    -- The epoch directory's layout once a player has committed its state.
    local function list_epoch_directory(epoch_directory)
        return table.concat(fs.list_directory(epoch_directory), ","),
            table.concat(fs.list_directory(epoch_directory .. "/entries"), ",")
    end
    local function stored_layout(input_count)
        return string.format(
            "entries,forests,frontier-%d.json,machine,machine-cache-%d.json,machine.backup,"
                .. "outputs-frontier-%d.json,state.json",
            input_count,
            input_count,
            input_count
        )
    end
    local function sealed_layout(input_count)
        return string.format(
            "entries,forests,machine,machine-cache-%d.json,mcycle-forest.json,outputs-frontier-%d.json,state.json",
            input_count,
            input_count
        )
    end
    -- Encodes responses as JSON, so responses from before and after a reopen compare as strings.
    local RESPONSE_SCHEMAS = {
        Claim = {
            computation_hash_left = "Base64",
            computation_hash_right = "Base64",
            final_state_hash_proof = "Proof",
        },
        OutputsMerkleRootProof = {
            iflags_y_data = "Base64",
            iflags_y_proof = "Proof",
            htif_tohost_data = "Base64",
            htif_tohost_proof = "Proof",
            tx_buffer_data = "Base64",
            tx_buffer_proof = "Proof",
        },
        Bisection = {
            turn_left_node = "Base64",
            turn_right_node = "Base64",
            turn_next_left_node = "Base64",
            turn_next_right_node = "Base64",
        },
    }
    local function encode_response(response, schema)
        return cartesi.tojson(response, -1, schema, RESPONSE_SCHEMAS)
    end
    -- Owns epoch directories, removing everything their layout creates when it closes.
    local function new_epoch_directory_owner()
        return setmetatable({}, {
            __close = function(directories)
                for _, directory in ipairs(directories) do
                    remove_epoch_directory(directory)
                end
            end,
        })
    end
    -- A new empty epoch directory and the owner that removes it.
    local function new_scope_epoch_directory()
        local owner = new_epoch_directory_owner()
        owner[1] = fs.create_temporary_directory(temporary_directory, "epoch-")
        return owner, owner[1]
    end
    -- Reopens a stored player and delivers its applied inputs again, as a restarted listener does before the
    -- player replays anything.
    local function reopen_stored_player(contract, label, directory, checkpoint_directory)
        local player <close> =
            new_stored_player(contract, label, directory, { checkpoint_directory = checkpoint_directory })
        for i = 1, player.input_count do
            player.event_handler.input_added(player, i - 1, fixture_input(contract.inputs[i]))
        end
        return player:move()
    end
    -- Removing an epoch's files rejects a directory that holds a name the layout does not create, as one a
    -- mistaken --state names, before anything is removed.
    do
        local _ <close>, epoch_directory = new_scope_epoch_directory()
        local foreign_path = epoch_directory .. "/z-other"
        fs.create_directory(epoch_directory .. "/forests")
        fs.write_file("ledger", epoch_directory .. "/forests/ledger")
        fs.write_file("other", foreign_path)
        local code, message =
            catch_fatal(prt.remove_epoch_files, temporary_directory .. "/no-checkpoint", epoch_directory)
        assert(code == errors.EXIT_STATE_ERROR and message:find("layout does not create: z-other", 1, true), message)
        assert(fs.exists(epoch_directory .. "/forests/ledger"), "a rejected directory lost a file")
        fs.remove_file(epoch_directory .. "/forests/ledger")
        fs.remove_file(foreign_path)
    end
    -- An error while a stored machine is cloned or an input runs leaves the disk as a crash would.
    -- Reopening restores the boundary state.json records and removes what the error left.
    do
        -- Forwards every method to the epoch machine, except the one a case makes fail.
        local function inject(player, name, fails)
            local machine = player.epoch_pair.machine
            player.epoch_pair.machine = setmetatable({}, {
                __index = function(_, method)
                    return function(_, ...)
                        if method == name and fails(...) then
                            error("injected " .. name .. " failure")
                        end
                        return machine[method](machine, ...)
                    end
                end,
            })
        end
        local input_path = fixture_input(inputs[1])
        for _, case in ipairs({
            -- The backup's sync fails after the state records the input, so reopening keeps the input.
            {
                "sync_stored",
                function(directory)
                    return directory:find("%.backup$")
                end,
                1,
            },
            -- The input fails after its delivery has changed the machine.
            {
                "collect_mcycle_root_hashes",
                function()
                    return true
                end,
                0,
            },
            -- The new entry's sync fails after the input has run, before the state records it.
            {
                "sync_stored",
                function(directory)
                    return directory:find("/entries/1$")
                end,
                0,
            },
        }) do
            local _ <close>, epoch_directory = new_scope_epoch_directory()
            do
                local stored <close> = new_stored_player(dapp_contract, "stored", epoch_directory)
                inject(stored, case[1], case[2])
                local completed, failure = pcall(add_input, stored, 0, input_path)
                assert(
                    not completed and tostring(failure):find("injected " .. case[1] .. " failure", 1, true),
                    tostring(failure)
                )
            end
            local recorded = case[3]
            local state = cartesi.fromjson(fs.read_file(epoch_directory .. "/state.json"))
            do
                local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
                assert(reopened.input_count == recorded, "reopening did not keep the recorded inputs")
                assert(
                    reopened.epoch_pair.machine:get_root_hash() == cartesi.fromhex(state.root_hash),
                    "reopening did not restore the recorded boundary"
                )
                assert(
                    recorded > 0 or state.root_hash == cartesi.tohex(initial_state_hash),
                    "a failed input was recorded"
                )
            end
            local layout, entries = list_epoch_directory(epoch_directory)
            assert(layout == stored_layout(recorded), "reopening left " .. layout)
            assert(entries == (recorded > 0 and "0,1" or "0"), "reopening left entries " .. entries)
        end
        -- A backup whose sync failed is not durable, so after a power loss its cached hash tree can match the
        -- recorded boundary while its contents do not. Corrupting its RAM simulates that. Reopening rehashes it
        -- and restores the epoch machine, which was synced at the boundary.
        do
            local _ <close>, epoch_directory = new_scope_epoch_directory()
            do
                local stored <close> = new_stored_player(dapp_contract, "stored", epoch_directory)
                inject(stored, "sync_stored", function(directory)
                    return directory:find("%.backup$")
                end)
                assert(not pcall(add_input, stored, 0, input_path), "the injected backup sync failure was lost")
            end
            local ram_filename
            do
                local backup <close> = cartesi.machine(epoch_directory .. "/machine.backup")
                ram_filename = backup:get_initial_config().ram.backing_store.data_filename
            end
            local ram = assert(io.open(ram_filename, "r+b"))
            local byte = assert(ram:read(1), "backup RAM is empty")
            assert(ram:seek("set", 0))
            assert(ram:write(string.char(~string.byte(byte) & 0xff)))
            assert(ram:close())
            local state = cartesi.fromjson(fs.read_file(epoch_directory .. "/state.json"))
            do
                local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
                assert(reopened.input_count == 1, "reopening did not keep the recorded input")
            end
            local epoch_machine <close> = cartesi.machine(epoch_directory .. "/machine", { clear_hash_tree = true })
            assert(
                epoch_machine:get_root_hash() == cartesi.fromhex(state.root_hash),
                "reopening restored the epoch machine from a torn backup"
            )
        end
        -- A stored machine that was not synced before a power loss can keep a cached hash tree that does not
        -- match its contents. Copying the cached hash tree of the epoch's first entry, a machine of the same
        -- configuration in another state, simulates that. Reopening rebuilds the hash tree of the copy it
        -- keeps: the backup when it holds the boundary, the epoch machine when the backup is gone.
        for _, stale in ipairs({ "machine.backup", "machine" }) do
            local _ <close>, epoch_directory = new_scope_epoch_directory()
            do
                local stored <close> = new_stored_player(dapp_contract, "stored", epoch_directory)
                add_input(stored, 0, input_path)
            end
            local entry_directory = epoch_directory .. "/entries/0"
            local stale_directory = epoch_directory .. "/" .. stale
            for _, name in ipairs(fs.list_directory(stale_directory)) do
                if name ~= "config.json" and not name:find("%.bin$") then
                    fs.write_file(fs.read_file(entry_directory .. "/" .. name), stale_directory .. "/" .. name)
                end
            end
            if stale == "machine" then
                cartesi.machine:remove_stored(epoch_directory .. "/machine.backup")
            end
            local state = cartesi.fromjson(fs.read_file(epoch_directory .. "/state.json"))
            do
                local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
                assert(
                    reopened.epoch_pair.machine:get_root_hash() == cartesi.fromhex(state.root_hash),
                    "reopening trusted the cached hash tree of " .. stale
                )
            end
            local layout = list_epoch_directory(epoch_directory)
            assert(layout == stored_layout(1), "reopening left " .. layout)
        end
        -- A temporary pair that fails to load removes its clone.
        local _ <close>, epoch_directory = new_scope_epoch_directory()
        do
            local stored <close> = new_stored_player(dapp_contract, "stored", epoch_directory)
            stored.machine_cache.entries[1].root_hash = keccak("wrong entry")
            assert(catch_fatal(stored.new_machine_pair_at_epoch_input_offset, stored, 0) == errors.EXIT_STATE_ERROR)
            local layout = list_epoch_directory(epoch_directory)
            assert(layout == stored_layout(0), "a failed temporary pair left " .. layout)
        end
    end
    -- A player on stored machines, reopened from its epoch directory before each input, builds the
    -- same claim. It rolls back the rejected input on disk and replays bundles from its entries. A
    -- repeated event for an input it already applied changes nothing. Reopened after the seal, it
    -- gives the same responses without collecting the bundles it opened before.
    local input_files = {}
    for i, data in ipairs(inputs) do
        input_files[i] = fixture_input(data)
    end
    -- A stored player runs its inputs in idle time and stores no input. Reopened with an input still pending,
    -- it is at its last applied boundary without knowing where any input is, and takes every input again
    -- from the events a restarted listener delivers.
    do
        local _ <close>, deferred_directory = new_scope_epoch_directory()
        do
            local deferring <close> = new_stored_player(dapp_contract, "deferring", deferred_directory)
            deferring.event_handler.input_added(deferring, 0, input_files[1])
            deferring.event_handler.input_added(deferring, 1, input_files[2])
            assert(deferring.event_handler.idle(deferring), "idle ran past a pending input")
        end
        local _ <close>, immediate_directory = new_scope_epoch_directory()
        local expected
        do
            local immediate <close> = new_stored_player(dapp_contract, "immediate", immediate_directory)
            add_input(immediate, 0, input_files[1])
            expected = { immediate.epoch_pair.machine:get_root_hash() }
            add_input(immediate, 1, input_files[2])
            expected[2] = immediate.epoch_pair.machine:get_root_hash()
        end
        local reopened <close> = new_stored_player(dapp_contract, "reopened", deferred_directory)
        assert(
            reopened.input_count == 1
                and reopened.pending_input_count == 0
                and reopened.epoch_pair.machine:get_root_hash() == expected[1],
            "reopening did not restore the applied boundary"
        )
        assert(
            not fs.exists(deferred_directory .. "/inputs") and next(reopened.input_paths) == nil,
            "reopening kept an input or where one is"
        )
        reopened.event_handler.input_added(reopened, 0, input_files[1])
        reopened.event_handler.input_added(reopened, 1, input_files[2])
        assert(not reopened.event_handler.idle(reopened), "idle left a redelivered input unrun")
        assert(reopened.epoch_pair.machine:get_root_hash() == expected[2], "a redelivered input changed the epoch")
    end
    -- After a reorg deeper than the input policy, the chain delivers an input that ran with other bytes. The
    -- listener stops on it, since the epoch's input file holds the bytes that ran (bridge-test.lua). A reopened
    -- sealed stored player raises an error on another input count.
    do
        local _ <close>, epoch_directory = new_scope_epoch_directory()
        do
            local stored <close> = new_stored_player(dapp_contract, "replaced", epoch_directory)
            add_input(stored, 0, input_files[1])
        end
        do
            local reopened <close> = new_stored_player(dapp_contract, "replaced", epoch_directory)
            reopened.event_handler.input_added(reopened, 0, input_files[1])
            reopened.event_handler.epoch_sealed(reopened, 1)
        end
        local reopened <close> = new_stored_player(dapp_contract, "replaced", epoch_directory)
        local code, message = catch_fatal(reopened.event_handler.epoch_sealed, reopened, 2)
        assert(
            code == errors.EXIT_CHAIN_ERROR and message:find("sealed input count mismatch", 1, true),
            "a sealed epoch accepted another count"
        )
        reopened.event_handler.input_added(reopened, 0, input_files[1])
        reopened.event_handler.epoch_sealed(reopened, 1)
    end
    do
        local _ <close>, epoch_directory = new_scope_epoch_directory()
        local sealed = {}
        for i = 1, #input_files do
            local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
            assert(reopened.input_count == i - 1, "reopening lost or invented inputs")
            for j = 1, i do
                add_input(reopened, j - 1, input_files[j])
            end
        end
        -- The seal stores the checkpoint the next epoch loads before it commits. It replaces a
        -- leftover temporary checkpoint. A failure after the checkpoint leaves the epoch open, and the
        -- resent seal keeps the complete checkpoint.
        local checkpoint_directory = temporary_directory .. "/sealed-checkpoint"
        local temporary_checkpoint = checkpoint_directory .. ".tmp"
        local _ <close> = setmetatable({}, {
            __close = function()
                for _, directory in ipairs({ checkpoint_directory, temporary_checkpoint }) do
                    if fs.exists(directory) then
                        for _, name in ipairs({ "epoch.json", "outputs-frontier.json", "leftover" }) do
                            if fs.exists(directory .. "/" .. name) then
                                fs.remove_file(directory .. "/" .. name)
                            end
                        end
                        if #fs.list_directory(directory) == 0 then
                            fs.remove_directory(directory)
                        else
                            cartesi.machine:remove_stored(directory)
                        end
                    end
                end
            end,
        })
        fs.create_directory(temporary_checkpoint)
        fs.write_file("leftover", temporary_checkpoint .. "/leftover")
        do
            local sealing <close> = new_stored_player(
                dapp_contract,
                "sealing",
                epoch_directory,
                { checkpoint_directory = checkpoint_directory }
            )
            local forest_store = hash_tree.frontier_forest_store
            hash_tree.frontier_forest_store = function()
                error("injected seal failure")
            end
            local sealed_ok = pcall(sealing.event_handler.epoch_sealed, sealing, #input_files)
            hash_tree.frontier_forest_store = forest_store
            assert(not sealed_ok, "the injected seal failure did not fail")
            assert(
                fs.exists(checkpoint_directory) and not fs.exists(temporary_checkpoint),
                "the seal did not replace the leftover temporary checkpoint"
            )
        end
        do
            local reopened <close> = new_stored_player(
                dapp_contract,
                "reopened",
                epoch_directory,
                { checkpoint_directory = checkpoint_directory }
            )
            assert(reopened.epoch_pair, "a seal that failed before its commit sealed the epoch")
            local root_hash = reopened.epoch_pair.machine:get_root_hash()
            reopened.event_handler.input_added(reopened, #input_files - 1, input_files[#input_files])
            assert(
                reopened.input_count == #input_files and reopened.epoch_pair.machine:get_root_hash() == root_hash,
                "a repeated input event changed the epoch"
            )
            reopened.event_handler.epoch_sealed(reopened, #input_files)
            local stored_tree = reopened:new_mcycle_tree()
            assert(
                stored_tree:get_root_hash() == honest_tree:get_root_hash(),
                "reopening between inputs changed the claim"
            )
            sealed.claim = encode_response(reopened.event_handler.commit_mcycle_claim(reopened), "Claim")
            sealed.opened_proof =
                encode_response(stored_tree:get_proof(reopened, dapp_contract.geometry.periods_per_input), "Proof")
            sealed.outputs_merkle_root_proof =
                encode_response(reopened.event_handler.prove_outputs_merkle_root(reopened), "OutputsMerkleRootProof")
            local final_leaf = (1 << stored_tree.height) - 1
            local final_state_hash = stored_tree:get_node_hash(reopened, final_leaf, 0)
            assert(
                final_state_hash == honest_tree:get_node_hash(honest, final_leaf, 0),
                "stored machines changed the final state"
            )
            local machine <close> = cartesi.machine(epoch_directory .. "/machine")
            assert(machine:get_root_hash() == final_state_hash, "the epoch directory does not hold the final machine")
            -- The checkpoint the seal kept.
            local next_dapp_contract, outputs_frontier, manifest = prt.load_epoch_checkpoint(checkpoint_directory)
            assert(next_dapp_contract.initial_state_hash == final_state_hash, "checkpoint lost the final machine")
            assert(manifest.input_count == #input_files, "checkpoint input count mismatch")
            assert(
                hash_tree.frontier_get_root_hash(outputs_frontier)
                    == hash_tree.frontier_get_root_hash(reopened.outputs_frontier),
                "checkpoint lost the output history"
            )
            assert(manifest.output_count > 0, "the fixture produced no outputs")
            -- A fresh player that loads the checkpoint continues into an epoch with no new outputs, whose seal
            -- keeps the inherited outputs frontier.
            do
                local _ <close>, continued_directory = new_scope_epoch_directory()
                local continuation_checkpoint = temporary_directory .. "/continuation-checkpoint"
                local _ <close> = setmetatable({}, {
                    __close = function()
                        if fs.exists(continuation_checkpoint) then
                            fs.remove_file(continuation_checkpoint .. "/epoch.json")
                            fs.remove_file(continuation_checkpoint .. "/outputs-frontier.json")
                            cartesi.machine:remove_stored(continuation_checkpoint)
                        end
                    end,
                })
                local continued <close> = new_stored_player(next_dapp_contract, "continuation", continued_directory, {
                    previous_outputs_frontier = outputs_frontier,
                    checkpoint_directory = continuation_checkpoint,
                })
                continued.event_handler.epoch_sealed(continued, 0)
                local _, _, continuation = prt.load_epoch_checkpoint(continuation_checkpoint)
                assert(
                    continuation.final_state_hash == manifest.final_state_hash
                        and continuation.outputs_merkle_root == manifest.outputs_merkle_root,
                    "an epoch without outputs changed the checkpoint"
                )
            end
        end
        -- Scratch from the last snapshot and pair stays until a reopen, which removes it.
        do
            local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
            assert(reopened.input_count == #input_files, "reopening lost inputs")
            assert(reopened.mcycle_forest and not reopened.epoch_pair, "reopening did not restore the seal")
            assert(#reopened.uarch_claims == 0, "reopening invented a uarch claim")
            reopened.event_handler.epoch_sealed(reopened, #input_files)
            assert(
                encode_response(reopened.event_handler.commit_mcycle_claim(reopened), "Claim") == sealed.claim,
                "reopening changed the claim"
            )
            assert(
                encode_response(
                    reopened:new_mcycle_tree():get_proof(reopened, dapp_contract.geometry.periods_per_input),
                    "Proof"
                ) == sealed.opened_proof,
                "reopening changed an opened bundle"
            )
            assert(
                encode_response(reopened.event_handler.prove_outputs_merkle_root(reopened), "OutputsMerkleRootProof")
                    == sealed.outputs_merkle_root_proof,
                "reopening changed the outputs Merkle root proof"
            )
        end
        -- A failed tree registration must still close the resources acquired during reopening.
        do
            local methods = getmetatable(honest).__index
            local original = methods.new_mcycle_tree
            local failed_player, failed_cache
            local closes = 0
            function methods:new_mcycle_tree()
                failed_player, failed_cache = self, self.machine_cache
                local close = failed_cache.close
                function failed_cache.close(closing_cache)
                    closes = closes + 1
                    return close(closing_cache)
                end
                error("injected tree registration failure")
            end
            local opened, failure = pcall(new_stored_player, dapp_contract, "failed", epoch_directory)
            methods.new_mcycle_tree = original
            assert(not opened and tostring(failure):find("injected tree registration failure", 1, true))
            assert(closes == 1 and not failed_cache.entries, "failed registration did not close its cache exactly once")
            assert(not failed_player.machine_cache, "failed registration retained its cache")
        end
        -- The stored player answers as the honest player on forked machines sealed on the same inputs.
        assert(
            encode_response(honest.event_handler.commit_mcycle_claim(honest), "Claim") == sealed.claim,
            "stored machines changed the claim"
        )
        assert(
            encode_response(honest.event_handler.prove_outputs_merkle_root(honest), "OutputsMerkleRootProof")
                == sealed.outputs_merkle_root_proof,
            "stored machines changed the outputs Merkle root proof"
        )
        local layout = list_epoch_directory(epoch_directory)
        assert(layout == sealed_layout(3), "reopening left unexpected files: " .. layout)
        -- A sealed stored player advances its agreed pair in idle time toward the start of the mcycle claim's
        -- dispute interval, once the interval lies inside one gap between cache entries, and units start from
        -- it. The pair is dropped when the interval moves before it or out of the gap, and a reopen removes it.
        do
            local mcycle_hash = honest_tree:get_root_hash()
            local periods = dapp_contract.geometry.periods_per_input
            local agreed_directory = epoch_directory .. "/agreed"
            local boundaries = {}
            -- Only entry zero remains in memory, so every input lies in one gap.
            local function new_gapped_player()
                local player = reopen_stored_player(dapp_contract, "disputing", epoch_directory)
                for _, retained in ipairs(player.machine_cache.entries) do
                    boundaries[retained.epoch_input_offset] = retained.root_hash
                end
                player.machine_cache.entries = { player.machine_cache.entries[1] }
                return player
            end
            local function no_agreed_pair(player)
                return not player.agreed_pair
                    and not fs.exists(agreed_directory)
                    and not fs.exists(agreed_directory .. ".backup")
            end
            do
                local disputing <close> = new_gapped_player()
                local handlers = disputing.event_handler
                -- At the claim's root, the dispute interval spans the epoch and includes the gap's first entry.
                local height = dapp_contract.geometry.mcycle_height
                handlers.reveal_bisection(disputing, mcycle_hash, 0, height, keccak("other"))
                assert(not handlers.idle(disputing) and no_agreed_pair(disputing), "a pair started outside a gap")
                disputing.bisection = { computation_hash = mcycle_hash, position = 2 * periods, height = 1 }
                repeat
                until not handlers.idle(disputing)
                assert(disputing.agreed_entry.root_hash == boundaries[2], "the pair reached a different boundary")
                do
                    local pair <close> = disputing:new_machine_pair_at_epoch_input_offset(2)
                    assert(pair.machine:get_root_hash() == boundaries[2], "a unit started from the wrong boundary")
                end
                disputing.bisection = { computation_hash = mcycle_hash, position = periods, height = 1 }
                repeat
                until not handlers.idle(disputing)
                assert(disputing.agreed_entry.root_hash == boundaries[1], "the pair did not restart from its gap")
                disputing.bisection = { computation_hash = mcycle_hash, position = 0, height = height }
                assert(not handlers.idle(disputing) and no_agreed_pair(disputing), "a pair outside one gap was kept")
            end
            do
                local reopened <close> = new_gapped_player()
                assert(no_agreed_pair(reopened), "reopening kept the agreed pair")
            end
        end
        -- Two uarch claims over equal hashes, one of them with an opened bundle.
        local bundle = hash_tree.frontier_forest(LOG2_BUNDLE_UARCH_CYCLE_COUNT, "keccak256")
        local isolated_leaf = keccak("isolated claim forest")
        hash_tree.frontier_forest_pad_back(bundle, isolated_leaf)
        local bundle_root = hash_tree.frontier_forest_get_root_hash(bundle)
        do
            local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
            assert(reopened.mcycle_forest.directory == epoch_directory .. "/forests/mcycle")
            for period = 0, 1 do
                local forest = hash_tree.frontier_forest(dapp_contract.geometry.uarch_height, "keccak256")
                hash_tree.frontier_forest_pad_back(forest, bundle_root, nil, bundle.height)
                local claim = {
                    epoch_input_offset = 0,
                    input_period_offset = period,
                    tree = reopened:new_uarch_tree(0, period, forest),
                }
                reopened.uarch_claims[#reopened.uarch_claims + 1] = claim
                reopened:store_uarch_claim(claim)
                assert(forest.directory == epoch_directory .. "/forests/uarch-0-" .. period)
            end
            hash_tree.frontier_forest_expand_leaf(reopened.uarch_claims[1].tree.forest, 0, bundle)
        end
        -- A claim that failed before state.json named it and temporary files are removed on reopen, and the
        -- opened bundle is kept.
        fs.create_directory(epoch_directory .. "/forests/uarch-9-9")
        fs.write_file("leftover", epoch_directory .. "/forests/uarch-9-9/leftover.json")
        fs.write_file("leftover", epoch_directory .. "/uarch-9-9.json")
        fs.write_file("leftover", epoch_directory .. "/forests/uarch-0-0/leftover.tmp.file")
        do
            local reopened <close> = new_stored_player(dapp_contract, "reopened", epoch_directory)
            assert(table.concat(fs.list_directory(epoch_directory .. "/forests"), ",") == "mcycle,uarch-0-0,uarch-0-1")
            assert(not fs.exists(epoch_directory .. "/uarch-9-9.json"))
            assert(not fs.exists(epoch_directory .. "/forests/uarch-0-0/leftover.tmp.file"))
            assert(
                hash_tree.frontier_forest_get_node_hash(reopened.uarch_claims[1].tree.forest, 0, 0) == isolated_leaf,
                "reopening lost an opened bundle"
            )
        end
        local state_path = epoch_directory .. "/state.json"
        local state = fs.read_file(state_path)
        local old_state, replacements = state:gsub('"version": 8', '"version": 7', 1)
        assert(replacements == 1, "epoch state did not record its new layout version")
        fs.write_file(old_state, state_path)
        local code, message = catch_fatal(new_stored_player, dapp_contract, "old layout", epoch_directory)
        fs.write_file(state, state_path)
        assert(
            code == errors.EXIT_STATE_ERROR
                and message:find(
                    "epoch directory "
                        .. epoch_directory
                        .. " has state version 7, and this crisium reads only version 8",
                    1,
                    true
                ),
            message
        )
        -- Reopening a directory for another initial machine fails and leaves the directory untouched.
        local other_contract = {
            initial_state_hash = cartesi.keccak256("other initial machine"),
            inputs = dapp_contract.inputs,
            geometry = dapp_contract.geometry,
        }
        local listing = table.concat(fs.list_directory(epoch_directory), ",")
        code, message = catch_fatal(new_stored_player, other_contract, "other machine", epoch_directory)
        assert(code == errors.EXIT_STATE_ERROR and message:find("starts from a different machine", 1, true), message)
        assert(table.concat(fs.list_directory(epoch_directory), ",") == listing, "a rejected directory changed")
        assert(fs.read_file(state_path) == state, "a rejected directory changed its state")
    end
    -- A crash can stop the player between any two steps of an input. Each step clones the epoch
    -- directory as a crash there would leave it. Reopening every clone must recover the state of the
    -- boundary before or after that input, as the uninterrupted run recorded it. The first clone of
    -- each kind, by input, snapshot, and recovered boundary, then delivers the next input, which must
    -- reach the next recorded boundary. Clones need reflinks, so without them the test fails, or with
    -- PRT_REQUIRE_REFLINKS=no, is skipped. A clone shows what the page cache held, which recovery may
    -- rely on only once synced: it trusts the epoch machine only when no snapshot remains, which
    -- happens after its sync.
    do
        local _ <close>, epoch_directory = new_scope_epoch_directory()
        -- GNU cp clones with --reflink=always, and macOS's own cp with -c. The probe clones a file,
        -- since copying an empty directory succeeds without attempting a clone.
        local clone_command
        local probe_source <close>, probe_source_path = fs.write_scope_temp_file("probe") -- luacheck: ignore 211
        for _, command in ipairs({ "cp -a --reflink=always", "/bin/cp -cR" }) do
            local probe = temporary_directory .. "/clone-probe"
            local cloned = os.execute(string.format("%s %q %q 2>/dev/null", command, probe_source_path, probe))
            if fs.exists(probe) then
                fs.remove_file(probe)
            end
            if cloned and not clone_command then
                clone_command = command
            end
        end
        if not clone_command then
            assert(
                os.getenv("PRT_REQUIRE_REFLINKS") == "no",
                "the crash cut points need reflinks in TMPDIR, and PRT_REQUIRE_REFLINKS=no skips them"
            )
            print("player-test: skipping crash cut points without reflinks")
        else
            -- What the player recovers at a boundary: inputs, epoch machine, claim forest frontier, and cache.
            local function describe_state(player)
                local frontier = player.epoch_builder.frontier
                local parts = {
                    tostring(player.input_count),
                    cartesi.tohex(player.epoch_pair.machine:get_root_hash()),
                    tostring(hash_tree.frontier_forest_get_leaf_count(frontier)),
                    fs.read_file(player.epoch_directory .. "/" .. player.state_files.machine_cache),
                    cartesi.tohex(hash_tree.frontier_get_root_hash(player.outputs_frontier)),
                }
                for epoch_input_offset = 0, player.input_count - 1 do
                    parts[#parts + 1] = cartesi.tohex(keccak(player:read_input(epoch_input_offset)))
                end
                for level = 1, frontier.height + 1 do
                    if frontier[level] then
                        parts[#parts + 1] = level .. ":" .. cartesi.tohex(frontier[level].hash)
                    end
                end
                return table.concat(parts, "|")
            end
            -- Describes what a sealed player recovers (its claim, output history, cache, outputs Merkle
            -- root proof, and uarch claims).
            local function describe_sealed_state(player)
                local parts = {
                    tostring(player.input_count),
                    tostring(player.output_count),
                    cartesi.tohex(player.final_state_hash),
                    cartesi.tohex(hash_tree.frontier_forest_get_root_hash(player.mcycle_forest)),
                    cartesi.tohex(hash_tree.frontier_get_root_hash(player.outputs_frontier)),
                    fs.read_file(player.epoch_directory .. "/" .. player.state_files.machine_cache),
                    encode_response(player.event_handler.prove_outputs_merkle_root(player), "OutputsMerkleRootProof"),
                }
                for _, claim in ipairs(player.uarch_claims) do
                    parts[#parts + 1] = string.format(
                        "%d:%d:%s",
                        claim.epoch_input_offset,
                        claim.input_period_offset,
                        cartesi.tohex(claim.tree:get_root_hash())
                    )
                end
                return table.concat(parts, "|")
            end
            local cuts, references, processing, cutting, cut_forests = {}, {}, 0, true, false
            local copies <close> = new_epoch_directory_owner()
            -- Copies with cp, since a copy must not take the locks the loaded epoch machine holds.
            local function cut(step)
                if not cutting then
                    return
                end
                local copy = temporary_directory .. "/crash-" .. (#cuts + 1)
                assert(os.execute(string.format("%s %q %q", clone_command, epoch_directory, copy)))
                copies[#copies + 1] = copy
                cuts[#cuts + 1] = {
                    directory = copy,
                    step = step,
                    processing = processing,
                    snapshot = fs.exists(epoch_directory .. "/machine.backup"),
                }
                return copy
            end
            local saved = {}
            -- Cut the creation and store of a uarch claim's directory, and the opening of a bundle.
            -- Large epoch forest stores are covered by the hash-tree spec.
            local filesystem_steps =
                { "create_directory", "clone_file", "rename_file", "remove_file", "sync_directory" }
            for _, name in ipairs(filesystem_steps) do
                saved[name] = fs[name]
                fs[name] = function(path, ...)
                    if cut_forests or processing == "uarch" or not path:find("/forests", 1, true) then
                        cut(name)
                    end
                    return saved[name](path, ...)
                end
            end
            do
                local crashing <close> = new_stored_player(dapp_contract, "crashing", epoch_directory)
                references[0] = describe_state(crashing)
                local machine = crashing.epoch_pair.machine
                local steps = {
                    clone_stored = true,
                    sync_stored = true,
                    remove_stored = true,
                    rename_stored = true,
                    send_cmio_response = true,
                }
                crashing.epoch_pair.machine = setmetatable({}, {
                    __index = function(_, method)
                        return function(_, ...)
                            if steps[method] then
                                cut(method)
                            end
                            return machine[method](machine, ...)
                        end
                    end,
                })
                -- The first input is accepted and the second rejected, so both outcomes are cut. The
                -- third input records the boundary a continuation after the second must reach.
                for i = 1, 3 do
                    processing, cutting = i - 1, i < 3
                    add_input(crashing, i - 1, input_files[i])
                    references[i] = describe_state(crashing)
                end
                -- The seal, and the store of a uarch claim built beforehand, are cut as well.
                processing, cutting = "seal", true
                crashing.event_handler.epoch_sealed(crashing, 3)
                references.sealed = describe_sealed_state(crashing)
                cutting = false
                local built = crashing:build_uarch_cycle_computation_hash(0, 0)
                crashing.build_uarch_cycle_computation_hash = function()
                    return built
                end
                processing, cutting = "uarch", true
                crashing.event_handler.commit_uarch_claim(crashing, 0, 0)
                references.uarch = describe_sealed_state(crashing)
                -- The opening of a uarch bundle is cut too. A bundle opened before a crash is not collected again.
                local uarch_tree = crashing.uarch_claims[1].tree
                processing, cut_forests = "opening", true
                references.opened = encode_response(uarch_tree:get_proof(crashing, 0), "Proof")
                cut_forests = false
                references.bisection = encode_response(
                    crashing.event_handler.reveal_bisection(
                        crashing,
                        uarch_tree:get_root_hash(),
                        0,
                        uarch_tree.height,
                        keccak("other left node")
                    ),
                    "Bisection"
                )
                references.opened_directory = cut("opened")
                cuts[#cuts] = nil
                cutting = false
            end
            for name, original in pairs(saved) do
                fs[name] = original
            end
            local continued = {}
            -- A crash during the seal recovers the last boundary or the seal. A crash while storing a
            -- uarch claim recovers the seal, with or without the claim. A recovered claim is not rebuilt.
            -- A crash while opening a uarch bundle recovers the claim, and the bundle opens to the same proof.
            local function check_sealing_crash(crash)
                local reopened <close> = reopen_stored_player(dapp_contract, "reopened", crash.directory)
                local where = "reopening after a crash at " .. crash.step .. " while storing " .. crash.processing
                local kind
                if not reopened.mcycle_forest then
                    assert(crash.processing == "seal", where .. " lost the seal")
                    assert(describe_state(reopened) == references[3], where .. " recovered a different state")
                    assert(list_epoch_directory(crash.directory) == stored_layout(3), where .. " left files")
                    kind = "seal:open"
                elseif #reopened.uarch_claims == 0 then
                    assert(describe_sealed_state(reopened) == references.sealed, where .. " recovered a different seal")
                    kind = crash.processing .. ":sealed"
                else
                    assert(crash.processing ~= "seal", where .. " invented a uarch claim")
                    reopened.build_uarch_cycle_computation_hash = function()
                        error("reopening lost the uarch claim")
                    end
                    assert(describe_sealed_state(reopened) == references.uarch, where .. " recovered a different claim")
                    if crash.processing == "opening" then
                        -- An interrupted opening may collect its bundle again.
                        assert(
                            encode_response(reopened.uarch_claims[1].tree:get_proof(reopened, 0), "Proof")
                                == references.opened,
                            where .. " changed an opened uarch bundle"
                        )
                        kind = "opening"
                    else
                        reopened.event_handler.commit_uarch_claim(reopened, 0, 0)
                        kind = "uarch:claimed"
                    end
                end
                if not continued[kind] then
                    continued[kind] = true
                    if kind == "seal:open" then
                        reopened.event_handler.epoch_sealed(reopened, 3)
                        assert(describe_sealed_state(reopened) == references.sealed, where .. " sealed differently")
                    elseif kind == "uarch:sealed" then
                        reopened.event_handler.commit_uarch_claim(reopened, 0, 0)
                        assert(describe_sealed_state(reopened) == references.uarch, where .. " built another claim")
                    end
                end
            end
            for _, crash in ipairs(cuts) do
                if type(crash.processing) == "string" then
                    check_sealing_crash(crash)
                end
            end
            do
                local reopened <close> = reopen_stored_player(dapp_contract, "reopened", references.opened_directory)
                reopened.build_uarch_cycle_computation_hash = function()
                    error("reopening lost the uarch claim")
                end
                reopened.collect_uarch_cycle_bundle = function()
                    error("reopening lost an opened uarch bundle")
                end
                local uarch_tree = reopened.uarch_claims[1].tree
                assert(
                    encode_response(uarch_tree:get_proof(reopened, 0), "Proof") == references.opened,
                    "reopening changed an opened uarch bundle"
                )
                assert(
                    encode_response(
                        reopened.event_handler.reveal_bisection(
                            reopened,
                            uarch_tree:get_root_hash(),
                            0,
                            uarch_tree.height,
                            keccak("other left node")
                        ),
                        "Bisection"
                    ) == references.bisection,
                    "reopening changed a uarch bisection"
                )
            end
            for _, crash in ipairs(cuts) do
                if type(crash.processing) == "string" then
                    goto next_crash
                end
                do
                    local reopened <close> = reopen_stored_player(dapp_contract, "reopened", crash.directory)
                    local boundary = reopened.input_count
                    assert(
                        boundary == crash.processing or boundary == crash.processing + 1,
                        "reopening after a crash at " .. crash.step .. " recovered the wrong boundary"
                    )
                    assert(
                        describe_state(reopened) == references[boundary],
                        "reopening after a crash at " .. crash.step .. " recovered a different state"
                    )
                    local entries = {}
                    for i, reopened_entry in ipairs(reopened.machine_cache.entries) do
                        entries[i] = tostring(reopened_entry.epoch_input_offset)
                    end
                    table.sort(entries)
                    local layout, stored_entries = list_epoch_directory(crash.directory)
                    assert(
                        layout == stored_layout(boundary) and stored_entries == table.concat(entries, ","),
                        "reopening after a crash at " .. crash.step .. " left " .. layout
                    )
                    local kind = string.format("%d:%s:%d", crash.processing, crash.snapshot, boundary)
                    if not continued[kind] then
                        continued[kind] = true
                        add_input(reopened, boundary, input_files[boundary + 1])
                        assert(
                            describe_state(reopened) == references[boundary + 1],
                            "continuing after a crash at " .. crash.step .. " reached a different state"
                        )
                    end
                end
                ::next_crash::
            end
            local kinds = 0
            for _ in pairs(continued) do
                kinds = kinds + 1
            end
            print(string.format("player-test: reopened %d crash cut points, continued %d kinds", #cuts, kinds))
        end
    end
    -- The root hash of the machine a player's cache and replay give at an input boundary, which
    -- determines every claim built from that boundary.
    local function boundary_root_hash(player, epoch_input_offset)
        local pair <close> = player:new_machine_pair_at_epoch_input_offset(epoch_input_offset)
        return pair.machine:get_root_hash()
    end
    for _, bundle_index in ipairs({
        0,
        99,
        (dapp_contract.geometry.periods_per_input >> LOG2_BUNDLE_MCYCLE_COUNT),
        2 * (dapp_contract.geometry.periods_per_input >> LOG2_BUNDLE_MCYCLE_COUNT),
        (1 << (dapp_contract.geometry.mcycle_height - LOG2_BUNDLE_MCYCLE_COUNT)) - 1,
    }) do
        honest_tree:get_proof(honest, bundle_index << honest_tree.bundle_height)
        cached_tree:get_proof(cached, bundle_index << cached_tree.bundle_height)
        local first_leaf = bundle_index << LOG2_BUNDLE_MCYCLE_COUNT
        for leaf = first_leaf, first_leaf + (1 << LOG2_BUNDLE_MCYCLE_COUNT) - 1 do
            assert(
                honest_tree:get_node_hash(honest, leaf, 0) == cached_tree:get_node_hash(cached, leaf, 0),
                "cache changed bundle collection"
            )
        end
    end
    local first_uarch = honest:new_uarch_tree(0, 0)
    assert(first_uarch:get_root_hash() == fs.read_file(assert(arg[6])), "uarch root differs from CLI")
    first_uarch:get_proof(honest, 0)
    first_uarch:get_proof(
        honest,
        ((1 << (dapp_contract.geometry.uarch_height - LOG2_BUNDLE_UARCH_CYCLE_COUNT)) - 1) << first_uarch.bundle_height
    )
    local rejected_uarch = honest:new_uarch_tree(1, 60000)
    rejected_uarch:get_proof(honest, 0)
    rejected_uarch:get_proof(
        honest,
        ((1 << (dapp_contract.geometry.uarch_height - LOG2_BUNDLE_UARCH_CYCLE_COUNT)) - 1)
            << rejected_uarch.bundle_height
    )
    assert(boundary_root_hash(honest, 2) == boundary_root_hash(cached, 2), "cache changed post-rejection replay")

    -- Dense and sparse histories reconstruct the same states inside and after a rejected input.
    local dense_inputs, dense_machine = new_contract_machine(dapp_contract)
    local dense = new_test_player(dapp_contract.geometry, dense_machine, { machine_cache_capacity = 64 })
    seed_inputs(dense, dense_inputs)
    local dense_tree = new_mcycle_tree(dense)
    local rejected_epoch_input_offset = 1
    assert(dense_tree:get_root_hash() == honest_tree:get_root_hash(), "dense cache changed the mcycle root")
    for _, input_period_offset in ipairs({ 16, 60000, dapp_contract.geometry.periods_per_input - 1 }) do
        local bundle_index = (
            rejected_epoch_input_offset * dapp_contract.geometry.periods_per_input + input_period_offset
        ) >> LOG2_BUNDLE_MCYCLE_COUNT
        honest_tree:get_proof(honest, bundle_index << honest_tree.bundle_height)
        dense_tree:get_proof(dense, bundle_index << dense_tree.bundle_height)
        local first_leaf = bundle_index << LOG2_BUNDLE_MCYCLE_COUNT
        for leaf = first_leaf, first_leaf + (1 << LOG2_BUNDLE_MCYCLE_COUNT) - 1 do
            assert(
                honest_tree:get_node_hash(honest, leaf, 0) == dense_tree:get_node_hash(dense, leaf, 0),
                "dense cache changed bundle collection inside the rejected input"
            )
        end
    end
    assert(
        boundary_root_hash(honest, rejected_epoch_input_offset + 1)
            == boundary_root_hash(dense, rejected_epoch_input_offset + 1),
        "dense cache changed replay past the rejected input"
    )

    -- Uarch collection and transition proofs replay from the rejected input's own boundary, both
    -- before and after its rejection, and their logs authenticate against the claims.
    for _, period in ipairs({ 16, 60000 }) do
        local uarch = dense:new_uarch_tree(1, period)
        uarch:get_proof(dense, 0)
        local logs = dense.event_handler.prove_state_transition(dense, 1, period, 0)
        local preceding_leaf = dapp_contract.geometry.periods_per_input + period - 1
        dense_tree:get_proof(dense, preceding_leaf)
        assert(
            cartesi.machine:verify_step_uarch(dense_tree:get_node_hash(dense, preceding_leaf, 0), logs.step_log)
                == uarch:get_node_hash(dense, 0, 0),
            "cached transition does not match the uarch claim"
        )
        local reset_offset = cartesi.UARCH_CYCLE_MAX
        uarch:get_proof(dense, reset_offset)
        local reset_logs = dense.event_handler.prove_state_transition(dense, 1, period, reset_offset)
        local after_step =
            cartesi.machine:verify_step_uarch(uarch:get_node_hash(dense, reset_offset - 1, 0), reset_logs.step_log)
        assert(
            cartesi.machine:verify_reset_uarch(after_step, reset_logs.reset_uarch_log)
                == uarch:get_node_hash(dense, reset_offset, 0),
            "cached reset does not match the uarch claim"
        )
    end

    -- Two consecutive rejections. Replay past them starts at the boundary before the chain. The
    -- single-rejection reference has the same pre-feed and post-chain machine states.
    local chain_contract = {
        initial_state_hash = initial_state_hash,
        inputs = { inputs[1], inputs[2], inputs[2], inputs[3] },
        geometry = dapp_contract.geometry,
    }
    local chain_inputs, chain_machine = new_contract_machine(chain_contract)
    local chain, chain_cache = new_test_player(chain_contract.geometry, chain_machine, { machine_cache_capacity = 128 })
    seed_inputs(chain, chain_inputs)
    local chain_tree = new_mcycle_tree(chain)
    -- The cache keeps every boundary, so each one's state is known
    local chain_boundaries = {}
    for _, saved in ipairs(chain_cache.entries) do
        chain_boundaries[saved.epoch_input_offset] = saved
    end
    assert(
        chain_boundaries[1].forked_server:get_root_hash() == chain_boundaries[2].forked_server:get_root_hash()
            and chain_boundaries[2].forked_server:get_root_hash()
                == chain_boundaries[3].forked_server:get_root_hash(),
        "the cache did not retain the restored boundary after rejection"
    )
    -- Remove intermediate entries to exercise replay through both rejections.
    chain_boundaries[2].forked_server:shutdown_server()
    chain_boundaries[3].forked_server:shutdown_server()
    chain_cache.entries = { chain_boundaries[0], chain_boundaries[1], chain_boundaries[4] }
    -- The player resolves the requested boundary, including an uncached boundary after
    -- rejection and positions past the last posted input. The target input remains undelivered.
    for _, target in ipairs({ 0, 1, 3, 4, 5 }) do
        local saved = chain_boundaries[target == 3 and 1 or math.min(target, 4)]
        assert(
            boundary_root_hash(chain, target) == saved.forked_server:get_root_hash(),
            "cache returned the wrong input boundary"
        )
    end
    local last_period = dapp_contract.geometry.periods_per_input - 1
    local chain_bundle_index = (2 * dapp_contract.geometry.periods_per_input + last_period) >> LOG2_BUNDLE_MCYCLE_COUNT
    local chain_bundle_position = chain_bundle_index << chain_tree.bundle_height
    local tail_bundle = chain:collect_mcycle_bundle(2, last_period >> LOG2_BUNDLE_MCYCLE_COUNT)
    assert(
        hash_tree.frontier_forest_get_root_hash(tail_bundle)
            == chain_tree:get_node_hash(chain, chain_bundle_position, chain_tree.bundle_height),
        "replayed rejection tail differs from its retained bundle"
    )
    hash_tree.verify_slice(chain_tree:get_proof(chain, chain_bundle_position))
    local reference_leaf = 2 * dapp_contract.geometry.periods_per_input - 1
    assert(
        chain_tree:get_node_hash(chain, 3 * dapp_contract.geometry.periods_per_input - 1, 0)
            == honest_tree:get_node_hash(honest, reference_leaf, 0),
        "rejection-chain tail differs from the reference"
    )
    local after_chain = chain:new_uarch_tree(3, 0)
    assert(boundary_root_hash(chain, 3) == boundary_root_hash(honest, 2), "chain changed the next input's boundary")

    -- The actual input-inclusion and first-step logs must authenticate against the state that
    -- the chain resolves to, not merely produce a matching computation root.
    after_chain:get_proof(chain, 0)
    local logs = chain.event_handler.prove_state_transition(chain, 3, 0, 0)
    local before = honest_tree:get_node_hash(honest, reference_leaf, 0)
    local after_send = cartesi.machine:verify_send_cmio_response(
        cartesi.HTIF_YIELD_REASON_ADVANCE_STATE,
        chain_inputs[4],
        before,
        logs.send_cmio_log,
        before
    )
    assert(
        cartesi.machine:verify_step_uarch(after_send, logs.step_log) == after_chain:get_node_hash(chain, 0, 0),
        "post-chain transition does not authenticate against the claim"
    )

    -- With only the initial entry, replay runs every input, rejections included, to a state past the last
    -- input. Temporarily hide historical boundaries; saved entries still own their machines.
    local all_entries = chain_cache.entries
    chain_cache.entries = { all_entries[1] }
    local final_logs = chain.event_handler.prove_state_transition(chain, 4, 0, 0)
    local final_boundary = chain_boundaries[4]
    local final_hash = final_boundary.forked_server:get_root_hash()
    local final_machine <close> = assert(final_boundary.forked_server:fork_server())
    final_machine:set_cleanup_call(require("cartesi.jsonrpc").SHUTDOWN)
    final_machine:run_uarch(1)
    assert(
        cartesi.machine:verify_step_uarch(final_hash, final_logs.step_log) == final_machine:get_root_hash(),
        "sparse recovery lost the accepted input's final state"
    )
    chain_cache.entries = all_entries

    -- The state hash an input ends at, the last leaf of its periods
    local function get_input_final_leaf(player, epoch_input_offset)
        local periods_per_input = player.geometry.periods_per_input
        return player:new_mcycle_tree():get_node_hash(
            player,
            prt.combine_epoch_period_offset(periods_per_input, epoch_input_offset, periods_per_input - 1),
            0
        )
    end
    local honest_leaves = {}
    do
        local reference_inputs, reference_machine = new_contract_machine(dapp_contract)
        local honest_player = new_test_player(dapp_contract.geometry, reference_machine)
        seed_inputs(honest_player, reference_inputs)
        process_epoch(honest_player)
        for i = 1, #inputs do
            honest_leaves[i] = get_input_final_leaf(honest_player, i - 1)
        end
    end

    -- A no-rollback player keeps the state the rejected input 1 left, and the bundles it proves agree with its
    -- claim, including the one where input 1 yields, which it rebuilds from the input's boundary.
    do
        local no_rollback_inputs, no_rollback_machine = new_contract_machine(dapp_contract)
        local player = new_no_rollback_player(dapp_contract.geometry, no_rollback_machine)
        seed_inputs(player, no_rollback_inputs)
        process_epoch(player)
        assert(
            get_input_final_leaf(player, 0) == honest_leaves[1] and get_input_final_leaf(player, 1) ~= honest_leaves[2],
            "the no-rollback player reverted input 1"
        )
        local tree = player:new_mcycle_tree()
        local periods_per_input = dapp_contract.geometry.periods_per_input
        for input_bundle_offset = 0, 1 do
            local forest = player:collect_mcycle_bundle(1, input_bundle_offset)
            local position = prt.combine_epoch_period_offset(
                periods_per_input,
                1,
                input_bundle_offset << prt.LOG2_BUNDLE_MCYCLE_COUNT
            )
            assert(
                hash_tree.frontier_forest_get_root_hash(forest)
                    == tree:get_node_hash(player, position, prt.LOG2_BUNDLE_MCYCLE_COUNT),
                "a no-rollback bundle disagrees with its claim"
            )
        end
    end

    -- Input delivery inspects no outgoing payload. A valid waiting template can have an
    -- oversized outgoing length, which receive_cmio_request would refuse to read.
    do
        local template = load_real_machine(initial_state_hash)
        template:write_reg("htif_tohost_data", 0xffffffff)
        local root = template:get_root_hash()
        local player = new_test_player(dapp_contract.geometry, template)
        seed_inputs(player, { inputs[1] })
        local mcycle_tree = new_mcycle_tree(player)
        mcycle_tree:get_proof(player, 0)
        local uarch_tree = player:new_uarch_tree(0, 0)
        uarch_tree:get_proof(player, 0)
        local payload_logs = player.event_handler.prove_state_transition(player, 0, 0, 0)
        local payload_after_send = cartesi.machine:verify_send_cmio_response(
            cartesi.HTIF_YIELD_REASON_ADVANCE_STATE,
            inputs[1],
            root,
            payload_logs.send_cmio_log,
            root
        )
        assert(
            cartesi.machine:verify_step_uarch(payload_after_send, payload_logs.step_log)
                == uarch_tree:get_node_hash(player, 0, 0),
            "outgoing length changed the reconstructed input transition"
        )
    end

    -- Puts a machine in a terminal state. Only the malformed halt_with_yield case retains a yield
    -- at halt. Overflow closes the input budget. The other yields carry a reason no delivery applies to.
    local function force_terminal(m, terminal)
        if terminal == "halt" or terminal == "halt_with_yield" then
            m:write_reg("iflags_Y", terminal == "halt_with_yield" and 1 or 0)
            m:write_reg("iflags_H", 1)
        elseif terminal == "exception" or terminal == "unexpected" then
            local reason = terminal == "exception" and cartesi.HTIF_YIELD_MANUAL_REASON_TX_EXCEPTION or 0xffff
            m:write_reg("iflags_Y", 1)
            m:write_reg(
                "htif_tohost",
                (cartesi.HTIF_DEV_YIELD << 56) | (cartesi.HTIF_YIELD_CMD_MANUAL << 48) | (reason << 32)
            )
        elseif terminal == "overflow" or terminal == "counter_overflow" then
            m:write_reg("iflags_Y", 0)
            m:write_reg("imcyclemax", m:read_reg("mcycle"))
        end
    end

    -- An epoch may start from a machine whose application stopped. Its first input stops the epoch.
    -- The stored player seals it with a checkpoint directory and reopens it at the forked player's
    -- final state.
    local terminal_causes = {
        halt = "machine halted",
        halt_with_yield = "machine halted",
        exception = "application exception",
        unexpected = "unexpected manual yield reason 65535",
        overflow = "machine cycle limit reached",
        counter_overflow = "machine cycle limit reached",
    }
    for _, terminal in ipairs({ "halt", "halt_with_yield", "exception", "unexpected", "overflow" }) do
        local template = load_real_machine(initial_state_hash)
        force_terminal(template, terminal)
        local stopped_hash = template:get_root_hash()
        local template_directory = temporary_directory .. "/stopped-template"
        template:store(template_directory)
        local _ <close> = setmetatable({}, {
            __close = function()
                cartesi.machine:remove_stored(template_directory)
            end,
        })
        local contract = {
            initial_state_hash = stopped_hash,
            machine_directory = template_directory,
            geometry = dapp_contract.geometry,
        }
        -- The stops reported since the last call, and the reporter that keeps them
        local stopped
        local function new_stopped_reporter()
            stopped = {}
            return new_reporter(stopped, "execution_stopped")
        end
        -- A stop at the first input, or one found when reopening, which does not know where the machine stopped
        local function stopped_at_input()
            return #stopped == 1
                and stopped[1].epoch_input_offset == 0
                and stopped[1].cause == terminal_causes[terminal]
        end
        local function stopped_before_reopening()
            return #stopped == 1
                and stopped[1].epoch_input_offset == nil
                and stopped[1].detail == "the epoch reopened after its machine had stopped"
        end
        local forked = new_test_player(contract.geometry, template, { reporter = new_stopped_reporter() })
        assert(#stopped == 0, "construction reported a stop before processing an input")
        add_input(forked, 0, fixture_input(inputs[1]))
        assert(forked.epoch_stopped, terminal .. " template did not stop the epoch")
        assert(stopped_at_input())
        forked.event_handler.epoch_sealed(forked, 1)
        assert(#stopped == 1, "sealing repeated the terminal report")
        local checkpoint_directory = temporary_directory .. "/stopped-checkpoint"
        local _ <close> = setmetatable({}, {
            __close = function()
                if fs.exists(checkpoint_directory) then
                    fs.remove_file(checkpoint_directory .. "/epoch.json")
                    fs.remove_file(checkpoint_directory .. "/outputs-frontier.json")
                    cartesi.machine:remove_stored(checkpoint_directory)
                end
            end,
        })
        local _ <close>, epoch_directory = new_scope_epoch_directory()
        do
            local stored <close> = new_stored_player(contract, "stopped", epoch_directory, {
                checkpoint_directory = checkpoint_directory,
                reporter = new_stopped_reporter(),
            })
            stored.event_handler.input_added(stored, 0, fixture_input(inputs[1]))
            assert(#stopped == 0, "queueing an input reported before execution")
            stored:run_pending_inputs()
            assert(stopped_at_input())
        end
        do
            local stored <close> = new_stored_player(contract, "reopened", epoch_directory, {
                checkpoint_directory = checkpoint_directory,
                reporter = new_stopped_reporter(),
            })
            assert(stopped_before_reopening())
            stored.event_handler.input_added(stored, 0, fixture_input(inputs[1]))
            stored.event_handler.epoch_sealed(stored, 1)
            assert(stored.final_state_hash == forked.final_state_hash, terminal .. " stored seal differs from forked")
            assert(#stopped == 1, "redelivery or sealing repeated the restart report")
        end
        assert(fs.exists(checkpoint_directory), terminal .. " seal did not store the next checkpoint")
        local reopened <close> =
            new_stored_player(contract, "reopened", epoch_directory, { reporter = new_stopped_reporter() })
        assert(reopened.mcycle_forest and reopened.epoch_stopped, terminal .. " reopening lost the seal")
        assert(reopened.final_state_hash == forked.final_state_hash, terminal .. " reopening changed the final state")
        assert(stopped_before_reopening())
    end

    -- Removing a finished epoch's files takes its checkpoint and epoch directory. Calling it again completes a
    -- removal that a crash interrupted after renaming the checkpoint and while clearing the epoch directory.
    for _, interrupted in ipairs({ false, true }) do
        local template = load_real_machine(initial_state_hash)
        force_terminal(template, "halt")
        local template_directory = temporary_directory .. "/removed-template"
        template:store(template_directory)
        local _ <close> = setmetatable({}, {
            __close = function()
                cartesi.machine:remove_stored(template_directory)
            end,
        })
        local contract = {
            initial_state_hash = template:get_root_hash(),
            machine_directory = template_directory,
            geometry = dapp_contract.geometry,
        }
        local epoch_directory = temporary_directory .. "/removed-epoch"
        local checkpoint_directory = temporary_directory .. "/removed-checkpoint"
        fs.create_directory(epoch_directory)
        do
            local stored <close> =
                new_stored_player(contract, "removed", epoch_directory, { checkpoint_directory = checkpoint_directory })
            stored.event_handler.input_added(stored, 0, fixture_input(inputs[1]))
            stored.event_handler.epoch_sealed(stored, 1)
        end
        assert(fs.exists(checkpoint_directory) and fs.exists(epoch_directory .. "/machine"), "no epoch files to remove")
        if interrupted then
            cartesi.machine:rename_stored(checkpoint_directory, checkpoint_directory .. ".removed")
            cartesi.machine:remove_stored(epoch_directory .. "/machine", cartesi.REMOVE_FORCED)
        end
        prt.remove_epoch_files(checkpoint_directory, epoch_directory)
        assert(
            not fs.exists(checkpoint_directory)
                and not fs.exists(checkpoint_directory .. ".removed")
                and not fs.exists(epoch_directory),
            "epoch files remain after their removal"
        )
    end

    -- A manual yield takes precedence over an exhausted input budget, including the saturated
    -- counter. Starting an epoch must not execute or mutate either boundary.
    for _, mcycle in ipairs({ 1 << 48, cartesi.MCYCLE_MAX }) do
        local template = load_real_machine(initial_state_hash)
        template:write_reg("mcycle", mcycle)
        template:write_reg("imcyclemax", mcycle)
        local root = template:get_root_hash()
        local player = new_test_player(dapp_contract.geometry, template)
        assert(player.epoch_pair.machine:get_root_hash() == root, "template validation changed the budget boundary")
    end

    -- Terminal inputs and empty epochs must fill claims and reconstructed bundles from a state
    -- the physical counter cannot leave. The terminal state is forced just after delivery,
    -- identically for sampled execution and plain replay, so later logical inputs pad from it
    -- without delivery.
    for _, terminal in ipairs({ "halt", "exception", "unexpected", "overflow", "counter_overflow", "empty" }) do
        local function new_terminal_template()
            local machine = load_real_machine(initial_state_hash)
            if terminal == "counter_overflow" then
                machine:write_reg("mcycle", cartesi.MCYCLE_MAX)
            end
            return machine
        end
        local contract = {
            initial_state_hash = initial_state_hash,
            geometry = dapp_contract.geometry,
            inputs = terminal == "empty" and {} or inputs,
        }
        local terminal_inputs = { table.unpack(contract.inputs) }
        local stopped = {}
        local player, terminal_cache = new_test_player(
            contract.geometry,
            new_terminal_template(),
            { reporter = new_reporter(stopped, "execution_stopped") }
        )
        seed_inputs(player, terminal_inputs)
        -- Force the stop at delivery itself, including native bundle collection
        -- that does not execute a preliminary zero-length builder run.
        local machine_meta = {
            __index = function(self, name)
                return util.forward_method(self, self.machine, name)
            end,
        }
        local function send_cmio_response(self, ...)
            self.machine:send_cmio_response(...)
            force_terminal(self.machine, terminal)
        end
        local function wrap_machine(machine)
            return setmetatable({ machine = machine, send_cmio_response = send_cmio_response }, machine_meta)
        end
        player.epoch_pair.machine = wrap_machine(player.epoch_pair.machine)
        for _, saved in ipairs(terminal_cache.entries) do
            saved.forked_server = wrap_machine(saved.forked_server)
        end
        function machine_meta.__index(self, name)
            if name == "fork_server" then
                return function(receiver)
                    return wrap_machine(assert(receiver.machine:fork_server()))
                end
            elseif name == "swap" then
                return function(receiver, other)
                    return receiver.machine:swap(other.machine)
                end
            end
            return util.forward_method(self, self.machine, name)
        end
        local reference <close> = new_terminal_template()
        if terminal ~= "empty" then
            reference:send_cmio_response(cartesi.HTIF_YIELD_REASON_ADVANCE_STATE, inputs[1], reference:get_root_hash())
            force_terminal(reference, terminal)
        end
        local terminal_root = reference:get_root_hash()
        local expected = terminal_root
        for _ = 1, contract.geometry.mcycle_height do
            expected = keccak(expected, expected)
        end
        local tree = new_mcycle_tree(player)
        assert(#stopped == (terminal == "empty" and 0 or 1), "terminal report repeated across later inputs")
        if terminal ~= "empty" then
            assert(stopped[1].epoch_input_offset == 0 and stopped[1].cause == terminal_causes[terminal])
        end
        assert(tree:get_root_hash() == expected, terminal .. " has the wrong fixed-point tail")
        local mcycle_last = (1 << contract.geometry.mcycle_height) - 1
        tree:get_proof(player, mcycle_last)
        assert(tree:get_node_hash(player, mcycle_last, 0) == terminal_root, "last mcycle bundle has the wrong state")
        hash_tree.verify_slice(tree:get_proof(player, 0))
        local uarch = player:new_uarch_tree(2, 60000)
        uarch:get_proof(player, 0)
        local uarch_last = (1 << contract.geometry.uarch_height) - 1
        hash_tree.verify_slice(uarch:get_proof(player, uarch_last))
        local terminal_logs = player.event_handler.prove_state_transition(player, 2, 60000, 0)
        assert(
            cartesi.machine:verify_step_uarch(terminal_root, terminal_logs.step_log)
                == uarch:get_node_hash(player, 0, 0),
            "terminal step does not authenticate against the claim"
        )
        local reset_offset = cartesi.UARCH_CYCLE_MAX
        uarch:get_proof(player, reset_offset)
        local reset_logs = player.event_handler.prove_state_transition(player, 2, 60000, reset_offset)
        local after_step =
            cartesi.machine:verify_step_uarch(uarch:get_node_hash(player, reset_offset - 1, 0), reset_logs.step_log)
        assert(
            cartesi.machine:verify_reset_uarch(after_step, reset_logs.reset_uarch_log)
                == uarch:get_node_hash(player, reset_offset, 0),
            "terminal reset does not authenticate against the claim"
        )
        local boundary = player:new_uarch_tree(2, 0)
        boundary:get_proof(player, 0)
        local boundary_logs = player.event_handler.prove_state_transition(player, 2, 0, 0)
        local boundary_root = terminal_root
        if terminal ~= "empty" then
            boundary_root = cartesi.machine:verify_send_cmio_response(
                cartesi.HTIF_YIELD_REASON_ADVANCE_STATE,
                inputs[3],
                terminal_root,
                boundary_logs.send_cmio_log,
                terminal_root
            )
            assert(boundary_root == terminal_root, "terminal input delivery was not a no-op")
        else
            assert(not boundary_logs.send_cmio_log, "empty epoch invented an input-inclusion log")
        end
        assert(
            cartesi.machine:verify_step_uarch(boundary_root, boundary_logs.step_log)
                == boundary:get_node_hash(player, 0, 0),
            "terminal input-boundary proof does not authenticate against the claim"
        )
        assert(#stopped == (terminal == "empty" and 0 or 1), "proof replay repeated the terminal report")
    end
end

--------------------------------------------------------------------------------
-- Output reports and the anomaly handler
--------------------------------------------------------------------------------

-- A real machine emits a selector-only output, then accepts. Stored-player reopening and
-- replay retain its hash and final state without delivering the emission report again.
do
    local evmu = require("cartesi.evmu")
    local output = evmu.encode_calldata("DelegateCallVoucher(address,bytes)", {
        "0x" .. string.rep("11", 20),
        evmu.raw(""),
    }):sub(1, 4)
    local frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
    local initial_outputs_merkle_root = hash_tree.frontier_get_root_hash(frontier)
    hash_tree.frontier_push_back(frontier, keccak(output))
    local final_outputs_merkle_root = hash_tree.frontier_get_root_hash(frontier)
    local template_directory = temporary_directory .. "/delegate-template"
    local epoch_directory = fs.create_temporary_directory(temporary_directory, "delegate-epoch-")
    local _ <close> = setmetatable({}, {
        __close = function()
            remove_epoch_directory(epoch_directory)
            cartesi.machine:remove_stored(template_directory)
        end,
    })
    local template <close> = cartesi.machine({
        ram = { length = 4096 },
        htif = { iyield = cartesi.HTIF_YIELD_CMD_AUTOMATIC_MASK | cartesi.HTIF_YIELD_CMD_MANUAL_MASK },
    })
    template:write_reg("pc", 0x80000000)
    template:write_reg("x10", cartesi.AR_CMIO_TX_BUFFER_START)
    template:write_reg("x11", (string.unpack("<I4", output)))
    template:write_reg("x12", cartesi.AR_HTIF_START)
    template:write_reg(
        "x13",
        (cartesi.HTIF_DEV_YIELD << 56)
            | (cartesi.HTIF_YIELD_CMD_AUTOMATIC << 48)
            | (cartesi.HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT << 32)
            | #output
    )
    for i = 0, 3 do
        template:write_reg("x" .. (14 + i), (string.unpack("<I8", final_outputs_merkle_root, 8 * i + 1)))
    end
    local accepted = (cartesi.HTIF_DEV_YIELD << 56)
        | (cartesi.HTIF_YIELD_CMD_MANUAL << 48)
        | (cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED << 32)
        | 32
    template:write_reg("x18", accepted)
    template:write_memory(
        0x80000000,
        string.pack(
            "<I4I4I4I4I4I4I4",
            0x00b52023, -- sw a1,0(a0): selector to TX buffer
            0x00d63023, -- sd a3,0(a2): automatic output yield
            0x00e53023, -- sd a4,0(a0): outputs Merkle root, word 0
            0x00f53423, -- sd a5,8(a0): word 1
            0x01053823, -- sd a6,16(a0): word 2
            0x01153c23, -- sd a7,24(a0): word 3
            0x01263023 -- sd s2,0(a2): manual acceptance yield
        )
    )
    template:write_reg("iflags_Y", 1)
    template:write_reg("htif_tohost", accepted)
    template:write_memory(cartesi.AR_CMIO_TX_BUFFER_START, initial_outputs_merkle_root)
    local contract = {
        geometry = prt.new_geometry(10),
        initial_state_hash = template:get_root_hash(),
        machine_directory = template_directory,
    }
    template:store(template_directory)
    template:destroy()
    local reports = {}
    local input = fixture_input("delegate input")
    local final_state
    do
        local stored <close> =
            new_stored_player(contract, "delegate", epoch_directory, { reporter = new_reporter(reports) })
        add_input(stored, 0, input)
        assert(
            #reports == 1
                and reports[1].kind == "delegate_call_voucher"
                and reports[1].epoch_input_offset == 0
                and reports[1].input_output_offset == 0
        )
        final_state = stored.epoch_pair.machine:get_root_hash()
    end
    for _, sealed in ipairs({ false, true }) do
        local reopened <close> =
            new_stored_player(contract, "reopened", epoch_directory, { reporter = new_reporter(reports) })
        add_input(reopened, 0, input)
        if not sealed then
            local pair <close> = reopened:new_machine_pair_at_epoch_input_offset(0)
            reopened:run_to_input_mcycle_offset(
                prt.new_null_computation_hash_builder(),
                pair,
                0,
                fs.read_file(input),
                1 << cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE
            )
            assert(pair.machine:get_root_hash() == final_state, "replay changed the machine state")
            reopened.event_handler.epoch_sealed(reopened, 1)
        end
        assert(
            hash_tree.frontier_get_root_hash(reopened.outputs_frontier) == final_outputs_merkle_root,
            "reopening lost the output"
        )
        assert(reopened.final_state_hash == final_state)
        assert(#reports == 1, "reopening, redelivery or replay repeated the output report")
    end
end

-- Constructor-time reports reach the supplied reporter
do
    local machine = new_fake_machine(keccak("fixture initial"), nil, nil, keccak("wrong root"))
    local received = {}
    local reporter = new_reporter(received)
    local player = new_test_player(nil, machine, { reporter = reporter })
    getmetatable(player).__close(player)
    assert(
        #received == 1
            and received[1].kind == "outputs_merkle_root_mismatch"
            and received[1].epoch_boundary == "start"
            and received[1].epoch_input_offset == nil
            and received[1].outputs_merkle_root == cartesi.tohex(keccak("wrong root"))
            and received[1].detail:find("the outputs Merkle root at the epoch's start is ", 1, true) == 1,
        "construction did not report the mismatch at the epoch's start"
    )
    assert(player.reporter == reporter, "construction lost its anomaly reporter")
end

-- Stored players install the reporter before both fresh initialization and reopening an active or sealed epoch.
-- An epoch reopened before its first input reports the mismatch at the epoch's start, where its machine is.
do
    local template_directory = temporary_directory .. "/anomaly-template"
    local epoch_directory = fs.create_temporary_directory(temporary_directory, "anomaly-epoch-")
    local _ <close> = setmetatable({}, {
        __close = function()
            remove_epoch_directory(epoch_directory)
            cartesi.machine:remove_stored(template_directory)
        end,
    })
    local template <close> = cartesi.machine({ ram = { length = 4096 } })
    template:write_reg("iflags_Y", 1)
    template:write_reg(
        "htif_tohost",
        (cartesi.HTIF_DEV_YIELD << 56)
            | (cartesi.HTIF_YIELD_CMD_MANUAL << 48)
            | (cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED << 32)
    )
    template:write_memory(cartesi.AR_CMIO_TX_BUFFER_START, keccak("wrong output root"))
    local contract = {
        geometry = prt.new_geometry(10),
        initial_state_hash = template:get_root_hash(),
        machine_directory = template_directory,
    }
    template:store(template_directory)
    template:destroy()
    for index, point in ipairs({ "start", "start", "end" }) do
        local received = {}
        local reporter = new_reporter(received)
        local player <close> = new_stored_player(contract, "startup", epoch_directory, { reporter = reporter })
        assert(
            #received == 1
                and received[1].kind == "outputs_merkle_root_mismatch"
                and received[1].epoch_boundary == point
                and received[1].epoch_input_offset == nil,
            "the mismatch was not reported at the epoch's " .. point
        )
        assert(player.reporter == reporter, "reopening lost its anomaly reporter")
        if index == 2 then
            player.event_handler.epoch_sealed(player, 0)
        end
    end
end

-- A template that already commits to outputs stores the checkpoint of epoch 0 with the outputs frontier given for
-- it, whose root must be the template's. Without one, the checkpoint has no outputs frontier. Either way a player
-- from it reports no mismatch, and the next checkpoint has an outputs frontier only if this one has.
do
    local template_directory = temporary_directory .. "/outputs-template"
    local frontier_path = temporary_directory .. "/outputs-template-frontier.json"
    local other_frontier_path = temporary_directory .. "/outputs-template-other-frontier.json"
    local checkpoint_directory = temporary_directory .. "/outputs-template-checkpoint"
    local next_checkpoint_directory = temporary_directory .. "/outputs-template-next-checkpoint"
    local function remove_checkpoint(directory)
        if fs.exists(directory) then
            fs.remove_file(directory .. "/epoch.json")
            if fs.exists(directory .. "/outputs-frontier.json") then
                fs.remove_file(directory .. "/outputs-frontier.json")
            end
            cartesi.machine:remove_stored(directory)
        end
    end
    local _ <close> = setmetatable({}, {
        __close = function()
            remove_checkpoint(checkpoint_directory)
            remove_checkpoint(next_checkpoint_directory)
            if fs.exists(checkpoint_directory .. ".tmp") then
                cartesi.machine:remove_stored(checkpoint_directory .. ".tmp")
            end
            for _, path in ipairs({ frontier_path, other_frontier_path }) do
                if fs.exists(path) then
                    fs.remove_file(path)
                end
            end
            cartesi.machine:remove_stored(template_directory)
        end,
    })
    local frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
    hash_tree.frontier_push_back(frontier, keccak("earlier output"))
    hash_tree.frontier_store(frontier, frontier_path)
    local other_frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
    hash_tree.frontier_push_back(other_frontier, keccak("other output"))
    hash_tree.frontier_store(other_frontier, other_frontier_path)
    local template <close> = cartesi.machine({ ram = { length = 4096 } })
    template:write_reg("iflags_Y", 1)
    template:write_reg(
        "htif_tohost",
        (cartesi.HTIF_DEV_YIELD << 56)
            | (cartesi.HTIF_YIELD_CMD_MANUAL << 48)
            | (cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED << 32)
    )
    template:write_memory(cartesi.AR_CMIO_TX_BUFFER_START, hash_tree.frontier_get_root_hash(frontier))
    local template_hash = template:get_root_hash()
    template:store(template_directory)
    template:destroy()
    local geometry = prt.new_geometry(10)
    local code = catch_fatal(
        prt.store_first_epoch_checkpoint,
        template_directory,
        geometry,
        checkpoint_directory,
        template_hash,
        other_frontier_path
    )
    assert(
        code == errors.EXIT_SETUP_ERROR and not fs.exists(checkpoint_directory),
        "a frontier of other outputs was accepted"
    )
    for _, given in ipairs({ true, false }) do
        prt.store_first_epoch_checkpoint(
            template_directory,
            geometry,
            checkpoint_directory,
            template_hash,
            given and frontier_path or nil
        )
        local dapp_contract, outputs_frontier, manifest = prt.load_epoch_checkpoint(checkpoint_directory)
        if given then
            assert(
                outputs_frontier and manifest.output_count == 1,
                "the checkpoint lost the frontier of the template's outputs"
            )
        else
            assert(not outputs_frontier and manifest.output_count == nil, "the checkpoint has an outputs frontier")
        end
        local received = {}
        do
            local epoch_directory = fs.create_temporary_directory(temporary_directory, "outputs-template-epoch-")
            local _ <close> = setmetatable({}, {
                __close = function()
                    remove_epoch_directory(epoch_directory)
                end,
            })
            local function new_player()
                return prt.new_player(dapp_contract, {
                    driver = durable_driver,
                    label = "outputs template",
                    epoch_directory = epoch_directory,
                    checkpoint_directory = next_checkpoint_directory,
                    previous_outputs_frontier = outputs_frontier,
                    reporter = new_reporter(received),
                })
            end
            do
                local player <close> = new_player()
                player.event_handler.epoch_sealed(player, 0)
            end
            -- The sealed epoch directory reopens with the same outputs frontier, or none
            local reopened <close> = new_player()
            assert(reopened.final_state_hash == template_hash, "the sealed epoch did not reopen")
            assert((reopened.outputs_frontier ~= nil) == given, "reopening gained or lost the outputs frontier")
        end
        assert(#received == 0, "a player from the template reported " .. (received[1] and received[1].kind or ""))
        local _, next_outputs_frontier = prt.load_epoch_checkpoint(next_checkpoint_directory)
        assert((next_outputs_frontier ~= nil) == given, "the next checkpoint gained or lost the outputs frontier")
        remove_checkpoint(checkpoint_directory)
        remove_checkpoint(next_checkpoint_directory)
    end
end

-- A uarch claim whose construction fails is retried on each request and reported once per period. A
-- construction that then succeeds gives a valid claim, which later requests reuse.
do
    local player <close> = new_test_player()
    local received = {}
    player.reporter = new_reporter(received)
    local attempts = 0
    local new_uarch_tree = player.new_uarch_tree
    local final_hash = keccak("recovered uarch claim")
    function player:new_uarch_tree(input, period)
        attempts = attempts + 1
        if attempts <= 2 then
            error("uarch reached its maximum cycle and cannot advance more uarch cycles", 0)
        end
        local forest = hash_tree.frontier_forest(self.geometry.uarch_height, "keccak256")
        hash_tree.frontier_forest_pad_back(forest, final_hash)
        return new_uarch_tree(self, input, period, forest)
    end
    function player.store_uarch_claim(_, claim)
        assert(claim.epoch_input_offset == 0 and claim.input_period_offset == 1)
    end
    local commit = player.event_handler.commit_uarch_claim
    for _ = 1, 2 do
        assert(commit(player, 0, 1) == "nothing", "a failed construction returned a claim")
    end
    assert(attempts == 2, "the failed uarch claim was not retried")
    local err = "uarch reached its maximum cycle and cannot advance more uarch cycles"
    assert(
        #received == 1
            and received[1].kind == "uarch_claim_failed"
            and received[1].epoch_input_offset == 0
            and received[1].input_period_offset == 1
            and received[1].error == err
            and received[1].detail == "period 1: " .. err,
        "the uarch failure was not reported once"
    )
    for _ = 1, 2 do
        local claim = commit(player, 0, 1)
        assert(type(claim) == "table", "the failure suppressed a later claim")
        local proof = claim.final_state_hash_proof
        assert(proof.target_hash == final_hash, "the recovered claim has the wrong final state")
        assert(proof.root_hash == keccak(claim.computation_hash_left, claim.computation_hash_right))
        hash_tree.verify_slice(proof)
    end
    assert(attempts == 3, "the successful claim was not reused")
end

print("player-test: ok")
