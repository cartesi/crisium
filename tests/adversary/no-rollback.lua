-- Keeps the state a rejected input left, as the no-rollback player of vg-dishonest.lua ignores the
-- rollback. The machine defines a rejected input as reverted, so the player rewrites each rejecting
-- yield to accept the input. A collector that reached the yield already used the reverted state,
-- so the player rebuilds those hashes from the accepted state. Rebuilding a bundle that ends a collection
-- replays the input from its boundary, a forked server the ephemeral driver's backup machine holds.
local cartesi = require("cartesi")
local hash_tree = require("cartesi.hash-tree")
local prt = require("crisium.player")
local ephemeral_driver = require("crisium.ephemeral-driver")
local dishonest_player = require("adversary.dishonest-player")
local umin = prt.umin
local is_target_mcycle = prt.is_target_mcycle

local function is_rejected(machine)
    return machine:read_reg("iflags_Y") ~= 0
        and machine:read_reg("htif_tohost_dev") == cartesi.HTIF_DEV_YIELD
        and machine:read_reg("htif_tohost_cmd") == cartesi.HTIF_YIELD_CMD_MANUAL
        and machine:read_reg("htif_tohost_reason") == cartesi.HTIF_YIELD_MANUAL_REASON_RX_REJECTED
end

-- Rewrites the reason of a manual yield to accept the input.
local function accept_input(machine)
    local tohost = machine:read_reg("htif_tohost")
    machine:write_reg(
        "htif_tohost",
        (tohost & ~cartesi.HTIF_REASON_MASK)
            | (cartesi.HTIF_YIELD_MANUAL_REASON_RX_ACCEPTED << cartesi.HTIF_REASON_SHIFT)
    )
end

