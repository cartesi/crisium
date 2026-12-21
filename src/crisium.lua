-- A PRT player as its own process. From its application's address it discovers the consensus,
-- the input box, the tournament factory and its geometry. It then follows every epoch from the
-- first one it plays, which is --first-epoch or the oldest checkpoint present, whichever comes
-- later. Each epoch starts from checkpoints/epoch-N/, whose machine the epoch's seal must match. When the
-- first epoch is 0 and its checkpoint is missing, crisium stores it from --template=DIRECTORY, the stored
-- machine of the application's template, which must have the template hash the application names. A
-- listener delivers the epoch's inputs and seal, and the dispute bridge answers the epoch's
-- tournament. Its state lives in the state directory: the transaction journal, the inputs of each
-- epoch still followed in inputs/epoch-N/, and, for the honest player, one epoch directory per epoch.
-- Every player removes an epoch's inputs once the epoch is finished. The honest player keeps the files of the newest
-- --keep-epochs finished epochs (1 by default) and removes the checkpoint and epoch directory of
-- older ones.
--
-- crisium runs as a sentinel by default, or as a validator with --mode=validator. A sentinel signs
-- nothing and needs no keystore. It computes the honest claims and reports, as anomalies, what a
-- validator should have done and has not: action_overdue for a join or a move still missing past the
-- budget the tournament factory gives it, deadline_near and missed_deadline for an action whose window
-- closes within --warning-blocks=N blocks (10 by default) or has closed, and stalled_action for an
-- action without a window that has been due for that many blocks. It also reports sentry_claim_missing
-- when a registered sentry has not claimed an unsettled epoch --backlog-blocks blocks plus one response
-- budget after the seal became final. A validator plays the dispute. With --sentry, a validator whose account is
-- one of the application's registered sentries also submits the sentry claim of each epoch.
--
-- crisium --help describes every option.
local cartesi = require("cartesi")
local evmu = require("cartesi.evmu")
local fs = require("cartesi.filesystem")
local json = require("dkjson")
local socket = require("socket")
local rpc_client = require("crisium.rpc")
local eth = require("crisium.ethereum")
local prt = require("crisium.player")
local durable_driver = require("crisium.durable-driver")
local epoch = require("crisium.epoch")
local log_history = require("crisium.log-history")
local bridge = require("crisium.bridge")
local websocket = require("crisium.websocket")
local version = require("crisium.version")
local errors = require("crisium.errors")
local fatal_assert = errors.fatal_assert

