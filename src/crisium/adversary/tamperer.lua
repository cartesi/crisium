-- Forges the notice right after the uarch step at the given uarch cycle of the notice instruction.
-- Finishing that instruction reaches the same state as running it on the main processor and
-- forging after it, so runs and mcycle collections forge when the instruction completes.
-- Each execution of the input has its own strategy state, which records whether it forged.
local cartesi = require("cartesi")
local evmu = require("cartesi.evmu")
local prt = require("crisium.player")
local dishonest_player = require("crisium.adversary.dishonest-player")
local umin = prt.umin
local usaturating_add = prt.usaturating_add
local is_target_mcycle = prt.is_target_mcycle
local is_at_fixed_point = prt.is_at_fixed_point
local get_integer = dishonest_player.get_integer

local NOTICE = "Notice(bytes payload)"

-- Replaces the notice the machine is emitting, and its length in htif.tohost, with a notice
-- that holds the forged answer.
local function forge_notice(machine, answer)
    local notice = evmu.encode_calldata(NOTICE, { payload = evmu.raw(answer) })
    machine:write_memory(cartesi.AR_CMIO_TX_BUFFER_START, notice)
    local tohost = machine:read_reg("htif_tohost")
    machine:write_reg("htif_tohost", (tohost & ~cartesi.HTIF_DATA_MASK) | (#notice << cartesi.HTIF_DATA_SHIFT))
end

local function new_tamperer(dapp_contract, options, epoch_input_offset, input_mcycle_offset, uarch_cycle, answer)
    epoch_input_offset = get_integer(epoch_input_offset, "tampered input")
    input_mcycle_offset = get_integer(input_mcycle_offset, "notice mcycle offset")
    uarch_cycle = get_integer(uarch_cycle, "notice uarch cycle")
    assert(answer, "missing forged answer")
    local geometry = dapp_contract.geometry
    assert((input_mcycle_offset + 1) % geometry.mcycles_per_period ~= 0, "the forged state falls on a sample")
    -- The mcycle of the notice instruction, until the notice is forged
    local function get_notice_mcycle(machine)
        local context = machine.state
        if context.epoch_input_offset ~= epoch_input_offset or context.tampered then
            return nil
        end
        if math.ult(cartesi.MCYCLE_MAX - context.input_mcycle_base, input_mcycle_offset + 1) then
            return nil
        end
        return context.input_mcycle_base + input_mcycle_offset
    end
    local function forge(machine)
        forge_notice(machine.machine, answer)
        machine.state.tampered = true
    end
    -- Forges once the main processor has completed the notice instruction
    local function forge_after_notice(machine)
        local notice_mcycle = get_notice_mcycle(machine)
        if notice_mcycle and machine:read_reg("mcycle") == notice_mcycle + 1 then
            forge(machine)
        end
    end
    -- Stops a run of the main processor where it completes the notice instruction
    local function get_stop(machine, target)
        forge_after_notice(machine)
        local notice_mcycle = get_notice_mcycle(machine)
        if notice_mcycle and math.ult(machine:read_reg("mcycle"), notice_mcycle + 1) then
            if math.ult(notice_mcycle + 1, target) then
                return notice_mcycle + 1
            end
        end
        return target
    end
    local machine_overrides = {
        run = function(machine, target)
            local stop = get_stop(machine, target)
            local break_reason = machine.machine:run(stop)
            forge_after_notice(machine)
            if stop ~= target and is_target_mcycle(break_reason) then
                return machine.machine:run(target)
            end
            return break_reason
        end,
        collect_mcycle_root_hashes = function(machine, target, ...)
            local stop = get_stop(machine, target)
            local collected = machine.machine:collect_mcycle_root_hashes(stop, ...)
            forge_after_notice(machine)
            -- The strategy stopped early to forge; the caller's target is still pending.
            if stop ~= target and is_target_mcycle(collected.break_reason) then
                collected.break_reason = cartesi.BREAK_REASON_YIELDED_SOFTLY
            end
            return collected
        end,
        collect_mcycle_bundle = function(machine, bundle_offset, log2_period, height)
            if not get_notice_mcycle(machine) then
                return machine.machine:collect_mcycle_bundle(bundle_offset, log2_period, height)
            end
            -- Run to the bundle and sample it through the strategy, which forges on the way.
            local span = 1 << (log2_period + height)
            local bundle_begin = usaturating_add(machine:read_reg("mcycle"), bundle_offset * span)
            local break_reason
            repeat
                break_reason = machine:run(bundle_begin)
            until is_target_mcycle(break_reason) or is_at_fixed_point(break_reason)
            local hashes, collected = {}, { mcycle_phase = 0 }
            repeat
                collected = machine:collect_mcycle_root_hashes(
                    usaturating_add(bundle_begin, span),
                    log2_period,
                    collected.mcycle_phase,
                    0
                )
                table.move(collected.hashes, 1, #collected.hashes, #hashes + 1, hashes)
            until is_at_fixed_point(collected.break_reason) or #hashes >= (1 << height)
            -- A fixed point repeats its state hash at every later sample.
            for i = #hashes + 1, 1 << height do
                hashes[i] = hashes[i - 1]
            end
            return hashes
        end,
        collect_uarch_cycle_root_hashes = function(machine, target, bundle_height, ...)
            local notice_mcycle = get_notice_mcycle(machine)
            local mcycle = machine:read_reg("mcycle")
            if not notice_mcycle or not math.ult(mcycle, target) or math.ult(notice_mcycle, mcycle) then
                return machine.machine:collect_uarch_cycle_root_hashes(target, bundle_height, ...)
            end
            if mcycle ~= notice_mcycle then
                local collected =
                    machine.machine:collect_uarch_cycle_root_hashes(umin(target, notice_mcycle), bundle_height, ...)
                -- The strategy stopped early to forge; the caller's target is still pending.
                if math.ult(notice_mcycle, target) and is_target_mcycle(collected.break_reason) then
                    collected.break_reason = cartesi.BREAK_REASON_YIELDED_SOFTLY
                end
                return collected
            end
            -- The uarch steps of the instruction go through run_uarch, which forges. An instruction that
            -- halts before the given uarch cycle is forged after the reset, as a main processor run does.
            local hashes = dishonest_player.bundle_uarch_cycles(
                dishonest_player.collect_instruction_uarch_cycles(machine, forge_after_notice),
                bundle_height
            )
            local break_reason = cartesi.BREAK_REASON_YIELDED_SOFTLY
            if machine:read_reg("iflags_X") ~= 0 then
                break_reason = cartesi.BREAK_REASON_YIELDED_AUTOMATICALLY
            elseif notice_mcycle + 1 == target then
                break_reason = cartesi.BREAK_REASON_REACHED_TARGET_MCYCLE
            end
            return { hashes = hashes, mcycle_hash_offsets = { 1, #hashes + 1 }, break_reason = break_reason }
        end,
        run_uarch = function(machine, uarch_cycle_end)
            local notice_mcycle = get_notice_mcycle(machine)
            if
                notice_mcycle
                and machine:read_reg("mcycle") == notice_mcycle
                and machine:read_reg("uarch_cycle") <= uarch_cycle
                and math.ult(uarch_cycle, uarch_cycle_end)
            then
                machine.machine:run_uarch(uarch_cycle + 1)
                forge(machine)
            end
            return machine.machine:run_uarch(uarch_cycle_end)
        end,
    }
    return dishonest_player.new_dishonest_player(
        dapp_contract,
        dishonest_player.ignore_output_anomalies(options),
        "tamperer",
        machine_overrides
    )
end

return new_tamperer
