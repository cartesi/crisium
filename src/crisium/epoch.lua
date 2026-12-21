-- One accumulating epoch, followed by its sealed dispute. Input and seal logs
-- share one ordered stream, so an input after the seal, or past the epoch's input limit,
-- belongs to a later player.
local cartesi = require("cartesi")
local fs = require("cartesi.filesystem")
local eth = require("crisium.ethereum")
local rpc_client = require("crisium.rpc")
local bridge = require("crisium.bridge")
local log_history = require("crisium.log-history")
local util = require("cartesi.util")
local errors = require("crisium.errors")
local fatal_assert = errors.fatal_assert
local M = {}

-- The player, the listener and the bridge of an epoch report their anomalies to its reporter. Each anomaly is a
-- table with its kind, a detail that describes it, and fields that depend on the kind. A player or a listener
-- gives the input by its offset in the epoch, as epoch_input_offset, and a bridge gives the tournament's address,
-- as tournament. The reporter adds the label, the epoch_number and the input's index in the application, as
-- input_index, in place of epoch_input_offset. It composes the message from them, such as
-- "at epoch 7, input 1042: <detail>", and passes the anomaly to the anomaly handler. Without an anomaly handler,
-- or when the handler raises an error, it prints the label, the kind and the message, with the handler's error,
-- and continues.
local reporter_methods = {}

local try_handle = util.protect(function(handler, value)
    handler(value)
    return true
end)

