-- Dishonest players use the same driver, claims, and protocol handlers as the honest
-- player. Their private inputs, machines, or computation hashes tell a different history.
-- Each adversary is a module of its own in this directory, which returns its constructor, and this
-- module holds what several of them share. crisium's --player=adversary.NAME:ARGUMENT... calls the
-- constructor with the application contract, the player options, and the arguments as text.
local hash_tree = require("cartesi.hash-tree")
local prt = require("crisium.player")
local ephemeral_driver = require("crisium.ephemeral-driver")
local util = require("cartesi.util")

-- A strategy that tampers with machines runs on a tampering driver, which wraps another driver. Every machine it
-- hands out is wrapped with the strategy's overrides and a strategy state, and every machine it is given is
-- unwrapped before the driver it wraps sees it. A native machine never carries this private bookkeeping.
local machine_methods = {}
local machine_meta = {
    __close = function(self)
        local machine <close> = self.machine -- luacheck: ignore 211
    end,
    __index = function(self, name)
        return self.overrides[name] or machine_methods[name] or util.forward_method(self, self.machine, name)
    end,
}

local function wrap_machine(machine, overrides, state)
    return setmetatable({ machine = machine, overrides = overrides, state = state }, machine_meta)
end

local function copy_state(state)
    local copy = {}
    for name, value in pairs(state) do
        copy[name] = value
    end
    return copy
end

-- The player sends each input at its boundary, so the send tells the machine which input it runs, from which
-- mcycle, and what was sent. A new state replaces the previous input's, including what the strategy kept for
-- it. A revert keeps the state, and the next send replaces it.
local function begin_input(machine, reason, data, revert_root_hash)
    machine.state = {
        epoch_input_offset = (machine.state.epoch_input_offset or -1) + 1,
        input_mcycle_base = machine.machine:read_reg("mcycle"),
        cmio_response = { reason, data, revert_root_hash },
    }
end

function machine_methods:send_cmio_response(reason, data, revert_root_hash)
    begin_input(self, reason, data, revert_root_hash)
    return self.machine:send_cmio_response(reason, data, revert_root_hash)
end

function machine_methods:log_send_cmio_response(reason, data, revert_root_hash, ...)
    begin_input(self, reason, data, revert_root_hash)
    return self.machine:log_send_cmio_response(reason, data, revert_root_hash, ...)
end

-- The backup machine of a wrapped machine. A snapshot links the machine to the backup machine it wraps, which
-- holds the input's boundary until the commit or revert.
local backup_machine_meta = { __index = {} }
local backup_machine_methods = backup_machine_meta.__index

function backup_machine_methods:snapshot(machine)
    self.backup_machine:snapshot(machine.machine)
    machine.backup_machine = self.backup_machine
end

function backup_machine_methods:commit(machine)
    self.backup_machine:commit(machine.machine)
    machine.backup_machine = nil
end

function backup_machine_methods:revert(machine)
    self.backup_machine:revert(machine.machine)
    machine.backup_machine = nil
end

function backup_machine_methods:get_committed_entry(machine)
    local entry = self.backup_machine:get_committed_entry(machine.machine)
    entry.strategy_state = copy_state(machine.state)
    return entry
end

function backup_machine_methods:remove()
    self.backup_machine:remove()
end

function backup_machine_methods:close(machine)
    self.backup_machine:close(machine and machine.machine)
end

-- A driver with the calls of driver, the ephemeral driver, whose machines carry the overrides. A saved machine
-- keeps a copy of the strategy state beside what driver saved. The ephemeral driver stores nothing on disk,
-- which suits strategy state that lives only in memory.
local function new_tampering_driver(driver, overrides)
    local tampering_driver = setmetatable({}, { __index = driver })
    function tampering_driver.new_backup_machine(directory)
        return setmetatable({ backup_machine = driver.new_backup_machine(directory) }, backup_machine_meta)
    end
    function tampering_driver.load_machine(...)
        return wrap_machine(driver.load_machine(...), overrides, {})
    end
    function tampering_driver.save_machine(machine, ...)
        local saved = driver.save_machine(machine.machine, ...)
        saved.strategy_state = copy_state(machine.state)
        return saved
    end
    function tampering_driver.open_saved_machine(saved, ...)
        local machine, directory = driver.open_saved_machine(saved, ...)
        return wrap_machine(machine, overrides, copy_state(saved.strategy_state)), directory
    end
    return tampering_driver
end

-- Call the original builder methods with the wrapper as self, so internal
-- calls pass through its overrides too. Builder state stays on the original.
local function wrap_computation_hash(builder, overrides)
    return setmetatable({}, {
        __index = function(_, name)
            local value = overrides[name]
            if value ~= nil then
                return value
            end
            return builder[name]
        end,
        __newindex = function(_, name, value)
            builder[name] = value
        end,
    })
end

