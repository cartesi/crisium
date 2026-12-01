-- Substitute an input filename as it arrives. Replay reads the forged file, while the
-- referee still verifies input inclusion against the original contract inputs.
local dishonest_player = require("adversary.dishonest-player")

local function new_forger(dapp_contract, options, epoch_input_offset, forged_path)
    epoch_input_offset = dishonest_player.get_integer(epoch_input_offset, "forged input")
    local player = dishonest_player.new_dishonest_player(dapp_contract, options, "forger")
    dishonest_player.clone_handlers(player)
    local input_added = player.event_handler.input_added
    player.event_handler.input_added = function(self, index, path)
        input_added(self, index, index == epoch_input_offset and forged_path or path)
    end
    return player
end

return new_forger
