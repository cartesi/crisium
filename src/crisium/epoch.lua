-- One accumulating epoch, followed by its sealed dispute. Input and seal logs
-- share one ordered stream, so an input after the seal, or past the epoch's input limit,
-- belongs to a later player.
local cartesi = require("cartesi")
local fs = require("cartesi.filesystem")
local eth = require("crisium.ethereum")
local rpc_client = require("crisium.rpc")
local bridge = require("crisium.bridge")
local log_history = require("crisium.log-history")
local M = {}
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
    -- Logs come from the history, which fetches only the blocks it has not seen. A rejected
    -- observation resets it, so the next one fetches everything again.
    local history = self.history
    history:observe(head, hash, parent_hash)
    local logs = {}
    for _, address in ipairs({ self.input_box, self.consensus }) do
        local address_logs = history:get_logs(address, self.first_input_block, self.topics[address])
        if not history:check(address, address_logs) then
            return nil
        end
        table.move(address_logs, 1, #address_logs, #logs + 1, logs)
    end
    logs = history:merge(logs)
    if not logs then
        return nil
    end
    for i = 1, math.min(#logs, #self.applied) do
        assert(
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
                    assert(fs.read_file(path) == data, "epoch history changed, so restart from a matching checkpoint")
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
            assert(event.initialMachineStateHash == self.initial_hash, "sealed initial state differs from checkpoint")
            assert(
                event.outputsMerkleRoot == self.previous_outputs_merkle_root,
                "sealed output history differs from checkpoint"
            )
            assert(eth.small(event.inputIndexLowerBound) == self.input_begin, "sealed lower input bound mismatch")
            assert(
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
                signer = self.signer,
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
            player:report_anomaly(
                "falling_behind_inputs",
                "at epoch %d, input %d: %d inputs pending, the oldest delivered %d blocks ago",
                self.epoch,
                oldest_epoch_input_offset,
                pending_input_count,
                waited_blocks
            )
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
    local logs = history:get_logs(input_box, input_box_block, abi:topics("InputAdded", app, index))
    assert(history:check(input_box, logs), "the epoch's first input was reorganized")
    return logs[1] and eth.small(logs[1].blockNumber) or start_block
end

function M.new(args)
    assert(args.chain and args.abi and args.app and args.input_box and args.consensus)
    assert(args.player and args.label and args.initial_hash)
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
        signer = args.signer,
        sentinel = args.sentinel,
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
