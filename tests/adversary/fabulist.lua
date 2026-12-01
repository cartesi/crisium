-- Posts the honest mcycle claim, as the fabulist of vg-dishonest.lua copies the honest final state
-- hash. In each uarch tournament of that claim, it posts a uarch claim that follows the forger's
-- computation, except for its last leaf, the honest state hash the period ends at.
local cartesi = require("cartesi")
local fs = require("cartesi.filesystem")
local hash_tree = require("cartesi.hash-tree")
local prt = require("crisium.player")
local dishonest_player = require("adversary.dishonest-player")
local is_at_fixed_point = prt.is_at_fixed_point

-- Private insertion helpers for the fabricated stream. Honest builders use the forest API
-- directly. Only the affected group is split, preserving its neighbors' compressed trees.
local function lie_about_leaf(leaf, unbundle)
    local function pad_back_lie(self, value, count, height)
        local next_leaf = hash_tree.frontier_forest_get_leaf_count(self.frontier)
        count = count or (((1 << self.frontier.height) - next_leaf) >> height)
        if count == 0 or leaf < next_leaf or leaf >= next_leaf + (count << height) then
            return hash_tree.frontier_forest_pad_back(self.frontier, value, count, height)
        end
        local prefix = (leaf - next_leaf) >> height
        hash_tree.frontier_forest_pad_back(self.frontier, value, prefix, height)
        if height == self.bundle_height then
            -- The selected bundle factory reconstructs the fabricated leaves.
            -- Its replacement is authenticated by the ordinary tree.
            local forest = unbundle(self, hash_tree.frontier_forest_get_leaf_count(self.frontier), height)
            hash_tree.frontier_forest_pad_back(
                self.frontier,
                hash_tree.frontier_forest_get_root_hash(forest),
                1,
                height
            )
        else
            for i = 0, (1 << (height - self.bundle_height)) - 1 do
                pad_back_lie(
                    self,
                    hash_tree.frontier_forest_get_node_hash(value, i << self.bundle_height, self.bundle_height),
                    1,
                    self.bundle_height
                )
            end
        end
        hash_tree.frontier_forest_pad_back(self.frontier, value, count - prefix - 1, height)
    end
    return pad_back_lie
end

-- Reuse the honest run and input lifecycle, replacing only how collected groups are inserted.
local function new_uarch_liar(builder, insert)
    local log2_cycles = cartesi.ROLLUP_LOG2_MAX_UARCH_CYCLES_PER_MCYCLE
    local function push_mcycles(self, collected)
        local offsets = collected.mcycle_hash_offsets
        local available = #offsets - 1
        local remaining = self.mcycles_per_period - self.mcycle_count
        local count = available
        local at_fixed_point = is_at_fixed_point(collected.break_reason)
        if at_fixed_point then
            count = count - 1
        end
        assert(count <= remaining, "uarch collection exceeds the claim's mcycle capacity")
        for i = 1, count do
            local group = hash_tree.frontier_forest(log2_cycles, "keccak256")
            prt.uarch_computation_hash_push_mcycle(self, group, collected.hashes, offsets[i], offsets[i + 1])
            insert(self, group, 1, log2_cycles)
        end
        self.mcycle_count = self.mcycle_count + count
        if at_fixed_point and self.mcycle_count < self.mcycles_per_period then
            local pad_frontier = hash_tree.frontier_forest(log2_cycles, "keccak256")
            prt.uarch_computation_hash_push_mcycle(
                self,
                pad_frontier,
                collected.hashes,
                offsets[available],
                offsets[available + 1]
            )
            insert(self, pad_frontier, remaining - count, log2_cycles)
            self.mcycle_count = self.mcycles_per_period
        end
    end
    return dishonest_player.wrap_computation_hash(builder, {
        push_collected = push_mcycles,
    })
end