local function clone_handlers(player)
    local handlers = {}
    for name, handler in pairs(player.event_handler) do
        handlers[name] = handler
    end
    player.event_handler = handlers
end

-- A dishonest player keeps its epoch in memory on the ephemeral driver, and fewer input boundaries than the
-- honest player. The options are new_player's, any of which the caller may set, and label defaults to the
-- strategy's name. A strategy that tampers with machines gives its machine overrides, and the player runs on a
-- tampering driver over the driver in the options.
local DISHONEST_MACHINE_CACHE_CAPACITY = 8

local function new_dishonest_player(dapp_contract, options, default_label, machine_overrides)
    local player_options = {
        driver = ephemeral_driver,
        machine_cache_capacity = DISHONEST_MACHINE_CACHE_CAPACITY,
        label = default_label,
    }
    for name, value in pairs(options or {}) do
        player_options[name] = value
    end
    assert(not player_options.epoch_directory, "a dishonest player keeps no epoch directory")
    if machine_overrides then
        player_options.driver = new_tampering_driver(player_options.driver, machine_overrides)
    end
    return prt.new_player(dapp_contract, player_options)
end

-- A strategy's integer argument, which crisium passes as text
local function get_integer(value, name)
    local number = math.tointeger(tonumber(value))
    assert(number, "invalid " .. name)
    return number
end

-- A player whose outputs differ from those the guest hashed cannot match its outputs Merkle root or
-- prove its outputs. It reports neither, so its reporter passes on only the other anomalies.
local OUTPUT_ANOMALIES = { outputs_merkle_root_mismatch = true }
local output_filter_methods = {}

function output_filter_methods:report_anomaly(anomaly)
    if not OUTPUT_ANOMALIES[anomaly.kind] then
        self.reporter:report_anomaly(anomaly)
    end
end

function output_filter_methods:report_output(output)
    self.reporter:report_output(output)
end

-- A copy of new_player's options whose reporter drops the output anomalies, including those the player reports
-- while it opens its epoch
local function ignore_output_anomalies(options)
    local filtered = {}
    for name, value in pairs(options or {}) do
        filtered[name] = value
    end
    if filtered.reporter then
        filtered.reporter = setmetatable({ reporter = filtered.reporter }, { __index = output_filter_methods })
    end
    return filtered
end

-- Converts the raw hashes of one mcycle (one per uarch cycle up to the halt, then the reset) to the
-- format the native uarch collector returns for the given bundle height.
local function bundle_uarch_cycles(hashes, bundle_height)
    local count = #hashes
    if bundle_height == 0 then
        return hashes
    end
    assert(bundle_height == prt.LOG2_BUNDLE_UARCH_CYCLE_COUNT, "unsupported uarch bundle height")
    local halt = hash_tree.frontier_forest(bundle_height, "keccak256")
    hash_tree.frontier_forest_pad_back(halt, hashes[count - 1])
    local bundle = hash_tree.frontier_forest(bundle_height, "keccak256")
    hash_tree.frontier_forest_append(bundle, hashes, 1, count - 1)
    hash_tree.frontier_forest_pad_back(bundle, hashes[count - 1], (1 << bundle_height) - (count - 1))
    hash_tree.frontier_forest_push_back(bundle, hashes[count])
    return { hash_tree.frontier_forest_get_root_hash(halt), hash_tree.frontier_forest_get_root_hash(bundle) }
end

-- Runs the current instruction one uarch cycle at a time up to the halt, then resets the uarch,
-- calling after_reset before hashing the reset state. Returns the raw hashes.
local function collect_instruction_uarch_cycles(machine, after_reset)
    local hashes = {}
    repeat
        machine:run_uarch(machine:read_reg("uarch_cycle") + 1)
        hashes[#hashes + 1] = machine:get_root_hash()
    until machine:read_reg("uarch_halt") ~= 0
    machine:reset_uarch()
    if after_reset then
        after_reset(machine)
    end
    hashes[#hashes + 1] = machine:get_root_hash()
    return hashes
end

local function leave()
    return "done"
end

-- Having posted its claim, the player leaves at the next event. A player that left has no idle work,
-- so its process waits for blocks instead of asking for the next idle step.
local function leave_after_claim(player)
    clone_handlers(player)
    local commit = player.event_handler.commit_mcycle_claim
    player.event_handler.commit_mcycle_claim = function(self)
        local claim = commit(self)
        self.event_handler = setmetatable({
            idle = function()
                return false
            end,
        }, {
            __index = function()
                return leave
            end,
        })
        return claim
    end
    return player
end

return {
    new_dishonest_player = new_dishonest_player,
    wrap_computation_hash = wrap_computation_hash,
    clone_handlers = clone_handlers,
    get_integer = get_integer,
    ignore_output_anomalies = ignore_output_anomalies,
    bundle_uarch_cycles = bundle_uarch_cycles,
    collect_instruction_uarch_cycles = collect_instruction_uarch_cycles,
    leave_after_claim = leave_after_claim,
}
