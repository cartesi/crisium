-- A player of a Permissionless Refereed Tournament (PRT) over an epoch of a Rolling Cartesi
-- Machine.
--
-- Dave's contracts resolve a dispute among any number of players over the epoch's history.
-- PRT has each player commit upfront to a computation hash, the root of a Merkle tree of
-- machine state hashes sampled along the whole computation, and the dispute bisects the two
-- computation hashes. Claims are what matter, not players: any player may answer any event concerning
-- any claim, every answer carries its own proof, and the contracts take the first answer that
-- verifies. Unanswered openings are followed by timeout-win and elimination requests.
--
-- The dispute has two levels, one per cycle counter. An mcycle claim commits to the machine
-- state hash every 2^p mcycles across the epoch (the mcycle computation hash of
-- cartesi-machine.lua). When two mcycle claims diverge at a leaf, each side commits to a
-- uarch claim over that one period, the state hash after every uarch transition of its 2^p
-- instructions (the uarch cycle computation hash), and the bisection repeats. The uarch leaf it
-- isolates is a single state transition, settled by verifying access logs.
--
-- The player runs its machines through a driver. The durable driver, which the bridge's honest player uses,
-- keeps the epoch run and dispute on stored machines in an epoch directory, so the player can reopen after a
-- crash or an error, and the seal stores the checkpoint the next epoch starts from. The ephemeral driver keeps
-- everything in memory.

local cartesi = require("cartesi")
local hash_tree = require("cartesi.hash-tree")
local fs = require("cartesi.filesystem")
local util = require("cartesi.util")
local durable_driver = require("crisium.durable-driver")
local errors = require("crisium.errors")
local fatal_assert, fatal_error = errors.fatal_assert, errors.fatal_error

local remove_leftover_stored_machine = durable_driver.remove_leftover_stored_machine

local keccak = cartesi.keccak256
local WORD_SIZE = 1 << cartesi.HASH_TREE_LOG2_WORD_SIZE
local WORD_MASK = WORD_SIZE - 1
local IFLAGS_Y_ADDRESS = cartesi.machine:get_reg_address("iflags_Y")
local HTIF_TOHOST_ADDRESS = cartesi.machine:get_reg_address("htif_tohost")
local CMIO_TX_BUFFER_ADDRESS = cartesi.AR_CMIO_TX_BUFFER_START
local CMIO_TX_BUFFER_LENGTH = 1 << cartesi.AR_CMIO_TX_BUFFER_LOG2_SIZE
local LOG2_MAX_ADVANCE_STATES_PER_EPOCH = cartesi.ROLLUP_LOG2_MAX_ADVANCE_STATES_PER_EPOCH
local LOG2_MAX_MCYCLES_PER_ADVANCE_STATE = cartesi.ROLLUP_LOG2_MAX_MCYCLES_PER_ADVANCE_STATE
local LOG2_MAX_UARCH_CYCLES_PER_MCYCLE = cartesi.ROLLUP_LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
local UARCH_CYCLE_MAX = cartesi.UARCH_CYCLE_MAX
local HTIF_YIELD_REASON_ADVANCE_STATE = cartesi.HTIF_YIELD_REASON_ADVANCE_STATE
-- An mcycle bundle holds 2^LOG2_BUNDLE_MCYCLE_COUNT periods of one input. Opening it collects them again, which at
-- 2^18 mcycles per period takes about a tenth of a second.
local LOG2_BUNDLE_MCYCLE_COUNT = 8

-- Protocol offsets are zero-based and scoped to their epoch, input, or period (mcycle boundaries are
-- absolute). The epoch period offset and the state transition offset stay separate to fit in 64 bits.
local function split_epoch_period_offset(periods_per_input, epoch_period_offset)
    return epoch_period_offset // periods_per_input, epoch_period_offset % periods_per_input
end

local function combine_epoch_period_offset(periods_per_input, epoch_input_offset, input_period_offset)
    return epoch_input_offset * periods_per_input + input_period_offset
end

local function split_state_transition_offset(state_transition_offset)
    return state_transition_offset >> LOG2_MAX_UARCH_CYCLES_PER_MCYCLE, state_transition_offset & UARCH_CYCLE_MAX
end

local function combine_input_mcycle_offset(mcycles_per_period, input_period_offset, period_mcycle_offset)
    return input_period_offset * mcycles_per_period + period_mcycle_offset
end

-- Derives the dispute geometry from the emulator's rollup constants and the log2 of the mcycles
-- between consecutive state hashes of an mcycle computation hash.
-- docs:begin new_geometry
local function new_geometry(log2_mcycles_per_period)
    local mcycle_height = LOG2_MAX_ADVANCE_STATES_PER_EPOCH
        + LOG2_MAX_MCYCLES_PER_ADVANCE_STATE
        - log2_mcycles_per_period
    local uarch_height = log2_mcycles_per_period + LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
    assert(mcycle_height < 63 and uarch_height < 63, "claim leaf counts must fit in signed 64-bit integers")
    assert(
        log2_mcycles_per_period + LOG2_BUNDLE_MCYCLE_COUNT <= LOG2_MAX_MCYCLES_PER_ADVANCE_STATE,
        "an mcycle bundle must fit in one input"
    )
    return {
        log2_mcycles_per_period = log2_mcycles_per_period,
        mcycles_per_period = 1 << log2_mcycles_per_period,
        mcycle_height = mcycle_height,
        uarch_height = uarch_height,
        periods_per_input = 1 << (LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - log2_mcycles_per_period),
    }
end
-- docs:end new_geometry

-- =============================================================================
-- Player
-- =============================================================================

------------------------------------------------------------
-- Geometry
--
-- The epoch spans 2^24 inputs of 2^48 mcycles each, and every mcycle expands into 2^20
-- uarch transitions. The mcycle claim samples the epoch every 2^LOG2_MCYCLES_PER_PERIOD mcycles.
-- The uarch claim expands one mcycle period into its uarch transitions. Each claim is stored
-- bundled: the machine delivers one subtree root per 2^bundle_height leaves, stored at its logical
-- height, and queries below a bundle are answered by opening it.
------------------------------------------------------------

-- A uarch bundle is one whole mcycle, so a uarch claim stores one hash per mcycle.
local LOG2_BUNDLE_UARCH_CYCLE_COUNT = LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
-- A long computation pauses about every 5 seconds. The machine runs about 2^31 mcycles in that time, whether
-- running plainly or collecting mcycle hashes, and about 2^9 mcycles collecting uarch hashes.
local MCYCLES_PER_RUN_CHUNK = 1 << 31
local MCYCLES_PER_UARCH_COLLECTION_CHUNK = 1 << 9
local MAX_MCYCLES_PER_ADVANCE_STATE = 1 << LOG2_MAX_MCYCLES_PER_ADVANCE_STATE
-- More input boundaries kept means fewer inputs replayed to reach a disputed one.
local DEFAULT_MACHINE_CACHE_CAPACITY = 32
local MACHINE_CACHE_INPUT_GAP = 1

-- Cycle targets use the machine's unsigned 64-bit coordinate.
local function umin(a, b)
    return math.ult(a, b) and a or b
end

local function usaturating_add(a, b, maximum)
    maximum = maximum or cartesi.MCYCLE_MAX
    if math.ult(maximum, b) or math.ult(maximum - b, a) then
        return maximum
    end
    return a + b
end

-- Shortcuts for the break reason a run returns and the reason a manual yield carries.
local function is_halted(break_reason)
    return break_reason == cartesi.BREAK_REASON_HALTED
end

local function is_mcycle_overflow(break_reason)
    return break_reason == cartesi.BREAK_REASON_MCYCLE_OVERFLOW
end

local function is_yielded_manual(break_reason)
    return break_reason == cartesi.BREAK_REASON_YIELDED_MANUALLY
end

local function is_yielded_automatic(break_reason)
    return break_reason == cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY
end

local function is_target_mcycle(break_reason)
    return break_reason == cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE
end

-- A machine stopped at a halt, a manual yield, or an mcycle overflow no longer advances on its own.
local function is_at_fixed_point(break_reason)
    return is_halted(break_reason) or is_yielded_manual(break_reason) or is_mcycle_overflow(break_reason)
end

-- Between bounded pieces of a long computation, yields to a caller that runs the player in a coroutine, so it
-- can take turns with other work. Called outside a coroutine, the computation runs whole.
local function pause()
    if coroutine.isyieldable() then
        coroutine.yield()
    end
end

-- Runs the machine to mcycle_end in chunks of MCYCLES_PER_RUN_CHUNK, pausing between them, and returns the break
-- reason of the run as a whole.
local function run_in_chunks(machine, mcycle_end)
    while true do
        local chunk_end = usaturating_add(machine:read_reg("mcycle"), MCYCLES_PER_RUN_CHUNK, mcycle_end)
        local break_reason = machine:run(chunk_end)
        if not is_target_mcycle(break_reason) or chunk_end == mcycle_end then
            return break_reason
        end
        pause()
    end
end

local function is_rx_accepted(yield_reason)
    return yield_reason == cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED
end

local function is_rx_rejected(yield_reason)
    return yield_reason == cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED
end

local function is_tx_output(yield_reason)
    return yield_reason == cartesi.HTIF_YIELD_AUTOMATIC_REASON_TX_OUTPUT
end

-- Returns the yield reason and data.
local function receive_cmio_request(machine)
    local cmd, reason, data = machine:receive_cmio_request()
    assert(cmd == cartesi.HTIF_YIELD_CMD_MANUAL or cmd == cartesi.HTIF_YIELD_CMD_AUTOMATIC, "unexpected yield command")
    return reason, data
end

-- The path of a name in an epoch directory, or nil for a player without one.
local function get_epoch_path(directory, name)
    return directory and directory .. "/" .. name
end

-- A machine pair owns its working machine and optional rollback snapshot.
-- Collection state belongs to builders, and input execution locals belong to the driver.
local function shallow_move(values)
    local moved = {}
    for name, value in pairs(values) do
        moved[name] = value
    end
    for name in pairs(values) do
        values[name] = nil
    end
    return moved
end

-- The pair's backup machine comes from the driver, which decides when to copy. Each call passes the pair's
-- current machine. Callers commit only after recording the boundary.
local machine_pair_meta = { __index = {} }
local machine_pair_methods = machine_pair_meta.__index
function machine_pair_methods:close()
    if self.backup_machine then
        self.backup_machine:close(self.machine)
        self.backup_machine = nil
    end
    self.machine = nil
end
machine_pair_meta.__close = machine_pair_methods.close

function machine_pair_methods:move()
    return setmetatable(shallow_move(self), machine_pair_meta)
end

function machine_pair_methods:snapshot()
    self.backup_machine:snapshot(self.machine)
end

function machine_pair_methods:commit()
    self.backup_machine:commit(self.machine)
end

function machine_pair_methods:revert()
    self.backup_machine:revert(self.machine)
    assert(self.machine:get_root_hash() == self.revert_root_hash, "rollback did not restore the input boundary")
end

-- The saved machine of the state the pair last committed, which the cache opens like an entry.
function machine_pair_methods:get_committed_entry()
    return self.backup_machine:get_committed_entry(self.machine)
end

-- Removes the backup machine, once the pair is never reverted again.
function machine_pair_methods:remove_backup_machine()
    self.backup_machine:remove()
end

-- Pairs a machine with a backup machine from the driver. Only the durable driver uses the directory the machine
-- is loaded from. The root hash is read before the first commit, which creates the durable backup machine.
local function new_machine_pair(driver, machine, directory)
    local pair <close> = setmetatable(
        { machine = machine, directory = directory, backup_machine = driver.new_backup_machine(directory) },
        machine_pair_meta
    )
    pair.revert_root_hash = machine:get_root_hash()
    pair:commit()
    return pair:move()
end

-- An entry is a saved machine at an input boundary, before delivery, and entry zero is always retained. A new
-- entry in a full cache replaces the first one closer than the input gap to its predecessor. If there is none,
-- the gap doubles instead, so entries spread across the epoch as it grows.
-- With an epoch directory, entries are saved under entries/, from the epoch machine in machine/, and a pair from
-- an entry runs in pair/. An evicted entry stays saved until remove_evicted, so the player can first commit a
-- state that no longer names it.
local machine_cache_meta = { __index = {} }
local machine_cache_methods = machine_cache_meta.__index

-- The cache starts empty. The caller adds entry zero.
local function new_empty_machine_cache(driver, directory, capacity)
    assert(math.type(capacity) == "integer" and capacity > 0, "invalid machine cache capacity")
    return setmetatable({
        driver = driver,
        directory = directory,
        capacity = capacity,
        input_gap = MACHINE_CACHE_INPUT_GAP,
        replace_cursor = 2,
        last_epoch_input_offset = 0,
        entries = {},
        evicted = {},
    }, machine_cache_meta)
