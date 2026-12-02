-- The ephemeral driver runs machines on servers in memory, and the machines it copies on forked servers. Its
-- backup machine copies lazily. A snapshot forks the machine's server, a commit shuts the forked server down, and
-- a revert puts the forked server in the machine's place. Nothing is kept on disk, so directories are not used.
-- Each call takes the machine, because make_durable returns the machine to use afterwards, which its owner then
-- holds instead.

local util = require("cartesi.util")
local cartesi_jsonrpc = require("cartesi.jsonrpc")

-- The forked server shuts down when the object holding it is closed or collected, even on an error.
local function fork_server(machine)
    local forked_server = assert(machine:fork_server())
    forked_server:set_cleanup_call(cartesi_jsonrpc.SHUTDOWN)
    return forked_server
end

local backup_machine_meta = { __index = {} }
local backup_machine_methods = backup_machine_meta.__index

function backup_machine_methods:snapshot(machine)
    assert(not self.forked_server, "machine already has a snapshot")
    self.forked_server = fork_server(machine)
end

-- Shuts down the forked server, if there is one.
function backup_machine_methods:remove()
    if self.forked_server then
        self.forked_server:shutdown_server()
        self.forked_server = nil
    end
end

backup_machine_methods.commit = backup_machine_methods.remove

-- docs:begin revert
-- Another process may take the address once it is released, so the restored server may have to stay where it is
local try_rebind_server = util.protect(function(machine, address)
    return machine:rebind_server(address)
end)

function backup_machine_methods:revert(machine)
    local forked_server = assert(self.forked_server, "no snapshot to revert to")
    local address = machine:get_server_address()
    machine:shutdown_server()
    machine:swap(forked_server)
    self.forked_server = nil
    try_rebind_server(machine, address)
end
-- docs:end revert

-- The machine holds the last committed state while it has no snapshot, so it is the saved machine
-- open_saved_machine forks.
function backup_machine_methods:get_committed_entry(machine)
    assert(not self.forked_server, "machine diverged from its committed state")
    return { forked_server = machine }
end

-- Shuts down the machine, if given, and the forked server.
function backup_machine_methods:close(machine)
    if machine then
        machine:shutdown_server()
    end
    self:remove()
end

local function new_backup_machine()
    return setmetatable({}, backup_machine_meta)
end

-- Loads the stored machine in stored_directory into a spawned server, rebuilds its hash tree from its contents,
-- and checks its root hash. Changes stay in memory.
local function load_machine(root_hash, stored_directory)
    local machine <close> = assert(cartesi_jsonrpc.spawn_server("127.0.0.1:0"))
    machine:load(stored_directory, { clear_hash_tree = true })
    assert(machine:get_root_hash() == root_hash, "initial machine snapshot hash mismatch")
    return machine:move()
end

-- A saved machine is a forked server, a copy of a machine at one moment.
local function save_machine(machine)
    return { forked_server = fork_server(machine) }
end

-- Returns a fork of the saved machine, which stays.
local function open_saved_machine(saved)
    return fork_server(saved.forked_server)
end

local function remove_saved_machine(saved)
    saved.forked_server:shutdown_server()
end

local close_saved_machine = remove_saved_machine

-- Nothing outlives the process, so every persistence step does nothing, and there is never a state to load.
local function write_state_file() end

local function make_durable(machine)
    return machine
end

local function commit_state() end

local function remove_state_files() end

local function remove_machine() end

local function clear_state() end

local function load_state()
    return nil
end

local function store_machine() end

return {
    fork_server = fork_server,
    new_backup_machine = new_backup_machine,
    load_machine = load_machine,
    remove_machine = remove_machine,
    save_machine = save_machine,
    open_saved_machine = open_saved_machine,
    remove_saved_machine = remove_saved_machine,
    close_saved_machine = close_saved_machine,
    write_state_file = write_state_file,
    make_durable = make_durable,
    commit_state = commit_state,
    remove_state_files = remove_state_files,
    clear_state = clear_state,
    load_state = load_state,
    store_machine = store_machine,
}