function reporter_methods:report_anomaly(anomaly)
    anomaly.label, anomaly.epoch_number = self.label, self.epoch
    local location = { "epoch " .. self.epoch }
    if anomaly.epoch_input_offset then
        anomaly.input_index, anomaly.epoch_input_offset = self.input_begin + anomaly.epoch_input_offset, nil
        location[#location + 1] = "input " .. anomaly.input_index
    end
    if anomaly.tournament then
        location[#location + 1] = "tournament " .. anomaly.tournament
    end
    anomaly.message = "at " .. table.concat(location, ", ") .. ": " .. anomaly.detail
    local message = anomaly.message
    if self.anomaly_handler then
        local handled, err = try_handle(self.anomaly_handler, anomaly)
        if handled then
            return
        end
        message = message .. " (anomaly handler failed: " .. tostring(err) .. ")"
    end
    io.stderr:write(string.format("%s: %s %s\n", self.label, anomaly.kind, message))
end

-- The player reports each output of an accepted input as a table with the input's epoch_input_offset, the
-- output's input_output_offset, its output_index in the application's outputs tree, if the player knows it, and
-- its output_data. The reporter adds the label and the epoch_number, replaces epoch_input_offset with the
-- input's input_index in the application, turns the data into hex, and passes the output to the output handler.
-- Without an output handler it does nothing. When the handler raises an error, it prints the error and
-- continues.
function reporter_methods:report_output(output)
    if not self.output_handler then
        return
    end
    output.label, output.epoch_number = self.label, self.epoch
    output.input_index, output.epoch_input_offset = self.input_begin + output.epoch_input_offset, nil
    output.output_data = cartesi.tohex(output.output_data)
    local handled, err = try_handle(self.output_handler, output)
    if not handled then
        io.stderr:write(
            string.format(
                "%s: output handler failed at epoch %d, input %d, output %d: %s\n",
                self.label,
                self.epoch,
                output.input_index,
                output.input_output_offset,
                tostring(err)
            )
        )
    end
end

-- The reporter of the epoch numbered epoch, whose first input has index input_begin in the application. Both
-- handlers are optional.
function M.new_reporter(args)
    assert(args.label and args.epoch and args.input_begin, "missing label, epoch, or input_begin")
    return setmetatable({
        label = args.label,
        epoch = args.epoch,
        input_begin = args.input_begin,
        anomaly_handler = args.anomaly_handler,
        output_handler = args.output_handler,
    }, { __index = reporter_methods })
end

local methods = {}
-- The listener owns its player, so closing the listener closes the player.
local listener_meta = { __index = methods }
function listener_meta.__close(self)
    local _ <close> = self.player
end

-- The consensus seals at most this many pending inputs per epoch.
local MAX_INPUTS_PER_EPOCH = 1 << cartesi.ROLLUP_LOG2_MAX_ADVANCE_STATES_PER_EPOCH

function methods:poll()
    if self.dispute then
        assert(self.chain:is_canonical(self.seal_block, self.seal_hash), "stable epoch seal was reorganized")
        return self.dispute
    end
    local head, hash, tip, _, parent_hash = self.chain:head(self.input_policy)
    if not head then
        return nil
    end
    -- Logs come from the history, which fetches only the blocks it has not seen. A rejected
    -- observation resets it, so the next one fetches everything again.
    local history = self.history
    history:observe(head, hash, parent_hash)
    local logs = {}
    for _, address in ipairs({ self.input_box, self.consensus }) do
        local address_logs = history:get_logs(address, self.first_input_block, self.topics[address])
        if not address_logs then
            return nil
        end
        table.move(address_logs, 1, #address_logs, #logs + 1, logs)
    end
    logs = history:merge(logs)
    if not logs then
        return nil
    end
    for i = 1, math.min(#logs, #self.applied) do
        fatal_assert(
            errors.EXIT_CHAIN_ERROR,
            self.applied[i] == log_history.key(logs[i]),
            "epoch history changed, so restart from a matching checkpoint"
        )
    end
    -- A numeric input policy moves the head back when the tip moves back. Logs applied past the head are then
    -- checked again once the head reaches them, and the observation tells nothing new. One missing at or below
    -- the head was reorganized away.
    if #logs < #self.applied then
        assert(head < self.applied_blocks[#logs + 1], "epoch log history was truncated")
        return nil
    end
    for i = #self.applied + 1, #logs do
        local log = logs[i]
        local event = self.abi:event(log)
        if event and event.name == "InputAdded" and log.address == self.input_box and event.appContract == self.app then
            local index = eth.small(event.index)
            if not self.dispute and index >= self.input_begin and index < self.input_begin + MAX_INPUTS_PER_EPOCH then
                assert(index == self.input_begin + #self.input_paths, "input stream has a gap or duplicate")
                -- Each input is written once, to a file that lasts until the epoch finishes, and the player
                -- and the proofs read it there. After a relaunch the file is already there, and it must hold
                -- what the chain holds now, or the chain's history changed under the epoch.
                local data = cartesi.fromhex(event.input)
                local epoch_input_offset = index - self.input_begin
                local path = self.input_directory .. "/" .. epoch_input_offset .. ".bin"
                if fs.exists(path) then
                    fatal_assert(
                        errors.EXIT_CHAIN_ERROR,
                        fs.read_file(path) == data,
                        "epoch history changed, so restart from a matching checkpoint"
                    )
                else
                    fs.write_durable_file(data, path)
                    fs.sync_directory(self.input_directory)
                end
                local player = self.player
                player.event_handler.input_added(player, epoch_input_offset, path)
                self.input_paths[#self.input_paths + 1] = path
                self.input_delivery_blocks[#self.input_paths] = tip
                io.stderr:write("Epoch ", self.epoch, ": processed confirmed InputAdded ", index, ".\n")
            end
        elseif
            event
            and event.name == "EpochSealed"
            and log.address == self.consensus
            and eth.small(event.epochNumber) == self.epoch
        then
            assert(not self.dispute, "epoch sealed twice")
            fatal_assert(
                errors.EXIT_CHAIN_ERROR,
                event.initialMachineStateHash == self.initial_hash,
                "sealed initial state differs from checkpoint"
            )
            fatal_assert(
                errors.EXIT_CHAIN_ERROR,
                event.outputsMerkleRoot == self.previous_outputs_merkle_root,
                "sealed output history differs from checkpoint"
            )
            fatal_assert(
                errors.EXIT_CHAIN_ERROR,
                eth.small(event.inputIndexLowerBound) == self.input_begin,
                "sealed lower input bound mismatch"
            )
            fatal_assert(
                errors.EXIT_CHAIN_ERROR,
                eth.small(event.inputIndexUpperBound) == self.input_begin + #self.input_paths,
                "sealed input count mismatch"
            )
            local player = self.player
            player.event_handler.epoch_sealed(player, #self.input_paths)
            self.seal = event
            self.seal_block, self.seal_hash = eth.small(log.blockNumber), log.blockHash
            -- A sentinel watches the dispute instead of playing it
            local new_bridge = self.sentinel and bridge.new_sentinel or bridge.new
            self.dispute = new_bridge({
                chain = self.chain,
                transactions = self.transactions,
                abi = self.abi,
                root = event.tournament,
                epoch = event.epochNumber,
                initial_hash = self.initial_hash,
                factory = self.factory,
                consensus = self.consensus,
                player = self.player,
                reporter = self.reporter,
                signer = self.signer,
                sentry = self.sentry,
                label = self.label,
                cleanup = self.cleanup,
                geometry = self.geometry,
                budgets = self.budgets,
                input_paths = self.input_paths,
                claim_staging_period = self.claim_staging_period,
                observation_policy = self.dispute_policy,
                seal_block = self.seal_block,
                seal_hash = self.seal_hash,
                -- The seal creates the root, and every later event of the dispute follows it
                first_block = self.seal_block,
                -- A settlement observed through the input policy is as irreversible as the inputs
                retirement_policy = self.input_policy,
                warning_blocks = self.warning_blocks,
                backlog_blocks = self.backlog_blocks,
            })
        end
        self.applied[i] = log_history.key(log)
        self.applied_blocks[i] = eth.small(log.blockNumber)
    end
    return self.dispute
end

-- Called at each new block, with its number. The player runs inputs in the order the listener delivered them, so
-- the oldest pending input is the first of the last ones delivered. Once it was delivered at least backlog_blocks
-- before the tip, the player is not keeping up with its inputs. It is reported once each time it starts.
function methods:check_backlog(tip)
    local player = self.player
    local pending_input_count = player:get_pending_input_count()
    local behind = false
    if pending_input_count > 0 then
        local oldest_epoch_input_offset = #self.input_paths - pending_input_count
        local waited_blocks = tip - self.input_delivery_blocks[oldest_epoch_input_offset + 1]
        behind = waited_blocks >= self.backlog_blocks
        if behind and not self.falling_behind_inputs then
            self.reporter:report_anomaly({
                kind = "falling_behind_inputs",
                detail = string.format(
                    "%d inputs pending, the oldest delivered %d blocks ago",
                    pending_input_count,
                    waited_blocks
                ),
                epoch_input_offset = oldest_epoch_input_offset,
                pending_input_count = pending_input_count,
                waited_blocks = waited_blocks,
            })
        end
    end
    self.falling_behind_inputs = behind
end

-- One step of the player's work without a deadline, and whether more remains.
function methods:idle()
    local player = self.player
    return player.event_handler.idle(player)
end

-- The block from which an epoch's listener fetches its inputs. A seal takes every input added up to its block, up
-- to the epoch's input limit, so the next epoch's inputs come from the previous seal's block on. Two kinds of epoch
-- can have inputs before that block: epoch 0, whose seal in the consensus constructor takes the inputs added
-- before the consensus existed, and an epoch after a seal that took the limit. Their first input is found by its
-- index, from the InputBox's deployment block. Epoch 0 has no previous_seal and starts at the consensus deployment
-- block, first_block.
function M.get_first_input_block(chain, abi, input_box, app, input_box_block, first_block, previous_seal)
    local index, start_block = 0, first_block
    if previous_seal then
        index, start_block = eth.small(previous_seal.inputIndexUpperBound), eth.small(previous_seal.log.blockNumber)
        if index - eth.small(previous_seal.inputIndexLowerBound) < MAX_INPUTS_PER_EPOCH then
            return start_block
        end
    end
    local history = log_history.new(chain)
    history:observe(start_block)
    local logs = assert(
        history:get_logs(input_box, input_box_block, abi:topics("InputAdded", app, index)),
        "the epoch's first input was reorganized"
    )
    return logs[1] and eth.small(logs[1].blockNumber) or start_block
end

function M.new(args)
    assert(args.chain and args.abi and args.app and args.input_box and args.consensus)
    assert(args.player and args.reporter and args.label and args.initial_hash)
    assert(args.signer or args.sentinel, "a listener that is not a sentinel needs a signer")
    assert(args.geometry, "missing factory geometry")
    assert(args.budgets, "missing factory budgets")
    assert(args.input_directory, "missing input directory")
    local input_policy = rpc_client.policy(args.input_policy or "finalized")
    local dispute_policy = rpc_client.policy(args.dispute_policy or 4)
    local backlog_blocks = args.backlog_blocks or 64
    assert(math.type(backlog_blocks) == "integer" and backlog_blocks >= 0, "invalid backlog blocks")
    return setmetatable({
        chain = args.chain,
        transactions = args.transactions,
        abi = args.abi,
        app = args.app,
        input_box = args.input_box,
        consensus = args.consensus,
        factory = args.factory,
        epoch = args.epoch,
        input_begin = args.input_begin,
        initial_hash = args.initial_hash,
        previous_outputs_merkle_root = args.previous_outputs_merkle_root,
        geometry = args.geometry,
        budgets = args.budgets,
        player = args.player,
        reporter = args.reporter,
        signer = args.signer,
        sentinel = args.sentinel,
        sentry = args.sentry,
        warning_blocks = args.warning_blocks,
        label = args.label,
        cleanup = args.cleanup,
        claim_staging_period = args.claim_staging_period,
        first_block = args.first_block,
        -- The InputBox is shared by every application, so only this application's inputs are fetched,
        -- and only from the block get_first_input_block gives
        first_input_block = args.first_input_block or args.first_block,
        topics = { [args.input_box] = args.abi:topics("InputAdded", args.app) },
        input_policy = input_policy,
        dispute_policy = dispute_policy,
        -- The epoch's input files, one per input, named by its offset in the epoch
        input_directory = args.input_directory,
        input_paths = {},
        -- The tip at which the listener delivered each input, by its offset in the epoch
        input_delivery_blocks = {},
        backlog_blocks = backlog_blocks,
        applied = {},
        applied_blocks = {},
        history = log_history.new(args.chain),
    }, listener_meta)
end

return M