local function print_help()
    print([=[
Usage:

  crisium --rpc=<url> --application=<address> --state=<directory> --checkpoints=<directory> [options]

crisium follows the epochs of a Dave application and plays their disputes. it runs as a sentinel, which
signs nothing and reports anomalies, or as a validator, which plays the disputes.

where options are:
  --help
    display this information.

  --version
    display crisium version information and exit.

  --version-json
    display crisium semantic version and exit.

  --rpc=<url>
    the node's JSON-RPC endpoint, an http:// or https:// URL. required, unless
    CRISIUM_RPC holds it. a URL that carries an API key belongs in CRISIUM_RPC, since
    every user of the host can read crisium's command line.

  --application=<address>
    the application's address, from which crisium discovers the consensus, the input box
    and the tournament factory. required.

  --state=<directory>
    the state directory, which holds the transaction journal, the inputs of each epoch
    crisium follows, and one epoch directory per epoch, from which crisium resumes. required.

  --checkpoints=<directory>
    the checkpoint directory. epoch N starts from the machine in its epoch-N, and at each
    seal crisium stores the next epoch's checkpoint there. required.

  --template=<directory>
    the stored machine of the application's template, from which crisium stores the
    checkpoint of epoch 0 when it is missing.

  --outputs-frontier=<file>
    the outputs frontier of the outputs the template already commits to, stored as JSON, as
    cartesi-machine stores it. its root must be the template's outputs Merkle root. without
    it, crisium does not check the outputs Merkle root of an application whose template
    commits to outputs. crisium reads it only when it stores the checkpoint of epoch 0.

  --dave=<directory>
    a Dave checkout whose contracts are built, with the ABIs crisium reads. by default,
    crisium reads them from the directory in CRISIUM_DAVE_PATH, which the crisium command
    sets to the installed ABIs.

  --mode=<mode>
    sentinel or validator (default: sentinel).

  --keystore=<file>
    the keystore of the validator's account, which no other process may use. a validator
    signs with exactly one of --keystore, --mnemonic and --aws.

  --password-file=<file>
    the file with the keystore's password. required with --keystore.

  --mnemonic=<file>
    the file with the mnemonic phrase the validator's account derives from.

  --mnemonic-index=<index>
    the index of the validator's account among those the mnemonic derives (default: 0).

  --aws
    sign with a key in AWS KMS, which AWS_KMS_KEY_ID names. cast reads the key id, the
    region and the credentials from the environment.

  --sentry
    while the validator's account is a registered sentry of the application, claim each
    epoch's final machine state as that sentry, unless the staged result is past its claim
    staging period. crisium reads the account's sentry id at each observation, so a
    rotation takes effect at once.

  --player=<module>[:<argument>...]
    replace a validator's honest player. the Lua module <module> returns a constructor,
    which crisium calls with the application contract, the player options, and the
    arguments as text. such a player keeps no epoch directories or checkpoints.
    the modules crisium.adversary.* are the scripted adversaries of the tests.

  --label=<name>
    the name that prefixes each anomaly (default: honest for a validator, sentinel for
    a sentinel).

  --first-epoch=<number>
    the first epoch crisium follows, unless the oldest checkpoint present is later
    (default: 0).

  --keep-epochs=<number>
    the number of finished epochs whose checkpoints and epoch directories crisium keeps
    (default: 1).

  --cleanup=no
    leave the permissionless cleanup transactions, such as accepting a staged result, to
    other players.

  --input-policy=<policy>
    the block at which crisium observes inputs: finalized, safe, or a number of blocks
    behind the tip (default: finalized).

  --dispute-policy=<policy>
    the block at which crisium observes dispute events, as in --input-policy (default: 4).

  --warning-blocks=<number>
    report deadline_near for an action whose window closes within <number> blocks,
    and stalled_action for an action without a window that has been due for that many
    blocks (default: 10).

  --backlog-blocks=<number>
    report falling_behind_inputs when crisium received an input <number> or more blocks ago and
    has not yet run it. a sentinel expects the root join and each registered sentry's claim
    within <number> blocks plus one response budget after the seal becomes final (default: 64).

  --machine-cache-capacity=<number>
    the number of machines the player keeps at input boundaries in each epoch, from the
    nearest of which it replays to a disputed input (default: 32). an epoch that crisium
    resumes keeps the capacity it started with.

  --anomaly-handler=<module>
    call the function the Lua module <module> returns with each anomaly, a table with its
    kind, label, epoch number and message, and the fields of its kind, instead of printing each
    anomaly to stderr. the function runs inside crisium's pass, so it must return quickly.

  --output-handler=<module>
    call the function the Lua module <module> returns with each output of each accepted
    input, a table with its label, epoch number, input index, offset in the input, index
    in the application's outputs tree when crisium knows it, and data. the function runs
    inside crisium's pass, which it delays. analyze each output there, unless sending it to
    another process takes less time than the analysis would.

  --health-check-address=<host>:<port>
    answer health checks over HTTP at <host>:<port>. /livez answers 200, which shows that
    crisium's loop is still turning. crisium answers between turns, and a turn may compute
    for a while, so give a probe a timeout longer than that.

  --status-socket=<file>
    connect to the Unix-domain socket at <file>, send the player's label, and send its
    status after every pass, each as one line of JSON. tests use it to wait for the players.

  --ws=<url>
    the node's WebSocket endpoint, a ws:// or wss:// URL, which pushes new block headers.
    by default, crisium reads it from CRISIUM_WS, if set, which is where a URL that carries
    an API key belongs.

  --poll-interval=<seconds>
    how often crisium reads the tip when no new block header arrives (default: 1).

  --bump-blocks=<number>
    the number of blocks after which crisium replaces a pending transaction with higher
    fees (default: 3).

  --bump-percent=<number>
    the percentage by which a replacement raises the fees (default: 15).

  --max-fee=<wei>
    the maximum fee per gas (default: 100000000000).

  --min-priority-fee=<wei>
  --max-priority-fee=<wei>
    the limits of the priority fee per gas, which is the node's suggestion kept within
    them (defaults: 1000000000 and 10000000000).

crisium finds the Lua modules of --player, --anomaly-handler and --output-handler through
LUA_PATH_5_4, or LUA_PATH when LUA_PATH_5_4 is not set. the crisium command sets
LUA_PATH_5_4.
]=])
end

local cmdline = {
    mode = "sentinel",
    warning_blocks = 10,
    backlog_blocks = 64,
    machine_cache_capacity = 32,
    keep_epochs = 1,
    first_epoch = 0,
    input_policy = "finalized",
    dispute_policy = 4,
    bump_blocks = 3,
    bump_percent = 15,
    poll_interval = 1,
    dave = os.getenv("CRISIUM_DAVE_PATH"),
    rpc = os.getenv("CRISIUM_RPC"),
    ws = os.getenv("CRISIUM_WS"),
}