local function new_no_rollback(dapp_contract, options)
    local log2_period = dapp_contract.geometry.log2_mcycles_per_period
    -- The mcycle offset of the rejecting yield instruction and the accepted state hash, by input
    local rejections = {}
    local function accept_rejection(machine)
        if not is_rejected(machine) then
            return nil
        end
        accept_input(machine.machine)
        local context = machine.state
        local rejection = rejections[context.epoch_input_offset]
        if not rejection then
            rejection = {
                mcycle_offset = machine:read_reg("mcycle") - context.input_mcycle_base - 1,
                state_hash = machine:get_root_hash(),
            }
            rejections[context.epoch_input_offset] = rejection
        end
        return rejection
    end
    -- The first leaf of a rejected input that repeats its final state
    local function get_fixed_point_leaf(rejection)
        return (rejection.mcycle_offset + 1) >> log2_period
    end
    -- Replaces the leaves of a bundle of a rejected input, from its fixed-point leaf on, with the accepted state
    -- hash
    local function accept_bundle(hashes, rejection, input_bundle_offset)
        local leaf_count = 1 << prt.LOG2_BUNDLE_MCYCLE_COUNT
        assert(#hashes == leaf_count, "unsupported mcycle bundle")
        local first = get_fixed_point_leaf(rejection) - (input_bundle_offset << prt.LOG2_BUNDLE_MCYCLE_COUNT)
        for leaf = math.max(first, 0), leaf_count - 1 do
            hashes[leaf + 1] = rejection.state_hash
        end
        return hashes
    end
    -- The bundle of the input the machine runs, collected from the input's boundary
    local function collect_accepted_bundle(machine, rejection, input_bundle_offset)
        local backup_machine = assert(machine.backup_machine, "the machine has no input boundary")
        local boundary = assert(backup_machine.forked_server, "no-rollback runs on the ephemeral driver")
        local replay <close> = ephemeral_driver.fork_server(boundary)
        replay:send_cmio_response(table.unpack(machine.state.cmio_response, 1, 3))
        local hashes = replay:collect_mcycle_bundle(input_bundle_offset, log2_period, prt.LOG2_BUNDLE_MCYCLE_COUNT)
        return accept_bundle(hashes, rejection, input_bundle_offset)
    end
    local machine_overrides = {
        collect_mcycle_bundle = function(machine, input_bundle_offset, ...)
            local hashes = machine.machine:collect_mcycle_bundle(input_bundle_offset, ...)
            local rejection = rejections[machine.state.epoch_input_offset]
            if not rejection then
                return hashes
            end
            return accept_bundle(hashes, rejection, input_bundle_offset)
        end,
        run = function(machine, target)
            local break_reason = machine.machine:run(target)
            accept_rejection(machine)
            return break_reason
        end,
        collect_mcycle_root_hashes = function(machine, target, log2_mcycle_period, mcycle_phase, height, ...)
            local collected =
                machine.machine:collect_mcycle_root_hashes(target, log2_mcycle_period, mcycle_phase, height, ...)
            local rejection = accept_rejection(machine)
            if not rejection then
                return collected
            end
            local hashes = collected.hashes
            local count = #hashes
            if height == 0 then
                hashes[count] = rejection.state_hash
                return collected
            end
            assert(height == prt.LOG2_BUNDLE_MCYCLE_COUNT, "unsupported mcycle bundle height")
            local pad = hash_tree.frontier_forest(height, "keccak256")
            hash_tree.frontier_forest_pad_back(pad, rejection.state_hash)
            hashes[count] = hash_tree.frontier_forest_get_root_hash(pad)
            if collected.final_bundle_sibling_hashes then
                local bundle_hashes =
                    collect_accepted_bundle(machine, rejection, get_fixed_point_leaf(rejection) >> height)
                local bundle = hash_tree.frontier_forest(height, "keccak256")
                hash_tree.frontier_forest_append(bundle, bundle_hashes, 1, #bundle_hashes + 1)
                hashes[count - 1] = hash_tree.frontier_forest_get_root_hash(bundle)
                collected.final_bundle_sibling_hashes =
                    hash_tree.frontier_forest_get_siblings(bundle, (1 << height) - 1, 0)
            end
            return collected
        end,
        collect_uarch_cycle_root_hashes = function(machine, target, bundle_height, revert_uarch_tail)
            local context = machine.state
            local rejection = rejections[context.epoch_input_offset]
            local yield_mcycle = rejection and context.input_mcycle_base + rejection.mcycle_offset
            local mcycle = machine:read_reg("mcycle")
            if not yield_mcycle or not math.ult(mcycle, target) or math.ult(yield_mcycle, mcycle) then
                return machine.machine:collect_uarch_cycle_root_hashes(target, bundle_height, revert_uarch_tail)
            end
            if mcycle ~= yield_mcycle then
                local collected = machine.machine:collect_uarch_cycle_root_hashes(
                    umin(target, yield_mcycle),
                    bundle_height,
                    revert_uarch_tail
                )
                -- The strategy stopped early at the yield; the caller's target is still pending.
                if math.ult(yield_mcycle, target) and is_target_mcycle(collected.break_reason) then
                    collected.break_reason = cartesi.BREAK_REASON_YIELDED_SOFTLY
                end
                return collected
            end
            -- The reset of the yield instruction reaches the accepted state, which repeats afterwards
            local hashes = dishonest_player.bundle_uarch_cycles(
                dishonest_player.collect_instruction_uarch_cycles(machine, accept_rejection),
                bundle_height
            )
            local tail = dishonest_player.bundle_uarch_cycles(
                machine.machine:collect_uarch_cycle_root_hashes(cartesi.MCYCLE_MAX, 0).hashes,
                bundle_height
            )
            local count = #hashes
            table.move(tail, 1, #tail, count + 1, hashes)
            return {
                hashes = hashes,
                mcycle_hash_offsets = { 1, count + 1, #hashes + 1 },
                break_reason = cartesi.BREAK_REASON_YIELDED_MANUALLY,
            }
        end,
    }
    return dishonest_player.ignore_output_anomalies(
        dishonest_player.new_dishonest_player(dapp_contract, options, "no-rollback", machine_overrides)
    )
end

return new_no_rollback