end

-- Saves the machine at an input boundary as an entry. The machine is the epoch machine.
local function save_entry(cache, epoch_input_offset, machine)
    local entry = cache.driver.save_machine(
        machine,
        get_epoch_path(cache.directory, "machine"),
        get_epoch_path(cache.directory, "entries/" .. epoch_input_offset)
    )
    entry.epoch_input_offset = epoch_input_offset
    return entry
end

-- Entry zero is a saved machine of the epoch's first machine.
local function new_machine_cache(driver, directory, capacity, machine)
    local cache <close> = new_empty_machine_cache(driver, directory, capacity)
    cache.entries[1] = save_entry(cache, 0, machine)
    return cache:move()
end

function machine_cache_methods:close()
    for _, list in ipairs({ self.entries or {}, self.evicted or {} }) do
        for _, entry in ipairs(list) do
            self.driver.close_saved_machine(entry)
        end
    end
    self.entries, self.evicted = nil, nil
end
machine_cache_meta.__close = machine_cache_methods.close

function machine_cache_methods:move()
    return setmetatable(shallow_move(self), machine_cache_meta)
end

-- The pair runs in directory, or else in the cache's pair directory.
function machine_cache_methods:new_machine_pair_from_entry(entry, directory)
    return new_machine_pair(
        self.driver,
        self.driver.open_saved_machine(entry, directory or get_epoch_path(self.directory, "pair"))
    )
end

-- Removes the entries evicted since the caller's last commit.
function machine_cache_methods:remove_evicted()
    for _, entry in ipairs(self.evicted) do
        self.driver.remove_saved_machine(entry)
    end
    self.evicted = {}
end