-- As in cartesi-machine.lua, each entry declares a name, its handler, and an optional
-- completion hint. A trailing '=' marks an option that takes a value.
local options = {
    {
        "--help",
        function()
            print_help()
            os.exit()
        end,
    },
    {
        "--version",
        function()
            print(string.format("crisium %s", version.VERSION))
            print(string.format("cartesi machine %s", cartesi.VERSION))
            print("Copyright Cartesi and individual authors.")
            os.exit()
        end,
    },
    {
        "--version-json",
        function()
            print("{")
            print(string.format('  "version": "%s",', version.VERSION))
            print(string.format('  "version_major": %d,', version.VERSION_MAJOR))
            print(string.format('  "version_minor": %d,', version.VERSION_MINOR))
            print(string.format('  "version_patch": %d,', version.VERSION_PATCH))
            print(string.format('  "version_label": "%s"', version.VERSION_LABEL))
            print("}")
            os.exit()
        end,
    },
    {
        "--rpc=",
        function(_, _, value)
            cmdline.rpc = value
        end,
        "string",
    },
    {
        "--application=",
        function(_, _, value)
            cmdline.application = value
        end,
        "string",
    },
    {
        "--state=",
        function(_, _, value)
            cmdline.state = value
        end,
        "dir",
    },
    {
        "--checkpoints=",
        function(_, _, value)
            cmdline.checkpoints = value
        end,
        "dir",
    },
    {
        "--template=",
        function(_, _, value)
            cmdline.template = value
        end,
        "dir",
    },
    {
        "--outputs-frontier=",
        function(_, _, value)
            cmdline.outputs_frontier = value
        end,
        "file",
    },
    {
        "--dave=",
        function(_, _, value)
            cmdline.dave = value
        end,
        "dir",
    },
    {
        "--mode=",
        function(_, _, value)
            fatal_assert(
                errors.EXIT_SETUP_ERROR,
                value == "sentinel" or value == "validator",
                "invalid mode: " .. value
            )
            cmdline.mode = value
        end,
        "string",
    },
    {
        "--keystore=",
        function(_, _, value)
            cmdline.keystore = value
        end,
        "file",
    },
    {
        "--password-file=",
        function(_, _, value)
            cmdline.password_file = value
        end,
        "file",
    },
    {
        "--mnemonic=",
        function(_, _, value)
            cmdline.mnemonic = value
        end,
        "file",
    },
    {
        "--mnemonic-index=",
        function(_, _, value)
            local number = math.tointeger(tonumber(value))
            fatal_assert(errors.EXIT_SETUP_ERROR, number and number >= 0, "invalid mnemonic index")
            cmdline.mnemonic_index = number
        end,
        "number",
    },
    {
        "--aws",
        function()
            cmdline.aws = true
        end,
    },
    {
        "--sentry",
        function()
            cmdline.sentry = true
        end,
    },
    {
        "--player=",
        function(_, _, value)
            local fields = {}
            for field in (value .. ":"):gmatch("([^:]*):") do
                fields[#fields + 1] = field
            end
            cmdline.player_module = table.remove(fields, 1)
            cmdline.player_arguments = fields
        end,
        "string",
    },
    {
        "--label=",
        function(_, _, value)
            cmdline.label = value
        end,
        "string",
    },
    {
        "--warning-blocks=",
        function(_, _, value)
            local number = math.tointeger(tonumber(value))
            fatal_assert(errors.EXIT_SETUP_ERROR, number and number >= 0, "invalid number of warning blocks")
            cmdline.warning_blocks = number
        end,
        "number",
    },
    {
        "--backlog-blocks=",
        function(_, _, value)
            local number = math.tointeger(tonumber(value))
            fatal_assert(errors.EXIT_SETUP_ERROR, number and number >= 0, "invalid number of backlog blocks")
            cmdline.backlog_blocks = number
        end,
        "number",
    },
    {
        "--machine-cache-capacity=",
        function(_, _, value)
            local number = math.tointeger(tonumber(value))
            fatal_assert(errors.EXIT_SETUP_ERROR, number and number > 0, "invalid machine cache capacity")
            cmdline.machine_cache_capacity = number
        end,
        "number",
    },
    {
        "--anomaly-handler=",
        function(_, _, value)
            cmdline.anomaly_handler = value
        end,
        "string",
    },
    {
        "--output-handler=",
        function(_, _, value)
            cmdline.output_handler = value
        end,
        "string",
    },
    {
        "--keep-epochs=",
        function(_, _, value)
            local number = math.tointeger(tonumber(value))
            fatal_assert(errors.EXIT_SETUP_ERROR, number and number >= 0, "invalid number of kept epochs")
            cmdline.keep_epochs = number
        end,
        "number",
    },
    {
        "--input-policy=",
        function(_, _, value)
            cmdline.input_policy = rpc_client.policy(value)
        end,
        "string",
    },
    {
        "--dispute-policy=",
        function(_, _, value)
            cmdline.dispute_policy = rpc_client.policy(value)
        end,
        "string",
    },
    {
        "--first-epoch=",
        function(_, _, value)
            local number = math.tointeger(tonumber(value))
            fatal_assert(errors.EXIT_SETUP_ERROR, number and number >= 0, "invalid first epoch")
            cmdline.first_epoch = number
        end,
        "number",
    },
    {
        "--bump-blocks=",
        function(_, _, value)
            cmdline.bump_blocks =
                fatal_assert(errors.EXIT_SETUP_ERROR, math.tointeger(tonumber(value)), "invalid fee bump interval")
        end,
        "number",
    },
    {
        "--bump-percent=",
        function(_, _, value)
            cmdline.bump_percent =
                fatal_assert(errors.EXIT_SETUP_ERROR, math.tointeger(tonumber(value)), "invalid fee bump percent")
        end,
        "number",
    },
    {
        "--max-fee=",
        function(_, _, value)
            cmdline.max_fee = value
        end,
        "number",
    },
    {
        "--min-priority-fee=",
        function(_, _, value)
            cmdline.min_priority_fee = value
        end,
        "number",
    },
    {
        "--max-priority-fee=",
        function(_, _, value)
            cmdline.max_priority_fee = value
        end,
        "number",
    },
    {
        "--cleanup=",
        function(_, _, value)
            cmdline.cleanup = value
        end,
        "string",
    },
    {
        "--health-check-address=",
        function(_, _, value)
            local host, port = value:match("^%[?([^%[%]]+)%]?:(%d+)$")
            fatal_assert(errors.EXIT_SETUP_ERROR, host, "invalid health check address")
            cmdline.health_check_host, cmdline.health_check_port = host, tonumber(port)
        end,
        "string",
    },
    {
        "--status-socket=",
        function(_, _, value)
            cmdline.status_socket = value
        end,
        "file",
    },
    {
        "--poll-interval=",
        function(_, _, value)
            cmdline.poll_interval = fatal_assert(errors.EXIT_SETUP_ERROR, tonumber(value), "invalid poll interval")
        end,
        "number",
    },
    {
        "--ws=",
        function(_, _, value)
            cmdline.ws = value
        end,
        "string",
    },
}

local function try_named_option(option, argument)
    local name, handler, hint = option[1], option[2], option[3]
    if name:sub(-1) == "=" then
        if argument:sub(1, #name) == name then
            local value = argument:sub(#name + 1)
            fatal_assert(errors.EXIT_SETUP_ERROR, #value > 0, "missing value for option " .. name:sub(1, -2))
            handler(hint, argument, value)
            return true
        end
        return false
    end
    if argument == name then
        handler(hint, argument, nil)
        return true
    end
    return false
end

for _, argument in ipairs(arg) do
    local matched = false
    for _, option in ipairs(options) do
        matched = try_named_option(option, argument)
        if matched then
            break
        end
    end
    fatal_assert(errors.EXIT_SETUP_ERROR, matched, "unrecognized option " .. argument)
end
local validator = cmdline.mode == "validator"
local required = { "rpc", "application", "state", "checkpoints", "dave" }
if not validator then
    fatal_assert(errors.EXIT_SETUP_ERROR, cmdline.player_module == nil, "a sentinel computes only honest claims")
    fatal_assert(errors.EXIT_SETUP_ERROR, not cmdline.sentry, "a sentinel signs no sentry claim")
end
for _, name in ipairs(required) do
    fatal_assert(errors.EXIT_SETUP_ERROR, cmdline[name], "missing --" .. name:gsub("_", "-"))
end
if validator then
    local accounts = (cmdline.keystore and 1 or 0) + (cmdline.mnemonic and 1 or 0) + (cmdline.aws and 1 or 0)
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        accounts == 1,
        "a validator signs with exactly one of --keystore, --mnemonic and --aws"
    )
    fatal_assert(errors.EXIT_SETUP_ERROR, not cmdline.keystore or cmdline.password_file, "missing --password-file")
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        cmdline.keystore or not cmdline.password_file,
        "--password-file needs --keystore"
    )
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        cmdline.mnemonic or not cmdline.mnemonic_index,
        "--mnemonic-index needs --mnemonic"
    )
end
-- Only a validator signs, so only it loads the signer
local signing = validator and require("crisium.signer")
local label = cmdline.label or (validator and "honest" or "sentinel")
-- The function a module an option names returns, or nil without the option.
local function load_function(module, role)
    if not module then
        return nil
    end
    local _, loaded = fatal_assert(errors.EXIT_SETUP_ERROR, pcall(require, module))
    fatal_assert(
        errors.EXIT_SETUP_ERROR,
        type(loaded) == "function",
        "the " .. role .. " module must return a function"
    )
    return loaded
end
local anomaly_handler = load_function(cmdline.anomaly_handler, "anomaly handler")
local output_handler = load_function(cmdline.output_handler, "output handler")
local new_replacement_player = load_function(cmdline.player_module, "player")

-- With PRT_PROFILE=yes, the player times its RPC calls by method, log decoding, each player
-- handler, and its listener polls and bridge ticks. Its status carries the totals.
local profile = os.getenv("PRT_PROFILE") == "yes" and {} or nil
local gettime = socket.gettime
local function measure(name, f, ...)
    if not profile then
        return f(...)
    end
    local start = gettime()
    local results = table.pack(f(...))
    local entry = profile[name] or { seconds = 0, calls = 0 }
    entry.seconds, entry.calls = entry.seconds + gettime() - start, entry.calls + 1
    profile[name] = entry
    return table.unpack(results, 1, results.n)
end

local chain = rpc_client.new(cmdline.rpc)
local function artifact(directory, name)
    return (eth.artifact(cmdline.dave .. "/" .. directory .. "/contracts/out", name))
end
local abi = eth.abi({
    artifact("cartesi-rollups", "Application"),
    artifact("cartesi-rollups", "DaveConsensus"),
    artifact("cartesi-rollups", "InputBox"),
    artifact("prt", "Tournament"),
    artifact("prt", "MultiLevelTournamentFactory"),
})
if profile then
    local rpc, decode = chain.rpc, abi.event
    function chain.rpc(self, method, params)
        return measure("rpc " .. method, rpc, self, method, params)
    end
    function abi.event(self, log)
        return measure("decode", decode, self, log)
    end
end
local function call(address, name, types)
    return evmu.decode_abi(types, cartesi.fromhex(assert(chain:call(address, abi:calldata(name, {})))))[1]
end

-- Everything else comes from the application.
local app = cmdline.application:lower()
local consensus = call(app, "getOutputsMerkleRootValidator", "(address)"):lower()
local input_box = call(consensus, "getInputBox", "(address)"):lower()
fatal_assert(
    errors.EXIT_SETUP_ERROR,
    call(consensus, "getApplicationContract", "(address)"):lower() == app,
    "consensus serves another application"
)
local factory = call(consensus, "getTournamentFactory", "(address)"):lower()
local first_block = eth.small(call(consensus, "getDeploymentBlockNumber", "(uint256)"))
local input_box_block = eth.small(call(input_box, "getDeploymentBlockNumber", "(uint256)"))
local staging_period = eth.small(call(consensus, "getClaimStagingPeriod", "(uint256)"))
local state_transition = call(factory, "stateTransition", "(address)"):lower()
fatal_assert(
    errors.EXIT_SETUP_ERROR,
    chain:call(state_transition, evmu.encode_calldata_hex("UARCH_PRISTINE_STATE_HASH()", {}))
        == cartesi.tohex(cartesi.UARCH_PRISTINE_STATE_HASH),
    "emulator and Solidity pristine uarch hashes differ"
)
local template_hash = assert(chain:call(app, abi:calldata("getTemplateHash", {}))):lower()
local geometry = bridge.read_geometry(chain, abi, factory)
local budgets = bridge.read_budgets(chain, abi, factory)

local signer = validator
    and signing.new({
        keystore = cmdline.keystore,
        password_file = cmdline.password_file,
        mnemonic = cmdline.mnemonic,
        mnemonic_index = cmdline.mnemonic_index,
        aws = cmdline.aws,
    })
-- The role a sentry validator starts with. Each observation reads it again, so a rotation takes effect at once.
if cmdline.sentry then
    local calldata = abi:calldata("getSentryId", { signer.address })
    local sentry_id =
        eth.small(evmu.decode_abi("(uint256)", cartesi.fromhex(assert(chain:call(consensus, calldata))))[1])
    if sentry_id > 0 then
        io.stderr:write("The signer ", signer.address, " is sentry ", sentry_id, " of the consensus ", consensus, ".\n")
    else
        io.stderr:write(
            "The signer ",
            signer.address,
            " is not a sentry of the consensus ",
            consensus,
            ", so it submits no sentry claim.\n"
        )
    end
end
if not fs.exists(cmdline.state) then
    fs.create_directory(cmdline.state)
end

-- The honest player completes the epoch removals a crash interrupted. No player starts before the
-- oldest checkpoint.
local oldest_checkpoint
if fs.exists(cmdline.checkpoints) then
    for _, name in ipairs(fs.list_directory(cmdline.checkpoints)) do
        local removed = math.tointeger(tonumber(name:match("^epoch%-(%d+)%.removed$")))
        local number = math.tointeger(tonumber(name:match("^epoch%-(%d+)$")))
        if removed and not new_replacement_player then
            local suffix = "/epoch-" .. removed
            prt.remove_epoch_files(cmdline.checkpoints .. suffix, cmdline.state .. suffix)
        elseif number and (not oldest_checkpoint or number < oldest_checkpoint) then
            oldest_checkpoint = number
        end
    end
end
local first_epoch = math.max(cmdline.first_epoch, oldest_checkpoint or 0)

-- Epoch 0 starts from the application's template. crisium stores its checkpoint from the stored machine in
-- --template, which must hold the template the application names.
if first_epoch == 0 and not new_replacement_player and not fs.exists(cmdline.checkpoints .. "/epoch-0") then
    fatal_assert(errors.EXIT_SETUP_ERROR, cmdline.template, "epoch 0 has no checkpoint, so crisium needs --template")
    if not fs.exists(cmdline.checkpoints) then
        fs.create_directory(cmdline.checkpoints)
    end
    prt.store_first_epoch_checkpoint(
        cmdline.template,
        geometry,
        cmdline.checkpoints .. "/epoch-0",
        cartesi.fromhex(template_hash),
        cmdline.outputs_frontier
    )
end

-- Each epoch's listener writes the epoch's inputs to its own directory, where the player and the dispute
-- read them. Nothing reads them once the epoch is finished, so every player removes them then.
local input_root = cmdline.state .. "/inputs"
local function get_input_directory(epoch_number)
    return input_root .. "/epoch-" .. epoch_number
end

-- Any name the listener does not write raises an error before anything is removed, so a wrong directory is
-- never cleared.
local function remove_input_directory(directory)
    local names = fs.list_directory(directory)
    for _, name in ipairs(names) do
        fatal_assert(
            errors.EXIT_STATE_ERROR,
            name:match("^%d+%.bin$") or name:find(".tmp.", 1, true),
            "input directory holds a stray file: " .. name
        )
    end
    for _, name in ipairs(names) do
        fs.remove_file(directory .. "/" .. name)
    end
    fs.remove_directory(directory)
end

-- A crash between an epoch's end and the removal of its inputs leaves them behind. Epochs from the first one
-- played on are followed again, and remove theirs when they finish.
if fs.exists(input_root) then
    for _, name in ipairs(fs.list_directory(input_root)) do
        local number = math.tointeger(tonumber(name:match("^epoch%-(%d+)$")))
        fatal_assert(errors.EXIT_STATE_ERROR, number, "input root holds a stray name: " .. name)
        if number < first_epoch then
            remove_input_directory(input_root .. "/" .. name)
        end
    end
else
    fs.create_directory(input_root)
end
local transactions = validator
    and require("crisium.transactions").new({
        chain = chain,
        signer = signer,
        path = cmdline.state .. "/journal.json",
        bump_blocks = cmdline.bump_blocks,
        bump_percent = cmdline.bump_percent,
        max_fee = cmdline.max_fee,
        min_priority_fee = cmdline.min_priority_fee,
        max_priority_fee = cmdline.max_priority_fee,
    })

-- The honest player stores each epoch in its own epoch directory and reopens it after a relaunch.
-- Its epoch seal stores the next epoch's checkpoint. A player from --player gets neither directory.
local function new_player(dapp, outputs_frontier, reporter, epoch_directory, checkpoint_directory)
    local player_options = {
        label = label,
        previous_outputs_frontier = outputs_frontier,
        reporter = reporter,
        machine_cache_capacity = cmdline.machine_cache_capacity,
    }
    local player
    if new_replacement_player then
        player = new_replacement_player(dapp, player_options, table.unpack(cmdline.player_arguments))
    else
        if not fs.exists(epoch_directory) then
            fs.create_directory(epoch_directory)
        end
        player_options.driver = durable_driver
        player_options.epoch_directory = epoch_directory
        player_options.checkpoint_directory = checkpoint_directory
        player = prt.new_player(dapp, player_options)
    end
    if profile then
        local handlers = player.event_handler
        player.event_handler = setmetatable({}, {
            __index = function(_, name)
                local handler = handlers[name]
                return handler
                    and function(...)
                        return measure("player " .. name, handler, ...)
                    end
            end,
        })
    end
    return player
end

-- The consensus's seals come from a history, which pages its requests and fetches only the blocks
-- it has not seen. It does not merge its logs, so each observation checks that the previous head is
-- still canonical.
local seal_history = log_history.new(chain)

-- The consensus's seal of an epoch, or nil while it is open. A log the node marked removed resets the
-- history, and the seal is looked up again at the next call.
local function get_seal(number)
    local head, hash = chain:head()
    seal_history:observe(head, hash)
    for _, log in ipairs(seal_history:get_logs(consensus, first_block) or {}) do
        local event = abi:event(log)
        if event and event.name == "EpochSealed" and eth.small(event.epochNumber) == number then
            return event
        end
    end
end

-- One listener per epoch, opened once its checkpoint exists and the previous epoch is sealed. Each followed
-- epoch is a record of its listener and of the main loop's schedule for it.
local epochs, next_epoch = {}, first_epoch
local function open_epochs()
    while true do
        local checkpoint_directory = cmdline.checkpoints .. "/epoch-" .. next_epoch
        if not fs.exists(checkpoint_directory) then
            return
        end
        local previous_seal = next_epoch > 0 and get_seal(next_epoch - 1)
        if next_epoch > 0 and not previous_seal then
            return
        end
        local dapp, outputs_frontier, manifest = prt.load_epoch_checkpoint(checkpoint_directory)
        if next_epoch == 0 then
            fatal_assert(
                errors.EXIT_SETUP_ERROR,
                manifest.final_state_hash:lower() == template_hash,
                "epoch 0's checkpoint is not the template"
            )
        end
        -- A checkpoint has an outputs frontier only if epoch 0's has one, so the first one tells for all
        if next_epoch == first_epoch and not outputs_frontier then
            io.stderr:write(
                "crisium does not check the outputs Merkle root, because the template commits to outputs and the",
                " checkpoint of epoch 0 was stored without --outputs-frontier.\n"
            )
        end
        local input_directory = get_input_directory(next_epoch)
        if not fs.exists(input_directory) then
            fs.create_directory(input_directory)
            fs.sync_directory(input_root)
        end
        local input_begin = previous_seal and eth.small(previous_seal.inputIndexUpperBound) or 0
        -- The player reports while it opens the epoch, so the reporter comes first
        local reporter = epoch.new_reporter({
            label = label,
            epoch = next_epoch,
            input_begin = input_begin,
            anomaly_handler = anomaly_handler,
            output_handler = output_handler,
        })
        local listener = epoch.new({
            chain = chain,
            transactions = transactions,
            abi = abi,
            app = app,
            input_box = input_box,
            consensus = consensus,
            factory = factory,
            epoch = next_epoch,
            input_begin = input_begin,
            initial_hash = cartesi.tohex(dapp.initial_state_hash),
            previous_outputs_merkle_root = previous_seal and manifest.outputs_merkle_root or eth.zero,
            geometry = geometry,
            budgets = budgets,
            input_directory = input_directory,
            reporter = reporter,
            player = new_player(
                dapp,
                outputs_frontier,
                reporter,
                cmdline.state .. "/epoch-" .. next_epoch,
                cmdline.checkpoints .. "/epoch-" .. (next_epoch + 1)
            ),
            signer = signer,
            sentinel = not validator,
            sentry = cmdline.sentry,
            warning_blocks = cmdline.warning_blocks,
            backlog_blocks = cmdline.backlog_blocks,
            label = label,
            cleanup = cmdline.cleanup ~= "no",
            claim_staging_period = staging_period,
            input_policy = cmdline.input_policy,
            dispute_policy = cmdline.dispute_policy,
            first_block = first_block,
            first_input_block = epoch.get_first_input_block(
                chain,
                abi,
                input_box,
                app,
                input_box_block,
                first_block,
                previous_seal
            ),
        })
        epochs[#epochs + 1] = { listener = listener }
        next_epoch = next_epoch + 1
    end
end

-- The honest player keeps the files of the newest keep_epochs finished epochs and removes those of
-- older ones, oldest first, from the oldest checkpoint even when the first epoch it plays is later. It
-- stops at an epoch still observed, which finishes later.
local oldest_stored, newest_finished = oldest_checkpoint or first_epoch, -1
local function remove_finished_epochs(epoch_number)
    newest_finished = math.max(newest_finished, epoch_number)
    while oldest_stored <= newest_finished - cmdline.keep_epochs do
        for _, followed in ipairs(epochs) do
            if followed.listener.epoch == oldest_stored then
                return
            end
        end
        local suffix = "/epoch-" .. oldest_stored
        prt.remove_epoch_files(cmdline.checkpoints .. suffix, cmdline.state .. suffix)
        io.stderr:write("Epoch ", oldest_stored, ": files removed.\n")
        oldest_stored = oldest_stored + 1
    end
end

-- An epoch's pass over a tip: its listener checks its backlog and polls and, once the epoch is sealed, its
-- dispute bridge ticks. It returns the epoch's part of the status: how many inputs the listener has received,
-- whether the epoch is sealed, whether the pass published or must retry, the next block the bridge needs, and why
-- it stopped, if it did.
local function pass(listener, tip)
    listener:check_backlog(tip)
    local dispute = measure("poll", listener.poll, listener)
    local result = { inputs = #listener.input_paths, sealed = dispute ~= nil }
    if dispute then
        local snapshot, published, next_block = measure("tick", dispute.tick, dispute)
        -- A rejected observation leaves the bridge to try again at the same tip.
        result.retry = snapshot == nil
        result.published = published
        result.next_block = next_block
        result.terminal = dispute.terminal
    end
    return result
end

-- The connection to the test harness. Its first line names the player, so the harness knows whose statuses
-- follow, and a closed connection tells it the player exited.
local status_connection
if cmdline.status_socket then
    status_connection = assert(require("socket.unix").stream())
    assert(status_connection:connect(cmdline.status_socket))
    assert(status_connection:send(json.encode({ label = label }) .. "\n"))
end

-- The server of health checks, with --health-check-address
local health_server
if cmdline.health_check_host then
    health_server = assert(socket.bind(cmdline.health_check_host, cmdline.health_check_port))
    health_server:settimeout(0)
end

-- Each status is one line, so the harness reads them whole and in order.
local function send_status(status)
    if status_connection then
        assert(status_connection:send(json.encode(status) .. "\n"))
    end
end

-- How long crisium waits for the whole request of a health check that connected
local HEALTH_CHECK_REQUEST_TIMEOUT = 1

-- The next line of a health check's request, or nil once the client left or the request's deadline passed
local function receive_health_check_line(connection, deadline)
    connection:settimeout(math.max(0, deadline - gettime()), "t")
    return connection:receive("*l")
end

-- Answers every health check waiting, then closes its connection. /livez answers 200, and other requests 404.
-- The request must arrive whole within its timeout, so that a slow client does not hold up crisium.
local function serve_health_checks()
    while health_server do
        local connection = health_server:accept()
        if not connection then
            return
        end
        local deadline = gettime() + HEALTH_CHECK_REQUEST_TIMEOUT
        local line = receive_health_check_line(connection, deadline)
        local path = line and line:match("^GET (%S+) HTTP/1%.%d$")
        -- The headers are read and ignored
        while line and line ~= "" do
            line = receive_health_check_line(connection, deadline)
        end
        -- A request that did not arrive whole gets no answer
        if line then
            local status = path == "/livez" and "200 OK" or "404 Not Found"
            connection:send(table.concat({
                "HTTP/1.1 " .. status,
                "Content-Length: 0",
                "Connection: close",
                "",
                "",
            }, "\r\n"))
        end
        connection:close()
    end
end

-- The status once every epoch has passed the tip, or nil before then. It reports the tip, whether any
-- pass over it published or must retry, the earliest block any bridge needs, each epoch's part, and why
-- crisium stopped, if it did.
local function get_status(tip, tip_hash)
    local status = { tip = tip, tip_hash = tip_hash, epochs = {}, published = false, profile = profile }
    for _, followed in ipairs(epochs) do
        local passed = followed.passed
        if not passed or passed.tip_hash ~= tip_hash then
            return nil
        end
        local result = passed.result
        status.epochs[tostring(followed.listener.epoch)] = { inputs = result.inputs, sealed = result.sealed }
        status.retry = status.retry or result.retry
        status.published = status.published or result.published
        if result.next_block then
            status.next_block = math.min(status.next_block or result.next_block, result.next_block)
        end
        status.terminal = status.terminal or result.terminal
    end
    return status
end

-- Closes a finished epoch's listener, which closes its player, and removes its inputs and, for the honest player,
-- the files of finished epochs it no longer keeps.
local function remove_epoch(index)
    local listener = table.remove(epochs, index).listener
    io.stderr:write("Epoch ", listener.epoch, ": finished, no longer observed.\n")
    do
        local _ <close> = listener
    end
    remove_input_directory(get_input_directory(listener.epoch))
    if not new_replacement_player then
        remove_finished_epochs(listener.epoch)
    end
end

-- Each epoch works in a task, a coroutine of its own that runs either a pass or one step of idle work. A pass is
-- due whenever the tip changed since the epoch's last pass, and right away after one that published or must
-- retry. Otherwise the epoch does idle work, and once it has none it rests until its next pass. A task yields
-- whenever its player pauses in a long computation, and the epoch's next turn resumes it with the tip. A
-- suspended task is always resumed before its epoch does anything else, and only an epoch's own task calls into
-- its player, so no computation is left half done. An error in a task ends crisium. Returns "passed" when the
-- turn finished a pass, "rested" when the epoch had nothing to do, and "busy" otherwise.
local function take_turn(followed, tip, tip_hash)
    local listener = followed.listener
    local resumed
    if followed.task then
        resumed = table.pack(assert(coroutine.resume(followed.task, tip)))
    else
        local passed = followed.passed
        if not passed or passed.tip_hash ~= tip_hash or passed.result.published or passed.result.retry then
            followed.task, followed.pass = coroutine.create(pass), { tip = tip, tip_hash = tip_hash }
        elseif followed.resting then
            return "rested"
        else
            followed.task = coroutine.create(listener.idle)
        end
        resumed = table.pack(assert(coroutine.resume(followed.task, listener, tip)))
    end
    if coroutine.status(followed.task) == "suspended" then
        return "busy"
    end
    followed.task = nil
    local finished_pass = followed.pass
    if finished_pass then
        finished_pass.result = resumed[2]
        followed.passed, followed.pass, followed.resting = finished_pass, nil, false
        return "passed"
    end
    followed.resting = not resumed[2]
    return "busy"
end

-- The epochs take turns, newest first: only the newest sealed epoch has deadlines (older ones keep at most bond
-- recoveries), so its bridge takes the signer's next nonce before theirs. After each pass the status is sent
-- once every epoch has passed the same tip, and a finished epoch is removed. With no epoch open, the status of each
-- tip is sent as it is read, so a reader still sees crisium follow the chain. New epochs open whenever the tip
-- changes or a pass finishes. Health checks are answered before every round of turns. While any epoch is
-- busy, crisium reads the tip once per poll interval, or as soon as --ws pushes a header. With nothing to do, it
-- waits up to the poll interval for --ws to push a header or a health check to arrive, then reads the tip.
local heads = cmdline.ws and websocket.new_head_subscription(cmdline.ws)
local awaited = {}
awaited[#awaited + 1] = health_server
awaited[#awaited + 1] = heads
local tip, tip_hash = chain:head()
local tip_read_at, open_due = gettime(), true
while true do
    serve_health_checks()
    if open_due then
        open_epochs()
        open_due = false
        if #epochs == 0 then
            send_status(get_status(tip, tip_hash))
        end
    end
    local busy = false
    for i = #epochs, 1, -1 do
        local followed = epochs[i]
        local turn = take_turn(followed, tip, tip_hash)
        if turn == "passed" then
            local passed = followed.passed
            local status = get_status(passed.tip, passed.tip_hash)
            if status then
                send_status(status)
            end
            fatal_assert(errors.EXIT_STATE_ERROR, not passed.result.terminal, passed.result.terminal)
            local dispute = followed.listener.dispute
            if dispute and dispute.finished then
                remove_epoch(i)
            end
            open_due = true
        end
        busy = busy or turn ~= "rested"
    end
    local read_due = not busy or (heads and heads:wait(0)) or gettime() - tip_read_at >= cmdline.poll_interval
    if not busy then
        if #awaited > 0 then
            socket.select(awaited, nil, cmdline.poll_interval)
        else
            socket.sleep(cmdline.poll_interval)
        end
        -- Drain the headers that arrived, since the tip is read next anyway
        if heads then
            heads:wait(0)
        end
    end
    if read_due then
        local previous_hash = tip_hash
        tip, tip_hash = chain:head()
        tip_read_at = gettime()
        open_due = open_due or tip_hash ~= previous_hash
    end
end
