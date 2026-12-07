-- Computes and claims honestly, then leaves, letting its defense time out. Its claim is the
-- honest claim, which others defend.
local dishonest_player = require("crisium.adversary.dishonest-player")

local function new_idle(dapp_contract, options)
    return dishonest_player.leave_after_claim(dishonest_player.new_dishonest_player(dapp_contract, options, "idle"))
end

return new_idle