function machine_cache_methods:consider(epoch_input_offset, machine)
    local entries = assert(self.entries, "machine cache is closed or moved")
    assert(epoch_input_offset > self.last_epoch_input_offset, "cache entries are not ordered")
    self.last_epoch_input_offset = epoch_input_offset
    if epoch_input_offset - entries[#entries].epoch_input_offset < self.input_gap then
        return
    end
    local replace_index
    if #entries == self.capacity then
        replace_index = self.replace_cursor
        while replace_index <= #entries do
            local previous = entries[replace_index - 1].epoch_input_offset
            if entries[replace_index].epoch_input_offset - previous < self.input_gap then
                break
            end
            replace_index = replace_index + 1
        end
        if replace_index > #entries then
            self.input_gap = self.input_gap << 1
            self.replace_cursor = 2
            return
        end
    end
    entries[#entries + 1] = save_entry(self, epoch_input_offset, machine)
    if replace_index then
        self.evicted[#self.evicted + 1] = table.remove(entries, replace_index)
        self.replace_cursor = replace_index
    end
end

local function find_nearest_entry(cache, epoch_input_offset)
    local entries = assert(cache.entries, "machine cache is closed or moved")
    assert(epoch_input_offset >= 0, "invalid epoch input offset")
    local nearest
    for _, entry in ipairs(entries) do
        if entry.epoch_input_offset > epoch_input_offset then
            break
        end
        nearest = entry
    end
    return nearest
end

-- Fork the nearest retained input boundary not past the requested offset.
function machine_cache_methods:nearest_not_past_epoch_input_offset(epoch_input_offset)
    local entry = find_nearest_entry(self, epoch_input_offset)
    local pair <close> = self:new_machine_pair_from_entry(entry)
    return pair:move(), entry.epoch_input_offset
end

-- Take ownership of the received pair and keep it unless a retained entry is strictly nearer.
function machine_cache_methods:nearer_not_past_epoch_input_offset_or(
    pair,
    pair_epoch_input_offset,
    epoch_input_offset_end
)
    local received_pair <close> = assert(pair, "missing machine pair")
    local entry = find_nearest_entry(self, epoch_input_offset_end)
    assert(pair_epoch_input_offset <= epoch_input_offset_end, "pair is past desired input")
    if entry.epoch_input_offset <= pair_epoch_input_offset then
        return received_pair:move(), pair_epoch_input_offset
    end
    local advancing_pair <close>, cached_epoch_input_offset =
        self:nearest_not_past_epoch_input_offset(epoch_input_offset_end)
    received_pair:close()
    return advancing_pair:move(), cached_epoch_input_offset
end

-- Runs the builder until a fixed point or mcycle_end and returns the break reason. Automatic yields
-- go to the optional callback, and a final manual yield stays unread for the caller.
local function run_to_stop(builder, machine, mcycle_end, on_yield_automatic)
    while true do
        local break_reason = builder:run(machine, mcycle_end)
        if is_at_fixed_point(break_reason) or is_target_mcycle(break_reason) then
            return break_reason
        elseif is_yielded_automatic(break_reason) then
            if on_yield_automatic then
                local yield_reason, data = receive_cmio_request(machine)
                on_yield_automatic(yield_reason, data)
            end
        end
        -- Other reasons (soft yields or console breaks) just keep going.
    end
end

-- Push the output hashes of an accepted input. Pending output hashes from other outcomes are discarded when the
-- input driver returns.
local function flush_pending_outputs(pending_outputs, outputs_frontier)
    for _, output_data in ipairs(pending_outputs) do
        hash_tree.frontier_push_back(outputs_frontier, keccak(output_data))
    end
end

-- Delivers a posted input, recording the root a rejection reverts to. The machine and
-- logged transition both leave inapplicable deliveries unchanged.
local function load_cmio_input(machine, input_data, revert_root_hash)
    if input_data ~= nil then
        machine:send_cmio_response(HTIF_YIELD_REASON_ADVANCE_STATE, input_data, revert_root_hash)
    end
end

-- Prepares an input for mcycle replay, uarch replay, and bundle collection alike. Called at the
-- input boundary, it returns the boundary's mcycle.
local function begin_input(builder, pair, epoch_input_offset, input_data)
    local machine = pair.machine
    local input_mcycle_base = machine:read_reg("mcycle")
    builder:begin_input(machine, epoch_input_offset, input_mcycle_base)
    pair:snapshot()
    load_cmio_input(machine, input_data, pair.revert_root_hash)
    return input_mcycle_base
end

------------------------------------------------------------
-- Mcycle computation hashes
--
-- The player advances the whole epoch once, collecting the machine state hash every period
-- as bundle roots, one per 2^LOG2_BUNDLE_MCYCLE_COUNT samples. A machine stopped at a
-- manual yield, halt, or mcycle overflow repeats its state hash to the end of its input's span, and
-- the machine pads the stream accordingly, so each input contributes a short prefix of real bundles
-- followed by one enormous repetition. A machine that halted, overflowed, or yielded with an
-- exception takes no later input, so it repeats its state hash through every later span as
-- well. Each completed input offers its final machine to a bounded cache as the next input's
-- virgin boundary. Later re-runs start from the closest input boundary its policy retained.
------------------------------------------------------------

-- Plain replay has the same input lifecycle as a sampled run.
local function noop() end
local function new_null_computation_hash_builder()
    return {
        begin_epoch = noop,
        begin_input = noop,
        run = function(_, machine, mcycle_end)
            return run_in_chunks(machine, mcycle_end)
        end,
        end_input = noop,
        end_epoch = noop,
    }
end

-- Rejected inputs sample the saved boundary, even when halt takes precedence over the yield.
local function get_mcycle_sample_hash(machine)
    if
        machine:read_reg("iflags_Y") ~= 0
        and machine:read_reg("htif_tohost_dev") == cartesi.HTIF_DEV_YIELD
        and machine:read_reg("htif_tohost_cmd") == cartesi.HTIF_YIELD_CMD_MANUAL
        and is_rx_rejected(machine:read_reg("htif_tohost_reason"))
    then
        return machine:read_revert_root_hash()
    end
    return machine:get_root_hash()
end

local function new_mcycle_pad_bundle(state_hash, bundle_height, expected_hash)
    local bundle = hash_tree.frontier_forest(bundle_height, "keccak256")
    hash_tree.frontier_forest_pad_back(bundle, state_hash)
    assert(hash_tree.frontier_forest_get_root_hash(bundle) == expected_hash, "mcycle padding bundle hash mismatch")
    return bundle
end

local function mcycle_computation_hash_push_collected(builder, machine, collected)
    local count = #collected.hashes
    local at_fixed_point = is_at_fixed_point(collected.break_reason)
    if at_fixed_point then
        -- The last root describes the fixed-point repetition, not additional coverage.
        count = count - 1
    end
    assert(
        count <= builder.max_bundles_per_input - builder.input_bundle_count,
        "mcycle collection exceeds the input's bundle capacity"
    )
    local final_bundle, pad_bundle
    if collected.final_bundle_sibling_hashes or at_fixed_point then
        local state_hash = get_mcycle_sample_hash(machine)
        if collected.final_bundle_sibling_hashes then
            final_bundle = hash_tree.frontier_forest({
                target_address = (1 << builder.bundle_height) - 1,
                log2_target_size = 0,
                log2_root_size = builder.bundle_height,
                target_hash = state_hash,
                root_hash = collected.hashes[count],
                sibling_hashes = collected.final_bundle_sibling_hashes,
            }, "keccak256")
        end
        if at_fixed_point then
            pad_bundle = new_mcycle_pad_bundle(state_hash, builder.bundle_height, collected.hashes[#collected.hashes])
        end
    end
    hash_tree.frontier_forest_append(
        builder.frontier,
        collected.hashes,
        1,
        final_bundle and count or count + 1,
        builder.bundle_height
    )
    if final_bundle then
        hash_tree.frontier_forest_push_back(builder.frontier, final_bundle)
    end
    builder.input_bundle_count = builder.input_bundle_count + count
    if at_fixed_point then
        builder.pad_bundle = pad_bundle
        local pad_count = builder.max_bundles_per_input - builder.input_bundle_count
        hash_tree.frontier_forest_pad_back(builder.frontier, builder.pad_bundle, pad_count, builder.bundle_height)
        builder.input_bundle_count = builder.max_bundles_per_input
    end
end

local function mcycle_computation_hash_begin_epoch(builder, machine)
    builder.frontier = hash_tree.frontier_forest(builder.height, "keccak256")
    builder.input_bundle_count = 0
    local collected =
        machine:collect_mcycle_root_hashes(machine:read_reg("mcycle"), builder.log2_period, 0, builder.bundle_height)
    assert(is_at_fixed_point(collected.break_reason), "mcycle computation hash started outside a fixed point")
    builder.pad_bundle = new_mcycle_pad_bundle(
        get_mcycle_sample_hash(machine),
        builder.bundle_height,
        collected.hashes[#collected.hashes]
    )
end

local function mcycle_computation_hash_begin_input(builder, _, epoch_input_offset)
    builder.epoch_input_offset = epoch_input_offset
    assert(
        hash_tree.frontier_forest_get_leaf_count(builder.frontier) == epoch_input_offset * builder.periods_per_input,
        "mcycle computation hash input is out of order"
    )
    builder.input_bundle_count = 0
    builder.mcycle_phase = 0
    builder.partial_bundle = nil
end

local function mcycle_computation_hash_run(builder, machine, mcycle_end)
    local collected = { mcycle_phase = builder.mcycle_phase, partial_bundle = builder.partial_bundle }
    local chunk_end = machine:read_reg("mcycle")
    repeat
        chunk_end = usaturating_add(chunk_end, builder.collection_chunk_size, mcycle_end)
        collected = machine:collect_mcycle_root_hashes(
            chunk_end,
            builder.log2_period,
            collected.mcycle_phase,
            builder.bundle_height,
            collected.partial_bundle
        )
        mcycle_computation_hash_push_collected(builder, machine, collected)
        pause()
    until not is_target_mcycle(collected.break_reason) or chunk_end == mcycle_end
    builder.mcycle_phase = collected.mcycle_phase
    builder.partial_bundle = collected.partial_bundle
    return collected.break_reason
end

local function mcycle_computation_hash_end_input(builder)
    assert(builder.input_bundle_count == builder.max_bundles_per_input, "mcycle computation hash input is incomplete")
    builder.input_bundle_count = 0
end

local function mcycle_computation_hash_end_epoch(builder)
    assert(builder.input_bundle_count == 0, "mcycle computation hash input was not closed")
    hash_tree.frontier_forest_pad_back(builder.frontier, builder.pad_bundle, nil, builder.bundle_height)
    return builder.frontier
end

-- Collects the epoch as roots of bundles of 2^LOG2_BUNDLE_MCYCLE_COUNT state hashes. Per-input
-- counts are in bundles, and the forest tracks total coverage.
local function new_mcycle_computation_hash_builder(log2_mcycles_per_period)
    local log2_periods_per_input = LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - log2_mcycles_per_period
    local height = LOG2_MAX_ADVANCE_STATES_PER_EPOCH + log2_periods_per_input
    return {
        periods_per_input = 1 << log2_periods_per_input,
        height = height,
        bundle_height = LOG2_BUNDLE_MCYCLE_COUNT,
        log2_period = log2_mcycles_per_period,
        collection_chunk_size = MCYCLES_PER_RUN_CHUNK,
        max_bundles_per_input = (1 << log2_periods_per_input) >> LOG2_BUNDLE_MCYCLE_COUNT,
        begin_epoch = mcycle_computation_hash_begin_epoch,
        begin_input = mcycle_computation_hash_begin_input,
        run = mcycle_computation_hash_run,
        end_input = mcycle_computation_hash_end_input,
        end_epoch = mcycle_computation_hash_end_epoch,
    }
end

------------------------------------------------------------
-- Uarch computation hashes
------------------------------------------------------------

-- Append execution bundles, halt repetitions, and the reset-ending bundle for one mcycle.
local function uarch_computation_hash_push_mcycle(builder, frontier, hashes, mcycle_hashes_begin, mcycle_hashes_end)
    local halt_hash = hashes[mcycle_hashes_end - 2]
    local reset_hash = hashes[mcycle_hashes_end - 1]
    local height = LOG2_MAX_UARCH_CYCLES_PER_MCYCLE - builder.bundle_height
    local bundles_per_mcycle = 1 << height
    local transient_bundle_count = mcycle_hashes_end - mcycle_hashes_begin - 2
    hash_tree.frontier_forest_append(
        frontier,
        hashes,
        mcycle_hashes_begin,
        mcycle_hashes_end - 2,
        builder.bundle_height
    )
    hash_tree.frontier_forest_pad_back(
        frontier,
        halt_hash,
        bundles_per_mcycle - 1 - transient_bundle_count,
        builder.bundle_height
    )
    hash_tree.frontier_forest_push_back(frontier, reset_hash, builder.bundle_height)
end

-- Append the ordinary mcycle groups, then repeat the final group at a fixed point.
-- Retain its forest so repetitions remain queryable below their roots during a dispute.
local function uarch_computation_hash_push_collected(builder, collected)
    local offsets = collected.mcycle_hash_offsets
    local available = #offsets - 1
    local log2_cycles = LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
    local remaining = builder.mcycles_per_period - builder.mcycle_count
    local count = available
    local at_fixed_point = is_at_fixed_point(collected.break_reason)
    if at_fixed_point then
        count = count - 1
    end
    assert(count <= remaining, "uarch collection exceeds the claim's mcycle capacity")
    for i = 1, count do
        uarch_computation_hash_push_mcycle(builder, builder.frontier, collected.hashes, offsets[i], offsets[i + 1])
    end
    builder.mcycle_count = builder.mcycle_count + count
    if not at_fixed_point or builder.mcycle_count == builder.mcycles_per_period then
        return
    end
    local pad_frontier = hash_tree.frontier_forest(log2_cycles, "keccak256")
    uarch_computation_hash_push_mcycle(
        builder,
        pad_frontier,
        collected.hashes,
        offsets[available],
        offsets[available + 1]
    )
    hash_tree.frontier_forest_pad_back(builder.frontier, pad_frontier)
    builder.mcycle_count = builder.mcycles_per_period
end

local function uarch_computation_hash_begin_input(builder, machine, epoch_input_offset, input_mcycle_base)
    builder.epoch_input_offset = epoch_input_offset
    builder.input_mcycle_base = input_mcycle_base
    local collected = machine:collect_uarch_cycle_root_hashes(cartesi.MCYCLE_MAX, 0)
    builder.revert_uarch_tail = collected.hashes
    builder.collection_mcycle_begin = usaturating_add(
        builder.input_mcycle_base,
        combine_input_mcycle_offset(builder.mcycles_per_period, builder.input_period_offset, 0)
    )
    builder.collection_mcycle_end = usaturating_add(
        builder.collection_mcycle_begin,
        builder.mcycles_per_period,
        usaturating_add(builder.input_mcycle_base, MAX_MCYCLES_PER_ADVANCE_STATE)
    )
end

-- Keep plain replay here so it shares input preparation and rejection handling with collection.
local function uarch_computation_hash_run(builder, machine, mcycle_end)
    mcycle_end = umin(mcycle_end, builder.collection_mcycle_end)
    local chunk_end = machine:read_reg("mcycle")
    if math.ult(chunk_end, builder.collection_mcycle_begin) then
        local wanted_mcycle = umin(mcycle_end, builder.collection_mcycle_begin)
        local break_reason = run_in_chunks(machine, wanted_mcycle)
        if not is_target_mcycle(break_reason) or wanted_mcycle ~= builder.collection_mcycle_begin then
            return break_reason
        end
        chunk_end = builder.collection_mcycle_begin
    end
    local collected
    repeat
        chunk_end = usaturating_add(chunk_end, builder.collection_chunk_size, mcycle_end)
        collected = machine:collect_uarch_cycle_root_hashes(chunk_end, builder.bundle_height, builder.revert_uarch_tail)
        builder:push_collected(collected)
        pause()
    until not is_target_mcycle(collected.break_reason) or chunk_end == mcycle_end
    return collected.break_reason
end

local function uarch_computation_hash_end_input(builder, machine)
    if builder.mcycle_count < builder.mcycles_per_period then
        -- An input stopped before the selected period contributes its fixed-point history.
        -- Rejection has already restored the pre-delivery boundary.
        builder:push_collected(machine:collect_uarch_cycle_root_hashes(cartesi.MCYCLE_MAX, builder.bundle_height))
    end
    assert(builder.mcycle_count == builder.mcycles_per_period, "uarch computation hash is incomplete")
end

local function uarch_computation_hash_begin_epoch(builder)
    builder.frontier = hash_tree.frontier_forest(builder.height, "keccak256")
    builder.mcycle_count = 0
end

-- begin_input saves the input boundary's uarch tail for rejection, and run collects one bundle root
-- per mcycle of the selected period. A fixed point before that period supplies its history instead.
local function new_uarch_cycle_computation_hash_builder(log2_mcycles_per_period, epoch_period_offset)
    local periods_per_input = 1 << (LOG2_MAX_MCYCLES_PER_ADVANCE_STATE - log2_mcycles_per_period)
    local _, input_period_offset = split_epoch_period_offset(periods_per_input, epoch_period_offset)
    local height = log2_mcycles_per_period + LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
    return {
        mcycles_per_period = 1 << log2_mcycles_per_period,
        height = height,
        input_period_offset = input_period_offset,
        bundle_height = LOG2_BUNDLE_UARCH_CYCLE_COUNT,
        collection_chunk_size = MCYCLES_PER_UARCH_COLLECTION_CHUNK,
        begin_epoch = uarch_computation_hash_begin_epoch,
        begin_input = uarch_computation_hash_begin_input,
        run = uarch_computation_hash_run,
        push_collected = uarch_computation_hash_push_collected,
        end_input = uarch_computation_hash_end_input,
        end_epoch = function(self)
            return self.frontier
        end,
    }
end

--------------------------------------------------------------------------------
-- Bundled hash trees
--
-- A computation hash commits to 2^height leaves. The forest stores bundle roots at their logical
-- heights. Opening a bundle reconstructs its individual state hashes and expands its
-- opaque leaf after verifying the root. Implicit repetitions share the expanded subtree.
--------------------------------------------------------------------------------

local tree_meta = { __index = {} }

-- Called only after a forest query reports an opaque path at a valid position.
local function open_bundle(tree, player, position)
    local bundle_index = position >> tree.bundle_height
    local bundle = tree:collect_bundle(player, bundle_index)
    hash_tree.frontier_forest_expand_leaf(tree.forest, bundle_index << tree.bundle_height, bundle)
end

-- Node hash queries use the given player to open a bundle only when its contents are needed.
-- docs:begin get_tree_node_hash
function tree_meta.__index:get_node_hash(player, position, height)
    local hash = hash_tree.frontier_forest_get_node_hash(self.forest, position, height)
    if not hash then
        open_bundle(self, player, position)
        hash = assert(hash_tree.frontier_forest_get_node_hash(self.forest, position, height))
    end
    return hash
end
-- docs:end get_tree_node_hash

function tree_meta.__index:get_root_hash()
    return hash_tree.frontier_forest_get_root_hash(self.forest)
end

-- Opens a bundle only when the sibling path reaches an opaque hash. The forest authenticates the
-- reconstructed subtree, and later queries reuse it (including in implicit padding).
-- docs:begin get_proof
function tree_meta.__index:get_proof(player, position, height)
    height = height or 0
    local siblings = hash_tree.frontier_forest_get_siblings(self.forest, position, height)
    if not siblings then
        open_bundle(self, player, position)
        siblings = assert(hash_tree.frontier_forest_get_siblings(self.forest, position, height))
    end
    return {
        target_address = position,
        log2_target_size = height,
        target_hash = self:get_node_hash(player, position, height),
        log2_root_size = self.height,
        root_hash = self:get_root_hash(),
        sibling_hashes = siblings,
    }
end
-- docs:end get_proof

-- The two child hashes, opening a bundle only if a node query needs it.
function tree_meta.__index:get_child_hashes(player, position, height)
    local child_height = height - 1
    return self:get_node_hash(player, position, child_height),
        self:get_node_hash(player, position + (1 << child_height), child_height)
end

-- The hash tree of 2^height state hashes, with collect_bundle reconstructing one bundle on demand.
local function new_tree(height, bundle_height, forest, collect_bundle)
    assert(forest.height == height, "the forest does not match the claim height")
    return setmetatable({
        height = height,
        bundle_height = bundle_height,
        forest = forest,
        collect_bundle = collect_bundle,
    }, tree_meta)
end

------------------------------------------------------------
-- Event responses
--
-- The handlers below produce responses to events the contracts emit. A player follows one
-- claim lineage: its mcycle claim, and, while that claim's match is suspended in a uarch
-- tournament, the uarch claim it committed there. Computation requests go to holders
-- of the relevant claim. Eliminate instructions need no machine and go to every player.
------------------------------------------------------------

local event_handler = {}

function event_handler.win_match_by_timeout(self, computation_hash)
    local tree = self.trees[computation_hash]
    local left, right = tree:get_child_hashes(self, 0, tree.height)
    return { computation_hash_left = left, computation_hash_right = right }
end

-- Eliminating a match needs no payload.
function event_handler.eliminate_match(self) -- luacheck: ignore 212 self
    return "nothing"
end

-- Returns the computation hash's two children and the proof of the final state hash at the last leaf.
local function new_claim(player, tree)
    local final_leaf_index = (1 << tree.height) - 1
    local computation_hash_left, computation_hash_right = tree:get_child_hashes(player, 0, tree.height)
    local final_state_hash_proof = tree:get_proof(player, final_leaf_index)
    return {
        computation_hash_left = computation_hash_left,
        computation_hash_right = computation_hash_right,
        final_state_hash_proof = final_state_hash_proof,
    }
end

-- The player's opening mcycle claim.
function event_handler.commit_mcycle_claim(self)
    local tree = self:new_mcycle_tree()
    self.trees[tree:get_root_hash()] = tree
    return new_claim(self, tree)
end

-- Returns the children of the node at (position, height) and of the child the bisection descends
-- into. Either query may open a stored bundle, which is authenticated before use. The bisection handlers
-- record the step they answer, which idle time interprets.
-- docs:begin reveal_bisection
function event_handler.reveal_bisection(self, computation_hash, position, height, other_left_node)
    self.bisection = { computation_hash = computation_hash, position = position, height = height }
    local tree = self.trees[computation_hash]
    local turn_left_node, turn_right_node = tree:get_child_hashes(self, position, height)
    local descend_left = turn_left_node ~= other_left_node
    local child_position = descend_left and position or position + (1 << (height - 1))
    local turn_next_left_node, turn_next_right_node = tree:get_child_hashes(self, child_position, height - 1)
    return {
        turn_left_node = turn_left_node,
        turn_right_node = turn_right_node,
        turn_next_left_node = turn_next_left_node,
        turn_next_right_node = turn_next_right_node,
    }
end
-- docs:end reveal_bisection

-- Returns the two leaves at the divergence and, past leaf zero, a proof of the agreed state hash
-- before them. At the first leaf of a bundle, the proof opens the preceding bundle.
function event_handler.seal_divergence(self, computation_hash, position, other_left_node)
    self.bisection = { computation_hash = computation_hash, position = position, height = 1 }
    local tree = self.trees[computation_hash]
    local turn_left_node, turn_right_node = tree:get_child_hashes(self, position, 1)
    local response = { turn_left_node = turn_left_node, turn_right_node = turn_right_node }
    local descend_left = turn_left_node ~= other_left_node
    local leaf_index = position + (descend_left and 0 or 1)
    if leaf_index ~= 0 then
        local agreed_leaf_index = leaf_index - 1
        response.agreed_state_hash_proof = tree:get_proof(self, agreed_leaf_index)
        assert(
            descend_left or response.agreed_state_hash_proof.target_hash == turn_left_node,
            "right divergence has the wrong agreed state"
        )
    end
    return response
end

-- Building a uarch claim can fail during machine replay, storage or RPC operations, as well as uarch execution.
local try_new_uarch_tree = util.protect(function(self, epoch_input_offset, input_period_offset)
    return self:new_uarch_tree(epoch_input_offset, input_period_offset)
end)

-- Returns a uarch claim over the disputed mcycle period (its final state hash is one of the two
-- contested values) and keeps its hash tree by computation hash.
function event_handler.commit_uarch_claim(self, epoch_input_offset, input_period_offset)
    -- A restarted bridge may deliver this event again for a claim a reopened player already stored.
    for _, claim in ipairs(self.uarch_claims) do
        if claim.epoch_input_offset == epoch_input_offset and claim.input_period_offset == input_period_offset then
            return new_claim(self, claim.tree)
        end
    end
    -- Retry construction on each request. Remember failures only to avoid repeating their reports.
    local period_key = string.format("%d:%d", epoch_input_offset, input_period_offset)
    local tree, err = try_new_uarch_tree(self, epoch_input_offset, input_period_offset)
    if not tree then
        if not self.reported_uarch_failures[period_key] then
            self.reported_uarch_failures[period_key] = true
            self.reporter:report_anomaly({
                kind = "uarch_claim_failed",
                detail = string.format("period %d: %s", input_period_offset, err),
                epoch_input_offset = epoch_input_offset,
                input_period_offset = input_period_offset,
                error = tostring(err),
            })
        end
        return "nothing"
    end
    self.reported_uarch_failures[period_key] = nil
    local claim = { epoch_input_offset = epoch_input_offset, input_period_offset = input_period_offset, tree = tree }
    self.uarch_claims[#self.uarch_claims + 1] = claim
    self:store_uarch_claim(claim)
    self.trees[tree:get_root_hash()] = tree
    return new_claim(self, tree)
end

-- Returns the access logs of the disputed transition, recorded on a fresh fork. The transition out
-- of an input boundary also logs the input delivery, and the one closing an instruction also logs
-- the uarch reset.
-- docs:begin prove_state_transition
function event_handler.prove_state_transition(self, epoch_input_offset, input_period_offset, state_transition_offset)
    local period_mcycle_offset, uarch_cycle = split_state_transition_offset(state_transition_offset)
    local pair <close> = self:new_machine_pair_at_epoch_input_offset(epoch_input_offset)
    local machine = pair.machine
    local input_data = self:read_input(epoch_input_offset)
    if state_transition_offset == 0 and input_period_offset == 0 and input_data then
        -- Logging never fails. A machine that is not waiting for the input logs the no-op inclusion.
        local send_cmio_log =
            machine:log_send_cmio_response(HTIF_YIELD_REASON_ADVANCE_STATE, input_data, pair.revert_root_hash)
        return { send_cmio_log = send_cmio_log, step_log = machine:log_step_uarch() }
    end
    local builder = self:new_null_computation_hash_builder()
    local input_mcycle_offset =
        combine_input_mcycle_offset(self.geometry.mcycles_per_period, input_period_offset, period_mcycle_offset)
    self:run_to_input_mcycle_offset(builder, pair, epoch_input_offset, input_data, input_mcycle_offset)
    self:run_to_uarch_cycle(builder, pair, epoch_input_offset, input_data, input_mcycle_offset, uarch_cycle)
    if uarch_cycle == UARCH_CYCLE_MAX then
        local step_log = machine:log_step_uarch()
        return { step_log = step_log, reset_uarch_log = machine:log_reset_uarch() }
    end
    return { step_log = machine:log_step_uarch() }
end
-- docs:end prove_state_transition

-- Verifies the disputed transition's logs without a machine, as the blockchain does, and returns
-- the state hash they reach (invalid logs raise an error). The transition out of an input boundary
-- includes the input, and the transition closing an instruction adds the uarch reset. The caller
-- supplies the input as the InputBox holds it, never a player's private input file.
local function validate_state_transition_response(
    input_data,
    root_hash_before,
    input_period_offset,
    state_transition_offset,
    response
)
    local _, uarch_cycle = split_state_transition_offset(state_transition_offset)
    local obtained_root_hash = root_hash_before
    if state_transition_offset == 0 and input_period_offset == 0 and input_data then
        obtained_root_hash = cartesi.machine:verify_send_cmio_response(
            HTIF_YIELD_REASON_ADVANCE_STATE,
            input_data,
            root_hash_before,
            response.send_cmio_log,
            root_hash_before
        )
    end
    obtained_root_hash = cartesi.machine:verify_step_uarch(obtained_root_hash, response.step_log)
    if uarch_cycle == UARCH_CYCLE_MAX then
        obtained_root_hash = cartesi.machine:verify_reset_uarch(obtained_root_hash, response.reset_uarch_log)
    end
    return obtained_root_hash
end

-- Returns the data and proof of the word that contains the address (registers may sit within a word).
local function prove_machine_word(machine, address)
    local target_address = address & ~WORD_MASK
    return machine:read_memory(target_address, WORD_SIZE),
        machine:get_proof(target_address, cartesi.HASH_TREE_LOG2_WORD_SIZE)
end

-- Proves that the settled final state is yielded manually with RX_ACCEPTED and authenticates
-- the word whose data is the outputs Merkle root.
-- docs:begin prove_outputs_merkle_root
local function get_outputs_merkle_root_proof(machine)
    local iflags_y_data, iflags_y_proof = prove_machine_word(machine, IFLAGS_Y_ADDRESS)
    local htif_tohost_data, htif_tohost_proof = prove_machine_word(machine, HTIF_TOHOST_ADDRESS)
    local tx_buffer_data, tx_buffer_proof = prove_machine_word(machine, CMIO_TX_BUFFER_ADDRESS)
    return {
        iflags_y_data = iflags_y_data,
        iflags_y_proof = iflags_y_proof,
        htif_tohost_data = htif_tohost_data,
        htif_tohost_proof = htif_tohost_proof,
        tx_buffer_data = tx_buffer_data,
        tx_buffer_proof = tx_buffer_proof,
    }
end

function event_handler.prove_outputs_merkle_root(self)
    return self.outputs_merkle_root_proof
end
-- docs:end prove_outputs_merkle_root

-- Authenticates the complete data at one expected machine-tree location. Its size follows the
-- proof, while this protocol requires every machine-validity target to be exactly one word.
local function verify_machine_word(data, proof, address, final_state_hash)
    assert(proof.root_hash == final_state_hash, "machine word proof root mismatch")
    assert(proof.log2_root_size == cartesi.HASH_TREE_LOG2_ROOT_SIZE, "machine word proof not whole-machine")
    assert(proof.target_address == (address & ~WORD_MASK), "machine word proof address mismatch")
    assert(proof.log2_target_size == cartesi.HASH_TREE_LOG2_WORD_SIZE, "machine word proof target not a word")
    assert(#data == 1 << proof.log2_target_size, "machine word data not a word")
    assert(hash_tree.get_data_root_hash(data, proof.log2_target_size) == proof.target_hash, "word data hash mismatch")
    hash_tree.verify_slice(proof)
end

-- Reads a little-endian 64-bit integer at a zero-based byte offset.
local function get_uint64(data, offset)
    return string.unpack("<I8", data, 1 + offset)
end

-- Establishes that the settled machine is yielded manually with RX_ACCEPTED, then returns the
-- outputs Merkle root authenticated at its tx-buffer word, matching Dave's machine validity proof.
local function validate_outputs_merkle_root_response(result, final_state_hash)
    verify_machine_word(result.iflags_y_data, result.iflags_y_proof, IFLAGS_Y_ADDRESS, final_state_hash)
    assert(get_uint64(result.iflags_y_data, IFLAGS_Y_ADDRESS & WORD_MASK) ~= 0, "final state not yielded")

    verify_machine_word(result.htif_tohost_data, result.htif_tohost_proof, HTIF_TOHOST_ADDRESS, final_state_hash)
    local htif_tohost = get_uint64(result.htif_tohost_data, HTIF_TOHOST_ADDRESS & WORD_MASK)
    local dev, cmd, reason = util.decode_htif_tohost(htif_tohost)
    assert(dev == cartesi.HTIF_DEV_YIELD, "tohost not a yield")
    assert(cmd == cartesi.HTIF_YIELD_CMD_MANUAL, "yield not manual")
    assert(reason == cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED, "yield reason not rx-accepted")

    verify_machine_word(result.tx_buffer_data, result.tx_buffer_proof, CMIO_TX_BUFFER_ADDRESS, final_state_hash)
    return result.tx_buffer_data
end

local player_meta = { __index = {} }

-- The player owns its epoch pair, agreed pair and entries. Temporary pairs own their scopes.
function player_meta.__close(self)
    if self.agreed_pair then
        self.agreed_pair:close()
        self.agreed_pair = nil
    end
    if self.epoch_pair then
        self.epoch_pair:close()
        self.epoch_pair = nil
    end
    if self.machine_cache then
        self.machine_cache:close()
        self.machine_cache = nil
    end
    self.epoch_builder = nil
end

-- Transfer construction state out of a <close> local without closing its resources.
function player_meta.__index:move()
    local player = setmetatable({}, getmetatable(self))
    for name, value in pairs(self) do
        player[name] = value
    end
    for name in pairs(self) do
        self[name] = nil
    end
    return player
end

-- Builders use the player's geometry and own only collection state.
function player_meta.__index:new_mcycle_computation_hash_builder()
    return new_mcycle_computation_hash_builder(self.geometry.log2_mcycles_per_period)
end

function player_meta.__index:new_uarch_cycle_computation_hash_builder(epoch_period_offset)
    return new_uarch_cycle_computation_hash_builder(self.geometry.log2_mcycles_per_period, epoch_period_offset)
end

function player_meta.__index:new_null_computation_hash_builder() -- luacheck: ignore 212 self
    return new_null_computation_hash_builder()
end

-- Obtain an exact input boundary without exposing entry selection to callers. A unit starts from the agreed
-- pair's copy when it is nearer than the cache entry, without going past.
function player_meta.__index:new_machine_pair_at_epoch_input_offset(epoch_input_offset)
    local entry = self.agreed_entry
    if
        entry
        and entry.epoch_input_offset <= epoch_input_offset
        and entry.epoch_input_offset > find_nearest_entry(self.machine_cache, epoch_input_offset).epoch_input_offset
    then
        local pair <close> = self.machine_cache:new_machine_pair_from_entry(entry)
        self:run_to_epoch_input_offset(pair, entry.epoch_input_offset, epoch_input_offset)
        return pair:move()
    end
    local pair <close>, cached_epoch_input_offset =
        self.machine_cache:nearest_not_past_epoch_input_offset(epoch_input_offset)
    self:run_to_epoch_input_offset(pair, cached_epoch_input_offset, epoch_input_offset)
    return pair:move()
end

-- Runs from an input boundary to the input mcycle offset or a fixed point, and returns the break
-- reason, the manual yield reason, and the input's base mcycle. The epoch's own run passes "monitor_outputs" as
-- the mode, and its outputs stay local until acceptance pushes them to the player's outputs frontier, if it has
-- one, and reports each to the reporter. Replays pass no mode.
-- A rejected input is reverted here. Callers commit a completed input once it no longer needs its snapshot.
-- luacheck: push ignore self
function player_meta.__index:run_to_input_mcycle_offset(
    builder,
    pair,
    epoch_input_offset,
    input_data,
    input_mcycle_offset,
    mode
)
    if input_mcycle_offset == 0 then
        return
    end
    local machine = pair.machine
    assert(mode == nil or mode == "monitor_outputs", "unknown run mode")
    local monitor_outputs = mode == "monitor_outputs"
    local input_mcycle_base = begin_input(builder, pair, epoch_input_offset, input_data)
    local pending_outputs = {}
    -- First four bytes of keccak256("DelegateCallVoucher(address,bytes)"). No ABI decoding is needed.
    local delegate_call_selector = "\x10\x32\x1e\x8b"
    local on_yield_automatic
    if monitor_outputs then
        function on_yield_automatic(yield_reason, output_data)
            if is_tx_output(yield_reason) then
                -- Outputs are numbered from 0 in each input
                local input_output_offset = #pending_outputs
                if machine:read_reg("htif_tohost_data") > CMIO_TX_BUFFER_LENGTH then
                    self.reporter:report_anomaly({
                        kind = "oversized_output",
                        detail = string.format("output %d is larger than the tx buffer", input_output_offset),
                        epoch_input_offset = epoch_input_offset,
                        input_output_offset = input_output_offset,
                    })
                end
                if output_data:sub(1, 4) == delegate_call_selector then
                    self.reporter:report_anomaly({
                        kind = "delegate_call_voucher",
                        detail = string.format(
                            "output %d is a voucher with the delegate-call selector",
                            input_output_offset
                        ),
                        epoch_input_offset = epoch_input_offset,
                        input_output_offset = input_output_offset,
                    })
                end
                pending_outputs[#pending_outputs + 1] = output_data
            end
        end
    end
    local mcycle_end = usaturating_add(input_mcycle_base, input_mcycle_offset)
    local break_reason = run_to_stop(builder, machine, mcycle_end, on_yield_automatic)
    if not is_at_fixed_point(break_reason) then
        return break_reason, nil, input_mcycle_base
    end
    local yield_reason
    if is_yielded_manual(break_reason) then
        yield_reason = receive_cmio_request(machine)
    end
    if is_rx_rejected(yield_reason) then
        pair:revert()
    else
        if monitor_outputs and is_rx_accepted(yield_reason) then
            local outputs_frontier = self.outputs_frontier
            -- The outputs tree holds the outputs of every epoch, so the first output's index is the leaf count
            local first_output_index = outputs_frontier and hash_tree.frontier_get_leaf_count(outputs_frontier)
            if outputs_frontier then
                -- The contracts read the outputs Merkle root from the first word of the tx buffer
                local outputs_merkle_root = machine:read_memory(CMIO_TX_BUFFER_ADDRESS, WORD_SIZE)
                flush_pending_outputs(pending_outputs, outputs_frontier)
                self:check_outputs_merkle_root(outputs_merkle_root, { epoch_input_offset = epoch_input_offset })
            end
            for index, output_data in ipairs(pending_outputs) do
                self.reporter:report_output({
                    epoch_input_offset = epoch_input_offset,
                    input_output_offset = index - 1,
                    output_index = first_output_index and first_output_index + index - 1,
                    output_data = output_data,
                })
            end
        end
        if is_rx_accepted(yield_reason) then
            pair.revert_root_hash = machine:get_root_hash()
        end
    end
    builder:end_input(machine)
    return break_reason, yield_reason, input_mcycle_base
end

function player_meta.__index:run_to_uarch_cycle(
    builder,
    pair,
    epoch_input_offset,
    input_data,
    input_mcycle_offset,
    uarch_cycle
)
    local machine = pair.machine
    assert(machine:read_reg("uarch_cycle") <= uarch_cycle, "machine is past desired state")
    if uarch_cycle == 0 then
        return
    end
    if input_mcycle_offset == 0 then
        begin_input(builder, pair, epoch_input_offset, input_data)
    end
    return machine:run_uarch(uarch_cycle)
end

-- luacheck: pop

-- Replay completed inputs, leaving the target input undelivered.
function player_meta.__index:run_to_epoch_input_offset(pair, epoch_input_offset_begin, epoch_input_offset_end)
    local builder = self:new_null_computation_hash_builder()
    builder:begin_epoch(pair.machine)
    for epoch_input_offset = epoch_input_offset_begin, math.min(epoch_input_offset_end, self.input_count) - 1 do
        local input_data = self:read_input(epoch_input_offset)
        local break_reason, yield_reason = self:run_to_input_mcycle_offset(
            builder,
            pair,
            epoch_input_offset,
            input_data,
            MAX_MCYCLES_PER_ADVANCE_STATE
        )
        local stopped = not is_rx_accepted(yield_reason) and not is_rx_rejected(yield_reason)
        if stopped then
            assert(is_at_fixed_point(break_reason), "input stopped outside a fixed point")
        end
        pair:commit()
        if stopped then
            break
        end
    end
    return builder:end_epoch()
end

-- Records an input, which runs in idle time, so an open epoch never delays a response in a sealed epoch's
-- dispute.
function event_handler.input_added(self, epoch_input_offset, path)
    self:add_pending_input(epoch_input_offset, path)
end

-- Runs one step of idle work, and returns whether more remains. Pending inputs come first. A sealed epoch has
-- none, and advances its agreed pair once it bisects.
function event_handler.idle(self)
    if self:has_pending_input() then
        self:run_next_input()
        return self:has_pending_input()
    end
    return self.bisection ~= nil and self:advance_agreed_pair()
end

--------------------------------------------------------------------------------
-- Agreed pair
--
-- While a sealed epoch is in dispute, the player advances a machine toward the start of the dispute interval
-- in idle time, so a unit that needs a machine there starts next to it instead of at a distant cache entry.
-- The bisection handlers record the step they answer, and idle time interprets it. The pair advances only
-- while the mcycle claim's dispute interval lies inside one gap between consecutive cache entries, and it
-- starts at the gap's first entry. Units start from the saved machine of the input boundary the pair last
-- committed. The pair only saves replay, so a reopen removes it. With an epoch directory, it runs in agreed/,
-- and the saved machine is its backup machine.
--------------------------------------------------------------------------------

local function drop_agreed_pair(self)
    if self.agreed_pair then
        self.agreed_pair:close()
        self.agreed_pair, self.agreed_entry = nil, nil
    end
    self.driver.remove_machine(self.agreed_directory)
end

local function set_agreed_entry(self, epoch_input_offset)
    local entry = self.agreed_pair:get_committed_entry()
    entry.epoch_input_offset = epoch_input_offset
    entry.root_hash = self.agreed_pair.machine:get_root_hash()
    self.agreed_entry = entry
end

-- Advances the agreed pair by one input toward the start of the mcycle claim's dispute interval, and returns
-- whether more remains. A pair past that start, or outside the gap the interval lies in, is dropped. A uarch
-- claim's bisection stays inside the input of the mcycle claim's last interval and leaves the pair alone.
function player_meta.__index:advance_agreed_pair()
    local bisection = self.bisection
    if self.trees[bisection.computation_hash].forest ~= self.mcycle_forest then
        return false
    end
    local periods_per_input = self.geometry.periods_per_input
    local first = math.min(bisection.position // periods_per_input, self.input_count)
    local last = math.min((bisection.position + (1 << bisection.height) - 1) // periods_per_input, self.input_count)
    local start = find_nearest_entry(self.machine_cache, first)
    local inside = start == find_nearest_entry(self.machine_cache, last) and start.epoch_input_offset < first
    local offset = self.agreed_entry and self.agreed_entry.epoch_input_offset
    if offset and not (inside and start.epoch_input_offset <= offset and offset <= first) then
        drop_agreed_pair(self)
    end
    if not inside then
        return false
    end
    if not self.agreed_pair then
        local pair <close> = self.machine_cache:new_machine_pair_from_entry(start, self.agreed_directory)
        self.agreed_pair = pair:move()
        set_agreed_entry(self, start.epoch_input_offset)
        return true
    end
    offset = self.agreed_entry.epoch_input_offset
    if offset == first then
        return false
    end
    self:run_to_epoch_input_offset(self.agreed_pair, offset, offset + 1)
    set_agreed_entry(self, offset + 1)
    return offset + 1 < first
end

-- An input is pending from the event that delivers it until it runs. input_count counts the inputs that ran,
-- and pending_input_count the ones after them.
function player_meta.__index:add_pending_input(epoch_input_offset, path)
    local next_epoch_input_offset = self.input_count + self.pending_input_count
    -- A reopened player's listener delivers inputs already pending or run again. A player that knows where an
    -- input is keeps it, and a reopened one learns it. The listener checks that each one is the input it
    -- delivered before the relaunch.
    if epoch_input_offset < next_epoch_input_offset then
        if not self.input_paths[epoch_input_offset + 1] then
            self:store_input(epoch_input_offset, path)
        end
        return
    end
    assert(self.epoch_pair, "epoch is not open")
    assert(epoch_input_offset == next_epoch_input_offset, "input events are not ordered")
    assert(epoch_input_offset < 1 << LOG2_MAX_ADVANCE_STATES_PER_EPOCH, "input offset past the epoch's input limit")
    self:store_input(epoch_input_offset, path)
    self.pending_input_count = self.pending_input_count + 1
end

function player_meta.__index:has_pending_input()
    return self.pending_input_count > 0
end

function player_meta.__index:run_pending_inputs()
    while self:has_pending_input() do
        self:run_next_input()
    end
end

-- The number of inputs delivered and not yet run. They are the last ones delivered.
function player_meta.__index:get_pending_input_count()
    return self.pending_input_count
end

-- Advances the epoch pair over the next pending input. The pair is scoped while it runs, so an error releases
-- the machine and any rollback snapshot.
function player_meta.__index:run_next_input()
    local pair <close> = assert(self.epoch_pair, "epoch is not open")
    local builder = self.epoch_builder
    self.epoch_pair, self.epoch_builder = nil, nil
    local epoch_input_offset = self.input_count
    self.input_count, self.pending_input_count = epoch_input_offset + 1, self.pending_input_count - 1
    if not self.epoch_stopped then
        local break_reason, yield_reason = self:run_to_input_mcycle_offset(
            builder,
            pair,
            epoch_input_offset,
            self:read_input(epoch_input_offset),
            MAX_MCYCLES_PER_ADVANCE_STATE,
            "monitor_outputs"
        )
        if not is_rx_accepted(yield_reason) and not is_rx_rejected(yield_reason) then
            assert(is_at_fixed_point(break_reason), "input stopped outside a fixed point")
            self.epoch_stopped = true
            local cause
            if is_halted(break_reason) then
                cause = "machine halted"
            elseif is_mcycle_overflow(break_reason) then
                cause = "machine cycle limit reached"
            elseif yield_reason == cartesi.HTIF_YIELD_MANUAL_REASON_TX_EXCEPTION then
                cause = "application exception"
            else
                cause = string.format("unexpected manual yield reason %d", yield_reason)
            end
            self.reporter:report_anomaly({
                kind = "execution_stopped",
                detail = "the machine stopped: " .. cause,
                epoch_input_offset = epoch_input_offset,
                cause = cause,
            })
        end
    end
    self.machine_cache:consider(epoch_input_offset + 1, pair.machine)
    if self.outputs_frontier then
        self.output_count = hash_tree.frontier_get_leaf_count(self.outputs_frontier)
            - hash_tree.frontier_get_leaf_count(self.previous_outputs_frontier)
    end
    self:commit_epoch_state(pair, builder)
    -- The boundary is recorded, so the input no longer needs its snapshot
    pair:commit()
    self.epoch_pair, self.epoch_builder = pair:move(), builder
end

-- Retain the final machine before closing execution so the next player can
-- accumulate inputs while this player disputes the sealed epoch.
function event_handler.epoch_sealed(self, input_count)
    -- A relaunched player's listener delivers the seal again, which must cover the inputs that ran.
    if self.mcycle_forest then
        fatal_assert(
            errors.EXIT_CHAIN_ERROR,
            input_count == nil or input_count == self.input_count,
            "sealed input count mismatch"
        )
        return
    end
    -- The claim covers every input delivered
    self:run_pending_inputs()
    fatal_assert(
        errors.EXIT_CHAIN_ERROR,
        input_count == nil or input_count == self.input_count,
        "sealed input count mismatch"
    )
    local pair <close> = assert(self.epoch_pair, "epoch is not open")
    self.epoch_pair = nil
    self.outputs_merkle_root_proof = get_outputs_merkle_root_proof(pair.machine)
    self.final_state_hash = pair.machine:get_root_hash()
    local builder = self.epoch_builder
    self.epoch_builder = nil
    self.mcycle_forest = builder:end_epoch()
    self:seal_epoch_state(pair)
end

-- docs:begin collect_mcycle_bundle
function player_meta.__index:collect_mcycle_bundle(epoch_input_offset, input_bundle_offset)
    local pair <close> = self:new_machine_pair_at_epoch_input_offset(epoch_input_offset)
    local machine = pair.machine
    local builder = self:new_null_computation_hash_builder()
    -- Deliver the input and stay at its boundary. The machine advances to the bundle and pads it
    -- with its fixed-point state hash when the input stops early.
    begin_input(builder, pair, epoch_input_offset, self:read_input(epoch_input_offset))
    -- Run to the start of the bundle in chunks, through automatic yields, and collect the bundle from there.
    local log2_period = self.geometry.log2_mcycles_per_period
    local bundle_mcycle_begin =
        usaturating_add(machine:read_reg("mcycle"), input_bundle_offset << (log2_period + LOG2_BUNDLE_MCYCLE_COUNT))
    local break_reason
    repeat
        break_reason = run_in_chunks(machine, bundle_mcycle_begin)
    until is_target_mcycle(break_reason) or is_at_fixed_point(break_reason)
    local hashes = machine:collect_mcycle_bundle(0, log2_period, LOG2_BUNDLE_MCYCLE_COUNT)
    local forest = hash_tree.frontier_forest(LOG2_BUNDLE_MCYCLE_COUNT, "keccak256")
    hash_tree.frontier_forest_append(forest, hashes, 1, #hashes + 1)
    return forest
end
-- docs:end collect_mcycle_bundle

-- docs:begin build_uarch_cycle_computation_hash
function player_meta.__index:build_uarch_cycle_computation_hash(epoch_input_offset, input_period_offset)
    local pair <close> = self:new_machine_pair_at_epoch_input_offset(epoch_input_offset)
    local machine = pair.machine
    local builder = self:new_uarch_cycle_computation_hash_builder(
        combine_epoch_period_offset(self.geometry.periods_per_input, epoch_input_offset, input_period_offset)
    )
    builder:begin_epoch(machine)
    self:run_to_input_mcycle_offset(
        builder,
        pair,
        epoch_input_offset,
        self:read_input(epoch_input_offset),
        (input_period_offset + 1) * self.geometry.mcycles_per_period
    )
    return builder:end_epoch()
end
-- docs:end build_uarch_cycle_computation_hash

-- docs:begin collect_uarch_cycle_bundle
function player_meta.__index:collect_uarch_cycle_bundle(epoch_input_offset, input_period_offset, period_mcycle_offset)
    local pair <close> = self:new_machine_pair_at_epoch_input_offset(epoch_input_offset)
    local machine = pair.machine
    local tail = machine:collect_uarch_cycle_root_hashes(cartesi.MCYCLE_MAX, 0)
    local revert_uarch_tail = tail.hashes
    local builder = self:new_null_computation_hash_builder()
    local input_data = self:read_input(epoch_input_offset)
    local input_mcycle_offset =
        combine_input_mcycle_offset(self.geometry.mcycles_per_period, input_period_offset, period_mcycle_offset)
    if input_mcycle_offset == 0 then
        begin_input(builder, pair, epoch_input_offset, input_data)
    else
        self:run_to_input_mcycle_offset(builder, pair, epoch_input_offset, input_data, input_mcycle_offset)
    end
    -- Replay may already have rolled back a rejected input. Its restored boundary
    -- supplies the same uarch history as the tail captured before delivery. The mcycle's
    -- uarch hashes are collected one per uarch cycle until the halt, then pushed as the builder
    -- pushes every mcycle.
    local collected =
        machine:collect_uarch_cycle_root_hashes(usaturating_add(machine:read_reg("mcycle"), 1), 0, revert_uarch_tail)
    local offsets = collected.mcycle_hash_offsets
    local forest = hash_tree.frontier_forest(LOG2_BUNDLE_UARCH_CYCLE_COUNT, "keccak256")
    uarch_computation_hash_push_mcycle({ bundle_height = 0 }, forest, collected.hashes, offsets[1], offsets[2])
    return forest
end
-- docs:end collect_uarch_cycle_bundle

-- The player keeps only where each input is. The input's file lasts as long as the epoch, and the player
-- reads it whenever it replays or proves the input. A missing file fails the event that names it, before
-- the input is pending.
function player_meta.__index:store_input(epoch_input_offset, path)
    assert(fs.exists(path), "missing input file: " .. path)
    self.input_paths[epoch_input_offset + 1] = path
end

-- Returns nil past the applied inputs.
function player_meta.__index:read_input(epoch_input_offset)
    if epoch_input_offset >= self.input_count then
        return nil
    end
    local path = assert(self.input_paths[epoch_input_offset + 1], "the input was not delivered")
    return fs.read_file(path)
end

-- Reports an outputs Merkle root that differs from the root of the player's outputs frontier, at the input or
-- boundary of the epoch where (either { epoch_input_offset = <offset> } or { epoch_boundary = "start" or "end" }).
-- A player without an outputs frontier checks nothing.
function player_meta.__index:check_outputs_merkle_root(outputs_merkle_root, where)
    if not self.outputs_frontier then
        return
    end
    local outputs_frontier_root_hash = hash_tree.frontier_get_root_hash(self.outputs_frontier)
    if outputs_merkle_root ~= outputs_frontier_root_hash then
        local anomaly = {
            kind = "outputs_merkle_root_mismatch",
            epoch_input_offset = where.epoch_input_offset,
            epoch_boundary = where.epoch_boundary,
            outputs_merkle_root = cartesi.tohex(outputs_merkle_root),
            outputs_frontier_root_hash = cartesi.tohex(outputs_frontier_root_hash),
        }
        anomaly.detail = string.format(
            "the outputs Merkle root %sis %s, but the outputs hash to %s",
            where.epoch_boundary and "at the epoch's " .. where.epoch_boundary .. " " or "",
            anomaly.outputs_merkle_root,
            anomaly.outputs_frontier_root_hash
        )
        self.reporter:report_anomaly(anomaly)
    end
end

-- Bundle indices span the epoch, so the collector splits each into an input and a bundle offset in it.
local function collect_mcycle_tree_bundle(_, player, epoch_bundle_offset)
    local bundles_per_input = player.geometry.periods_per_input >> LOG2_BUNDLE_MCYCLE_COUNT
    local epoch_input_offset = epoch_bundle_offset // bundles_per_input
    local input_bundle_offset = epoch_bundle_offset % bundles_per_input
    return player:collect_mcycle_bundle(epoch_input_offset, input_bundle_offset)
end

function player_meta.__index:new_mcycle_tree()
    return new_tree(
        self.geometry.mcycle_height,
        LOG2_BUNDLE_MCYCLE_COUNT,
        self.mcycle_forest,
        collect_mcycle_tree_bundle
    )
end

-- Bundles are the mcycles of one period, so a bundle index is an mcycle offset in that period.
local function collect_uarch_tree_bundle(tree, player, period_mcycle_offset)
    return player:collect_uarch_cycle_bundle(tree.epoch_input_offset, tree.input_period_offset, period_mcycle_offset)
end

-- A stored claim supplies its forest.
function player_meta.__index:new_uarch_tree(epoch_input_offset, input_period_offset, forest)
    local tree = new_tree(
        self.geometry.uarch_height,
        LOG2_BUNDLE_UARCH_CYCLE_COUNT,
        forest or self:build_uarch_cycle_computation_hash(epoch_input_offset, input_period_offset),
        collect_uarch_tree_bundle
    )
    tree.epoch_input_offset, tree.input_period_offset = epoch_input_offset, input_period_offset
    return tree
end

-- A copy of the outputs frontier the previous epochs left, if there is one.
local function new_outputs_frontier(previous_outputs_frontier)
    if not previous_outputs_frontier then
        return nil
    end
    assert(
        #previous_outputs_frontier == cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT + 1
            and previous_outputs_frontier.hash_function == cartesi.keccak256,
        "previous_outputs_frontier is not an outputs frontier"
    )
    return hash_tree.frontier_copy(previous_outputs_frontier)
end

-- The fields every player starts with. Install the anomaly reporter before initialization or reopening can
-- report. The player reports what it observes but cannot vouch for, such as outputs that do not hash to the root
-- the machine holds, as a table with its kind, a detail that describes it, and the input it occurred at, if any,
-- by its offset in the epoch, as epoch_input_offset. The shared event handlers are read-only.
local function new_empty_player(dapp_contract, options)
    return setmetatable({
        event_handler = event_handler,
        reporter = assert(options.reporter, "a player needs an anomaly reporter"),
        label = options.label or "honest",
        driver = assert(options.driver, "a player needs a driver"),
        epoch_directory = options.epoch_directory,
        agreed_directory = get_epoch_path(options.epoch_directory, "agreed"),
        checkpoint_directory = options.checkpoint_directory,
        dapp_contract = dapp_contract,
        geometry = dapp_contract.geometry,
        input_count = 0,
        pending_input_count = 0,
        input_paths = {},
        output_count = options.previous_outputs_frontier and 0,
        trees = {},
        uarch_claims = {},
        reported_uarch_failures = {},
        previous_outputs_frontier = new_outputs_frontier(options.previous_outputs_frontier),
    }, player_meta)
end

-- Opens the epoch on the player's epoch pair, which must hold the initial machine.
local function open_epoch(self)
    local machine = self.epoch_pair.machine
    self.epoch_builder = self:new_mcycle_computation_hash_builder()
    self.epoch_builder:begin_epoch(machine)
    self.outputs_frontier = new_outputs_frontier(self.previous_outputs_frontier)
    self:check_outputs_merkle_root(machine:read_memory(CMIO_TX_BUFFER_ADDRESS, WORD_SIZE), { epoch_boundary = "start" })
end

-- Transform values while preserving their keys.
local function map(values, transform)
    local result = {}
    for key, value in pairs(values) do
        result[key] = transform(value)
    end
    return result
end

-- Check readiness at the current cycle, so halt takes precedence over manual yield as in the CLI.
-- Inspect the yield header without reading an output payload, and require pristine uarch state.
local function assert_rolling_template(machine)
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        is_yielded_manual(machine:run(machine:read_reg("mcycle")))
            and machine:read_reg("htif_tohost_dev") == cartesi.HTIF_DEV_YIELD
            and machine:read_reg("htif_tohost_cmd") == cartesi.HTIF_YIELD_CMD_MANUAL
            and machine:read_reg("htif_tohost_reason") == cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED,
        "initial machine is not waiting on an rx-accepted manual yield"
    )
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        machine:get_node_hash(cartesi.UARCH_STATE_START_ADDRESS, cartesi.UARCH_STATE_LOG2_SIZE)
            == cartesi.UARCH_PRISTINE_STATE_HASH,
        "initial machine uarch state is not pristine"
    )
end

-- Reopens a cache stored by store_machine_cache, with its policy state and entries.
local function load_machine_cache(driver, directory, path)
    local stored = cartesi.fromjson(fs.read_file(path))
    fatal_assert(errors.EXIT_STATE_ERROR, #stored.entries > 0, "machine cache has no entries")
    local cache <close> = new_empty_machine_cache(driver, directory, stored.capacity)
    cache.input_gap = stored.input_gap
    cache.replace_cursor = stored.replace_cursor
    cache.last_epoch_input_offset = stored.last_epoch_input_offset
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        math.type(cache.input_gap) == "integer" and cache.input_gap > 0,
        "invalid machine cache input gap"
    )
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        math.type(cache.replace_cursor) == "integer",
        "invalid machine cache replace cursor"
    )
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        math.type(cache.last_epoch_input_offset) == "integer",
        "invalid machine cache input offset"
    )
    for i, stored_entry in ipairs(stored.entries) do
        local epoch_input_offset = stored_entry.epoch_input_offset
        local entry = driver.load_saved_machine(
            get_epoch_path(directory, "entries/" .. epoch_input_offset),
            cartesi.fromhex(stored_entry.root_hash)
        )
        entry.epoch_input_offset = epoch_input_offset
        cache.entries[i] = entry
    end
    return cache:move()
end

-- Stores the cache's policy state and entries in a file, for load_machine_cache, and syncs its directory.
local function store_machine_cache(self, path)
    local entries = {}
    for i, entry in ipairs(self.entries) do
        entries[i] = { epoch_input_offset = entry.epoch_input_offset, root_hash = cartesi.tohex(entry.root_hash) }
    end
    fs.write_durable_file(cartesi.tojson({
        capacity = self.capacity,
        input_gap = self.input_gap,
        replace_cursor = self.replace_cursor,
        last_epoch_input_offset = self.last_epoch_input_offset,
        entries = entries,
    }, 2) .. "\n", path)
    fs.sync_directory(fs.get_parent_directory(path))
end

-- Loads an outputs frontier stored with hash_tree.frontier_store.
local function load_outputs_frontier(path)
    return hash_tree.frontier_load(path, cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
end

--------------------------------------------------------------------------------
-- Epoch directory
--
-- A player given an epoch directory keeps its epoch run and dispute there, so it can reopen after a
-- crash or an error. state.json records the newest input boundary, then the seal and each uarch
-- claim, and is the only commit point. Everything it reaches is durable before it is written, and
-- reopening removes what it does not reach. The epoch machine changes in place during an input, so
-- reopening restores machine.backup when the epoch machine does not match state.json, which happens
-- until state.json records the input's end.
-- Small player fields are inline in state.json, and large ones are named by the file that holds
-- them. A field is absent when the player does not have it, so an open epoch has an epoch_builder
-- and a sealed epoch has the seal's fields instead. Inputs are not in the epoch directory: the
-- listener delivers them again after a relaunch, in files that outlast the epoch's dispute.
-- The forests directory contains one tree directory per claim: mcycle/ for the epoch builder
-- and sealed mcycle forest, and uarch-<input>-<period>/ for each uarch claim.
-- The player performs every step through its driver, and the ephemeral driver performs none.
--------------------------------------------------------------------------------

local EPOCH_SUBDIRECTORIES = { "entries", "forests" }

-- state.json names the file of each large player field. The boundary files take the input count,
-- so a new boundary never overwrites the files the committed state.json names.
local function get_boundary_files(input_count)
    return {
        epoch_builder = "frontier-" .. input_count .. ".json",
        outputs_frontier = "outputs-frontier-" .. input_count .. ".json",
        machine_cache = "machine-cache-" .. input_count .. ".json",
    }
end

local MCYCLE_FOREST_FILE = "mcycle-forest.json"

local function get_uarch_claim_name(epoch_input_offset, input_period_offset)
    return "uarch-" .. epoch_input_offset .. "-" .. input_period_offset
end

-- Each claim forest owns its tree directory. The builder and sealed mcycle forest are the same forest.
local function store_forest(forest, directory, name, frontier_file)
    local forests_directory = directory .. "/forests"
    local forest_directory = forests_directory .. "/" .. name
    if not fs.exists(forest_directory) then
        fs.create_directory(forest_directory)
    end
    hash_tree.frontier_forest_store(forest, forest_directory, directory .. "/" .. frontier_file)
    fs.sync_directory(forests_directory)
end

local function remove_forest_directory(directory)
    for _, name in ipairs(fs.list_directory(directory)) do
        fs.remove_file(directory .. "/" .. name)
    end
    fs.remove_directory(directory)
end

-- The files the layout creates next to state.json, which reopening removes when state.json does not
-- name them.
local EPOCH_FILE_PATTERNS = {
    "^frontier%-%d+%.json$",
    "^outputs%-frontier%-%d+%.json$",
    "^last%-output%-%d+%.json$",
    "^machine%-cache%-%d+%.json$",
    "^mcycle%-forest%.json$",
    "^uarch%-%d+%-%d+%.json$",
}

local function is_epoch_file(name)
    for _, pattern in ipairs(EPOCH_FILE_PATTERNS) do
        if name:match(pattern) then
            return true
        end
    end
    return name:find(".tmp.", 1, true) ~= nil
end

-- The version of the layout of epoch directories, which state.json records
local EPOCH_STATE_VERSION = 8

-- state.json keeps the sealed epoch's outputs Merkle root proof inline.
local EPOCH_STATE_SCHEMAS = {
    EpochState = { outputs_merkle_root_proof = "OutputsMerkleRootProof", uarch_claims = "UarchClaims" },
    UarchClaims = { items = "Default" },
    OutputsMerkleRootProof = {
        iflags_y_data = "Base64",
        iflags_y_proof = "Proof",
        htif_tohost_data = "Base64",
        htif_tohost_proof = "Proof",
        tx_buffer_data = "Base64",
        tx_buffer_proof = "Proof",
    },
}

-- The text of state.json for the player's fields, with the files that hold the large ones.
local function encode_epoch_state(self, root_hash, files, pad_bundle)
    local state = {
        version = EPOCH_STATE_VERSION,
        input_count = self.input_count,
        output_count = self.output_count,
        root_hash = cartesi.tohex(root_hash),
        epoch_stopped = self.epoch_stopped == true,
        initial_outputs_merkle_root = self.previous_outputs_frontier
            and cartesi.tohex(hash_tree.frontier_get_root_hash(self.previous_outputs_frontier)),
        outputs_frontier = files.outputs_frontier,
        machine_cache = files.machine_cache,
    }
    if files.epoch_builder then
        state.epoch_builder = {
            frontier = files.epoch_builder,
            pad_bundle = cartesi.tohex(hash_tree.frontier_forest_get_root_hash(pad_bundle)),
        }
    else
        state.mcycle_forest = files.mcycle_forest
        state.outputs_merkle_root_proof = self.outputs_merkle_root_proof
        state.uarch_claims = map(self.uarch_claims, function(claim)
            return {
                epoch_input_offset = claim.epoch_input_offset,
                input_period_offset = claim.input_period_offset,
                forest = get_uarch_claim_name(claim.epoch_input_offset, claim.input_period_offset) .. ".json",
            }
        end)
    end
    return cartesi.tojson(state, 2, "EpochState", EPOCH_STATE_SCHEMAS) .. "\n"
end

-- Commits the player's fields in state.json. The caller makes the files it names durable first.
-- Afterwards, the files only the previous state.json named and the evicted cache entries are removed.
local function store_epoch_state(self, root_hash, files, pad_bundle)
    local directory = self.epoch_directory
    self.driver.commit_state(directory, function()
        return encode_epoch_state(self, root_hash, files, pad_bundle)
    end)
    self.machine_cache:remove_evicted()
    local named, stale = {}, {}
    for _, name in pairs(files) do
        named[name] = true
    end
    for _, name in pairs(self.state_files or {}) do
        if not named[name] then
            stale[#stale + 1] = name
        end
    end
    self.driver.remove_state_files(directory, stale)
    self.state_files = files
end

-- Commits the boundary the epoch pair has reached. The backup machine keeps the previous boundary until the
-- caller commits the pair after this. The machine is made durable before state.json records the boundary.
function player_meta.__index:commit_epoch_state(pair, builder)
    local directory = self.epoch_directory
    local driver = self.driver
    local files = get_boundary_files(self.input_count)
    driver.write_state_file(directory, files.epoch_builder, function()
        store_forest(builder.frontier, directory, "mcycle", files.epoch_builder)
    end)
    if self.outputs_frontier then
        driver.write_state_file(directory, files.outputs_frontier, function(path)
            hash_tree.frontier_store(self.outputs_frontier, path)
        end)
    else
        files.outputs_frontier = nil
    end
    driver.write_state_file(directory, files.machine_cache, function(path)
        store_machine_cache(self.machine_cache, path)
    end)
    local root_hash = pair.machine:get_root_hash()
    pair.machine = driver.make_durable(pair.machine, pair.directory)
    store_epoch_state(self, root_hash, files, builder.pad_bundle)
end

-- Commits a uarch claim the player built. Its bundles, once opened, are stored with its forest.
function player_meta.__index:store_uarch_claim(claim)
    local directory = self.epoch_directory
    local name = get_uarch_claim_name(claim.epoch_input_offset, claim.input_period_offset)
    self.driver.write_state_file(directory, name .. ".json", function()
        store_forest(claim.tree.forest, directory, name, name .. ".json")
    end)
    store_epoch_state(self, self.final_state_hash, self.state_files)
end

-- Writes the files load_epoch_checkpoint reads next to the final machine stored in a checkpoint directory.
local function store_checkpoint_files(self, directory)
    local outputs_merkle_root = self.outputs_merkle_root_proof.tx_buffer_data
    self:check_outputs_merkle_root(outputs_merkle_root, { epoch_boundary = "end" })
    if self.outputs_frontier then
        hash_tree.frontier_store(self.outputs_frontier, directory .. "/outputs-frontier.json")
    end
    fs.write_durable_file(cartesi.tojson({
        version = 2,
        initial_state_hash = cartesi.tohex(self.dapp_contract.initial_state_hash),
        final_state_hash = cartesi.tohex(self.final_state_hash),
        outputs_merkle_root = cartesi.tohex(outputs_merkle_root),
        output_count = self.outputs_frontier and hash_tree.frontier_get_leaf_count(self.outputs_frontier),
        input_count = self.input_count,
        log2_mcycles_per_period = self.geometry.log2_mcycles_per_period,
    }, 2) .. "\n", directory .. "/epoch.json")
    fs.sync_directory(directory)
end

-- Commits the epoch seal. The mcycle forest replaces the open epoch's builder. The next epoch's checkpoint is
-- stored first, while the player still owns the final machine, so a seal resent after a crash stores it again.
-- The checkpoint directory holds a complete checkpoint or does not exist, and an existing one comes from an
-- earlier attempt at this seal.
function player_meta.__index:seal_epoch_state(pair)
    local driver = self.driver
    if self.checkpoint_directory then
        driver.store_machine(pair.machine, self.checkpoint_directory, function(directory)
            store_checkpoint_files(self, directory)
        end)
    end
    local directory = self.epoch_directory
    -- Sealing called the machine after the last boundary commit, so it is made durable again.
    pair.machine = driver.make_durable(pair.machine, pair.directory)
    driver.write_state_file(directory, MCYCLE_FOREST_FILE, function()
        store_forest(self.mcycle_forest, directory, "mcycle", MCYCLE_FOREST_FILE)
    end)
    store_epoch_state(self, self.final_state_hash, {
        outputs_frontier = self.state_files.outputs_frontier,
        machine_cache = self.state_files.machine_cache,
        mcycle_forest = MCYCLE_FOREST_FILE,
    })
    -- A sealed epoch no longer needs the backup machine
    pair:remove_backup_machine()
end

-- Stores the checkpoint epoch 0 starts from (the template machine and the frontier of the outputs it already
-- commits to) the way the seal stores the next epoch's checkpoint. The frontier is the one in
-- outputs_frontier_path, whose root must be the template's outputs Merkle root, or an empty one for a template
-- that commits to no outputs. A template that commits to outputs without a frontier gets none, so its outputs
-- Merkle root is not checked. A template whose hash is not the expected one, or whose outputs Merkle root is not
-- the frontier's, leaves no checkpoint.
local function store_first_epoch_checkpoint(
    template_directory,
    geometry,
    directory,
    expected_hash,
    outputs_frontier_path
)
    if fs.exists(directory) then
        return
    end
    local temporary_directory = directory .. ".tmp"
    remove_leftover_stored_machine(temporary_directory)
    cartesi.machine:clone_stored(template_directory, temporary_directory)
    local template_hash, outputs_merkle_root
    do
        -- The template was not produced here, so its clone rebuilds its hash tree from its contents
        local machine <close> = cartesi.machine(temporary_directory, { clear_hash_tree = true }, cartesi.SHARING_ALL)
        assert_rolling_template(machine)
        outputs_merkle_root = machine:read_memory(CMIO_TX_BUFFER_ADDRESS, WORD_SIZE)
        template_hash = machine:get_root_hash()
    end
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        template_hash == expected_hash,
        "the template machine does not have the expected hash"
    )
    local outputs_frontier
    if outputs_frontier_path then
        outputs_frontier = load_outputs_frontier(outputs_frontier_path)
        fatal_assert(
            errors.EXIT_SETUP_ERROR,
            hash_tree.frontier_get_root_hash(outputs_frontier) == outputs_merkle_root,
            "the outputs frontier does not have the template's outputs Merkle root"
        )
    else
        local empty_outputs_frontier = hash_tree.frontier(cartesi.ROLLUP_LOG2_MAX_OUTPUT_COUNT, "keccak256")
        if hash_tree.frontier_get_root_hash(empty_outputs_frontier) == outputs_merkle_root then
            outputs_frontier = empty_outputs_frontier
        end
    end
    cartesi.machine:sync_stored(temporary_directory)
    if outputs_frontier then
        hash_tree.frontier_store(outputs_frontier, temporary_directory .. "/outputs-frontier.json")
    end
    fs.write_durable_file(cartesi.tojson({
        version = 2,
        initial_state_hash = cartesi.tohex(template_hash),
        final_state_hash = cartesi.tohex(template_hash),
        outputs_merkle_root = cartesi.tohex(outputs_merkle_root),
        output_count = outputs_frontier and hash_tree.frontier_get_leaf_count(outputs_frontier),
        input_count = 0,
        log2_mcycles_per_period = geometry.log2_mcycles_per_period,
    }, 2) .. "\n", temporary_directory .. "/epoch.json")
    fs.sync_directory(temporary_directory)
    cartesi.machine:rename_stored(temporary_directory, directory)
end

-- The fixed names the layout creates in an epoch directory, next to the files is_epoch_file matches.
local EPOCH_NAMES = {
    ["machine"] = true,
    ["machine.backup"] = true,
    ["machine.tmp"] = true,
    ["pair"] = true,
    ["pair.backup"] = true,
    ["agreed"] = true,
    ["agreed.backup"] = true,
    ["entries"] = true,
    ["forests"] = true,
    ["state.json"] = true,
}

-- Removes everything the layout creates from an epoch directory. Any other name raises an error before
-- anything is removed, so a wrong directory is never cleared.
local function clear_epoch_directory(directory)
    local names = fs.list_directory(directory)
    for _, name in ipairs(names) do
        if not EPOCH_NAMES[name] and not is_epoch_file(name) then
            fatal_error(errors.EXIT_STATE_ERROR, "epoch directory holds a file its layout does not create: " .. name)
        end
    end
    for _, name in ipairs(names) do
        local path = directory .. "/" .. name
        if
            name == "machine"
            or name == "machine.backup"
            or name == "machine.tmp"
            or name == "pair"
            or name == "pair.backup"
            or name == "agreed"
            or name == "agreed.backup"
        then
            remove_leftover_stored_machine(path)
        elseif name == "entries" then
            for _, entry in ipairs(fs.list_directory(path)) do
                remove_leftover_stored_machine(path .. "/" .. entry)
            end
            fs.remove_directory(path)
        elseif name == "forests" then
            for _, forest in ipairs(fs.list_directory(path)) do
                remove_forest_directory(path .. "/" .. forest)
            end
            fs.remove_directory(path)
        else
            fs.remove_file(path)
        end
    end
end

-- Removes an epoch directory a player no longer needs, such as after its epoch's dispute.
local function remove_epoch_directory(directory)
    clear_epoch_directory(directory)
    fs.remove_directory(directory)
end

-- Removes a retired epoch's checkpoint and epoch directory. The checkpoint is renamed to
-- <checkpoint>.removed first, so a crash leaves a name that another call with the same arguments
-- completes.
local function remove_epoch_files(checkpoint_directory, epoch_directory)
    local removed_directory = checkpoint_directory .. ".removed"
    if fs.exists(checkpoint_directory) then
        cartesi.machine:rename_stored(checkpoint_directory, removed_directory)
    end
    if fs.exists(epoch_directory) then
        remove_epoch_directory(epoch_directory)
    end
    remove_leftover_stored_machine(removed_directory)
end

-- Creates the layout of an epoch directory without a state.json.
local function create_epoch_directory(directory)
    clear_epoch_directory(directory)
    for _, name in ipairs(EPOCH_SUBDIRECTORIES) do
        fs.create_directory(directory .. "/" .. name)
    end
    fs.sync_directory(directory)
end

-- The files a state.json names, keyed by the field that names them.
local function get_state_files(state)
    return {
        epoch_builder = state.epoch_builder and state.epoch_builder.frontier,
        outputs_frontier = state.outputs_frontier,
        machine_cache = state.machine_cache,
        mcycle_forest = state.mcycle_forest,
    }
end

-- Removes everything state.json does not reach.
local function remove_epoch_leftovers(directory, state, machine_cache)
    local function remove_files(subdirectory)
        for _, name in ipairs(fs.list_directory(subdirectory)) do
            if name:find(".tmp.", 1, true) then
                fs.remove_file(subdirectory .. "/" .. name)
            end
        end
    end
    for _, leftover in ipairs({ "pair", "pair.backup" }) do
        remove_leftover_stored_machine(directory .. "/" .. leftover)
    end
    local named = {}
    for _, name in pairs(get_state_files(state)) do
        named[name] = true
    end
    for _, claim in ipairs(state.uarch_claims or {}) do
        named[claim.forest] = true
    end
    for _, name in ipairs(fs.list_directory(directory)) do
        if is_epoch_file(name) and not named[name] then
            fs.remove_file(directory .. "/" .. name)
        end
    end
    local forests = { mcycle = true }
    for _, claim in ipairs(state.uarch_claims or {}) do
        forests[get_uarch_claim_name(claim.epoch_input_offset, claim.input_period_offset)] = true
    end
    for _, name in ipairs(fs.list_directory(directory .. "/forests")) do
        local path = directory .. "/forests/" .. name
        if forests[name] then
            remove_files(path)
        else
            remove_forest_directory(path)
        end
    end
    local entries = {}
    for _, entry in ipairs(machine_cache.entries) do
        entries[tostring(entry.epoch_input_offset)] = true
    end
    for _, name in ipairs(fs.list_directory(directory .. "/entries")) do
        if not entries[name] then
            remove_leftover_stored_machine(directory .. "/entries/" .. name)
        end
    end
end

-- Reopens an epoch directory at the boundary or seal its state.json records. An open epoch gets
-- its epoch pair and builder back. A sealed epoch restores and registers its mcycle and uarch
-- trees, with no epoch pair. Only the durable driver loads a state to reopen.
local function reopen_epoch_directory(self, state_text)
    local directory = self.epoch_directory
    local driver = self.driver
    local state = cartesi.fromjson(state_text, "EpochState", EPOCH_STATE_SCHEMAS)
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        state.version == EPOCH_STATE_VERSION,
        string.format(
            "epoch directory %s has state version %s, and this crisium reads only version %d",
            directory,
            tostring(state.version),
            EPOCH_STATE_VERSION
        )
    )
    -- An epoch without an outputs frontier records no initial outputs Merkle root
    local initial_outputs_merkle_root = self.previous_outputs_frontier
        and cartesi.tohex(hash_tree.frontier_get_root_hash(self.previous_outputs_frontier))
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        state.initial_outputs_merkle_root == initial_outputs_merkle_root,
        "the epoch directory continues a different output history"
    )
    local machine_directory = directory .. "/machine"
    self.machine_cache = load_machine_cache(driver, directory, directory .. "/" .. state.machine_cache)
    -- The cache's first entry is the epoch's initial machine, which it never evicts. Checking it before
    -- anything else leaves a mismatched directory untouched.
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        self.machine_cache.entries[1].root_hash == self.dapp_contract.initial_state_hash,
        "the epoch directory starts from a different machine"
    )
    local root_hash = cartesi.fromhex(state.root_hash)
    -- The epoch machine changes in place during an input, so the backup machine holds the boundary until the
    -- input's commit replaces it.
    driver.restore_stored_machine(machine_directory, root_hash)
    remove_epoch_leftovers(directory, state, self.machine_cache)
    self.state_files = get_state_files(state)
    self.input_count, self.output_count = state.input_count, state.output_count
    -- A restarted listener delivers every input again, so the player learns where each one is.
    self.pending_input_count = 0
    self.epoch_stopped = state.epoch_stopped
    if self.epoch_stopped then
        -- The stored flag does not identify the original stopping input or cause.
        self.reporter:report_anomaly({
            kind = "execution_stopped",
            detail = "the epoch reopened after its machine had stopped",
        })
    end
    if self.previous_outputs_frontier then
        self.outputs_frontier = load_outputs_frontier(directory .. "/" .. state.outputs_frontier)
        fatal_assert(
            errors.EXIT_STATE_ERROR,
            hash_tree.frontier_get_leaf_count(self.outputs_frontier)
                == hash_tree.frontier_get_leaf_count(self.previous_outputs_frontier) + self.output_count,
            "the outputs frontier does not match the output count"
        )
    end
    local forests_directory = directory .. "/forests"
    if state.epoch_builder then
        self.epoch_pair =
            new_machine_pair(driver, driver.new_stored_machine(root_hash, machine_directory), machine_directory)
        if not self.epoch_stopped then
            local outputs_merkle_root = self.epoch_pair.machine:read_memory(CMIO_TX_BUFFER_ADDRESS, WORD_SIZE)
            -- The machine is at the end of the last input it ran, or at the epoch's start before the first
            local where = self.input_count > 0 and { epoch_input_offset = self.input_count - 1 }
                or { epoch_boundary = "start" }
            self:check_outputs_merkle_root(outputs_merkle_root, where)
        end
        local builder = self:new_mcycle_computation_hash_builder()
        builder.frontier = hash_tree.frontier_forest_load(
            forests_directory .. "/mcycle",
            directory .. "/" .. state.epoch_builder.frontier
        )
        builder.pad_bundle = new_mcycle_pad_bundle(
            get_mcycle_sample_hash(self.epoch_pair.machine),
            builder.bundle_height,
            cartesi.fromhex(state.epoch_builder.pad_bundle)
        )
        builder.input_bundle_count = 0
        self.epoch_builder = builder
        return
    end
    -- A sealed epoch no longer needs the backup machine
    driver.remove_backup_machine(machine_directory)
    driver.remove_machine(self.agreed_directory)
    self.final_state_hash = root_hash
    self.outputs_merkle_root_proof = state.outputs_merkle_root_proof
    self:check_outputs_merkle_root(self.outputs_merkle_root_proof.tx_buffer_data, { epoch_boundary = "end" })
    self.mcycle_forest =
        hash_tree.frontier_forest_load(forests_directory .. "/mcycle", directory .. "/" .. state.mcycle_forest)
    local mcycle_tree = self:new_mcycle_tree()
    self.trees[mcycle_tree:get_root_hash()] = mcycle_tree
    for _, stored in ipairs(state.uarch_claims) do
        local forest = hash_tree.frontier_forest_load(
            forests_directory .. "/" .. get_uarch_claim_name(stored.epoch_input_offset, stored.input_period_offset),
            directory .. "/" .. stored.forest
        )
        local tree = self:new_uarch_tree(stored.epoch_input_offset, stored.input_period_offset, forest)
        self.uarch_claims[#self.uarch_claims + 1] = {
            epoch_input_offset = stored.epoch_input_offset,
            input_period_offset = stored.input_period_offset,
            tree = tree,
        }
        self.trees[tree:get_root_hash()] = tree
    end
end

-- A player runs its epoch through options.driver. With an epoch directory, an existing directory the durable
-- driver keeps the epoch in, the player reopens the epoch the directory holds, and with a checkpoint directory,
-- the epoch seal stores the next epoch's checkpoint there. The other options are the label, the outputs frontier
-- of the previous epochs (previous_outputs_frontier, without which the player checks no outputs Merkle root),
-- the anomaly reporter, which every player needs, and the machine cache's capacity.
local function new_player(dapp_contract, options)
    local self <close> = new_empty_player(dapp_contract, options)
    local driver = self.driver
    local epoch_directory = self.epoch_directory
    local state_text = driver.load_state(epoch_directory)
    if state_text then
        reopen_epoch_directory(self, state_text)
        return self:move()
    end
    driver.clear_state(epoch_directory, create_epoch_directory)
    local initial_state_hash = dapp_contract.initial_state_hash
    local machine_directory = get_epoch_path(epoch_directory, "machine")
    -- The epoch's first machine rebuilds its hash tree, so nothing cached in its stored machine affects the epoch.
    self.epoch_pair = new_machine_pair(
        driver,
        driver.load_machine(
            initial_state_hash,
            dapp_contract.machine_directory or cartesi.tohex(initial_state_hash),
            machine_directory
        ),
        machine_directory
    )
    self.machine_cache = new_machine_cache(
        driver,
        epoch_directory,
        options.machine_cache_capacity or DEFAULT_MACHINE_CACHE_CAPACITY,
        self.epoch_pair.machine
    )
    open_epoch(self)
    self:commit_epoch_state(self.epoch_pair, self.epoch_builder, {})
    self.epoch_pair:commit()
    return self:move()
end

-- Restore the public bootstrap inputs, leaving machine ownership to the player.
local function load_epoch_checkpoint(directory)
    local manifest = cartesi.fromjson(fs.read_file(directory .. "/epoch.json"))
    fatal_assert(errors.EXIT_STATE_ERROR, manifest.version == 2, "unsupported player checkpoint version")
    -- A checkpoint without an outputs frontier has no output count
    local frontier
    if manifest.output_count ~= nil then
        fatal_assert(
            errors.EXIT_STATE_ERROR,
            math.type(manifest.output_count) == "integer" and manifest.output_count >= 0,
            "invalid checkpoint output count"
        )
        frontier = load_outputs_frontier(directory .. "/outputs-frontier.json")
        fatal_assert(
            errors.EXIT_STATE_ERROR,
            hash_tree.frontier_get_leaf_count(frontier) == manifest.output_count,
            "checkpoint output count mismatch"
        )
    end
    return {
        initial_state_hash = cartesi.fromhex(manifest.final_state_hash),
        machine_directory = directory,
        geometry = new_geometry(manifest.log2_mcycles_per_period),
    },
        frontier,
        manifest
end

return {
    LOG2_BUNDLE_MCYCLE_COUNT = LOG2_BUNDLE_MCYCLE_COUNT,
    LOG2_BUNDLE_UARCH_CYCLE_COUNT = LOG2_BUNDLE_UARCH_CYCLE_COUNT,
    new_player = new_player,
    load_epoch_checkpoint = load_epoch_checkpoint,
    store_first_epoch_checkpoint = store_first_epoch_checkpoint,
    remove_epoch_files = remove_epoch_files,
    event_handler = event_handler,
    new_tree = new_tree,
    new_null_computation_hash_builder = new_null_computation_hash_builder,
    new_mcycle_computation_hash_builder = new_mcycle_computation_hash_builder,
    new_uarch_cycle_computation_hash_builder = new_uarch_cycle_computation_hash_builder,
    umin = umin,
    usaturating_add = usaturating_add,
    is_target_mcycle = is_target_mcycle,
    is_at_fixed_point = is_at_fixed_point,
    uarch_computation_hash_push_mcycle = uarch_computation_hash_push_mcycle,
    new_machine_cache = new_machine_cache,
    new_machine_pair = new_machine_pair,
    new_geometry = new_geometry,
    split_epoch_period_offset = split_epoch_period_offset,
    combine_epoch_period_offset = combine_epoch_period_offset,
    split_state_transition_offset = split_state_transition_offset,
    combine_input_mcycle_offset = combine_input_mcycle_offset,
    validate_state_transition_response = validate_state_transition_response,
    validate_outputs_merkle_root_response = validate_outputs_merkle_root_response,
}
