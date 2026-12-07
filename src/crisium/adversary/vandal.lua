-- The vandal never executes the guest. Its machine stays at the initial yield,
-- its builder substitutes a made-up state at every position, and it disconnects
-- after posting that claim. The disconnect is its only protocol-level deviation. The made-up
-- state derives from the label, so vandals with different labels post different claims.
local cartesi = require("cartesi")
local hash_tree = require("cartesi.hash-tree")
local prt = require("crisium.player")
local dishonest_player = require("crisium.adversary.dishonest-player")
local keccak = cartesi.keccak256
local usaturating_add = prt.usaturating_add
local is_target_mcycle = prt.is_target_mcycle
local is_at_fixed_point = prt.is_at_fixed_point

-- Collect the same execution samples as the honest run, then assemble the fabricated stream.
-- Final epoch padding needs its own override because an empty epoch never runs an input.
local function new_mcycle_liar(builder, insert)
    return dishonest_player.wrap_computation_hash(builder, {
        run = function(self, machine, mcycle_end)
            local collected = { mcycle_phase = self.mcycle_phase, partial_bundle = self.partial_bundle }
            repeat
                local collection_end =
                    usaturating_add(machine:read_reg("mcycle"), self.collection_chunk_size, mcycle_end)
                collected = machine:collect_mcycle_root_hashes(
                    collection_end,
                    self.log2_period,
                    collected.mcycle_phase,
                    self.bundle_height,
                    collected.partial_bundle
                )
                local count = #collected.hashes
                if is_at_fixed_point(collected.break_reason) then
                    self.pad_bundle = collected.hashes[count]
                    count = count - 1
                end
                assert(
                    count <= self.max_bundles_per_input - self.input_bundle_count,
                    "mcycle collection exceeds the input's bundle capacity"
                )
                for i = 1, count do
                    insert(self, collected.hashes[i], 1, self.bundle_height)
                end
                self.input_bundle_count = self.input_bundle_count + count
                if is_at_fixed_point(collected.break_reason) then
                    insert(
                        self,
                        self.pad_bundle,
                        self.max_bundles_per_input - self.input_bundle_count,
                        self.bundle_height
                    )
                    self.input_bundle_count = self.max_bundles_per_input
                end
            until not is_target_mcycle(collected.break_reason) or machine:read_reg("mcycle") == mcycle_end
            self.mcycle_phase, self.partial_bundle = collected.mcycle_phase, collected.partial_bundle
            return collected.break_reason
        end,
        end_epoch = function(self)
            assert(self.input_bundle_count == 0, "mcycle computation hash input was not closed")
            insert(self, self.pad_bundle, nil, self.bundle_height)
            return self.frontier
        end,
    })
end

local function new_vandal(dapp_contract, options)
    local player =
        dishonest_player.new_dishonest_player(dapp_contract, options, "vandal", { send_cmio_response = function() end })
    local label = player.label
    local function insert(liar, _, count, height)
        local fake_hash = keccak(label)
        for _ = 1, height do
            fake_hash = keccak(fake_hash, fake_hash)
        end
        return hash_tree.frontier_forest_pad_back(liar.frontier, fake_hash, count, height)
    end
    player.epoch_builder = new_mcycle_liar(player.epoch_builder, insert)
    local new_mcycle = player.new_mcycle_computation_hash_builder
    function player:new_mcycle_computation_hash_builder()
        return new_mcycle_liar(new_mcycle(self), insert)
    end
    player.collect_mcycle_bundle = function()
        local forest = hash_tree.frontier_forest(prt.LOG2_BUNDLE_MCYCLE_COUNT, "keccak256")
        hash_tree.frontier_forest_pad_back(forest, keccak(label), 1 << prt.LOG2_BUNDLE_MCYCLE_COUNT)
        return forest
    end
    return dishonest_player.leave_after_claim(player)
end

return new_vandal