-- Replace one leaf in a collected bundle, retaining compression of repeated hashes.
-- The ordinary hash tree still authenticates this fabricated forest against its bundle root.
local function falsify_bundle(forest, height, leaf, fake_hash)
    local leaf_count = 1 << height
    if leaf < 0 or leaf >= leaf_count then
        return forest
    end
    local replacement = hash_tree.frontier_forest(height, "keccak256")
    local previous, count = nil, 0
    for i = 0, leaf_count - 1 do
        local hash = i == leaf and fake_hash or hash_tree.frontier_forest_get_node_hash(forest, i, 0)
        if hash ~= previous then
            if count > 0 then
                hash_tree.frontier_forest_pad_back(replacement, previous, count)
            end
            previous, count = hash, 0
        end
        count = count + 1
    end
    hash_tree.frontier_forest_pad_back(replacement, previous, count)
    return replacement
end

local function new_fabulist(dapp_contract, options, forged_epoch_input_offset, forged_path)
    forged_epoch_input_offset = dishonest_player.get_integer(forged_epoch_input_offset, "forged input")
    local geometry = dapp_contract.geometry
    local player = dishonest_player.new_dishonest_player(dapp_contract, options, "fabulist")
    local forging = false
    local read_input = player.read_input
    function player:read_input(epoch_input_offset)
        if forging and epoch_input_offset == forged_epoch_input_offset then
            return fs.read_file(forged_path)
        end
        return read_input(self, epoch_input_offset)
    end
    -- Calls f with the forged input in place of the posted one
    local function forge(f, ...)
        local previous = forging
        forging = true
        local results = table.pack(pcall(f, ...))
        forging = previous
        assert(results[1], results[2])
        return table.unpack(results, 2, results.n)
    end
    -- The honest state hash each disputed period ends at, by epoch period offset
    local honest_leaves = {}
    local function get_honest_leaf(epoch_input_offset, input_period_offset)
        local epoch_period_offset =
            prt.combine_epoch_period_offset(geometry.periods_per_input, epoch_input_offset, input_period_offset)
        local hash = honest_leaves[epoch_period_offset]
        if not hash then
            assert(not forging, "the honest state hash must be read before forging")
            hash = player:new_mcycle_tree():get_node_hash(player, epoch_period_offset, 0)
            honest_leaves[epoch_period_offset] = hash
        end
        return hash
    end
    local last_leaf = (1 << geometry.uarch_height) - 1
    local new_uarch = player.new_uarch_cycle_computation_hash_builder
    function player:new_uarch_cycle_computation_hash_builder(epoch_period_offset)
        local epoch_input_offset, input_period_offset =
            prt.split_epoch_period_offset(geometry.periods_per_input, epoch_period_offset)
        return new_uarch_liar(
            new_uarch(self, epoch_period_offset),
            lie_about_leaf(last_leaf, function(_, first_leaf)
                return player:collect_uarch_cycle_bundle(
                    epoch_input_offset,
                    input_period_offset,
                    first_leaf >> prt.LOG2_BUNDLE_UARCH_CYCLE_COUNT
                )
            end)
        )
    end
    local new_uarch_tree = player.new_uarch_tree
    function player:new_uarch_tree(epoch_input_offset, input_period_offset, forest)
        get_honest_leaf(epoch_input_offset, input_period_offset)
        return forge(new_uarch_tree, self, epoch_input_offset, input_period_offset, forest)
    end
    local collect_uarch_cycle_bundle = player.collect_uarch_cycle_bundle
    function player:collect_uarch_cycle_bundle(epoch_input_offset, input_period_offset, period_mcycle_offset)
        local honest_leaf = get_honest_leaf(epoch_input_offset, input_period_offset)
        local forest =
            forge(collect_uarch_cycle_bundle, self, epoch_input_offset, input_period_offset, period_mcycle_offset)
        local leaf = last_leaf - (period_mcycle_offset << prt.LOG2_BUNDLE_UARCH_CYCLE_COUNT)
        return falsify_bundle(forest, prt.LOG2_BUNDLE_UARCH_CYCLE_COUNT, leaf, honest_leaf)
    end
    return player
end

return new_fabulist
