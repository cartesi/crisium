-- The durable driver runs machines loaded in this process from stored machines, sharing every change with their
-- directories. Its backup machine copies eagerly. The stored machine in <directory>.backup always holds a synced
-- copy of the last committed state, so a crash leaves it to resume from, and a snapshot only records that the
-- machine is about to diverge from it.
-- Each call takes the machine, because make_durable returns the machine to use afterwards, which its owner then
-- holds instead.

local cartesi = require("cartesi")
local fs = require("cartesi.filesystem")
local util = require("cartesi.util")
local errors = require("crisium.errors")
local fatal_assert = errors.fatal_assert

-- The stored backup machine of the machine loaded from directory.
local function get_backup_directory(directory)
    return directory .. ".backup"
end

-- Removes a stored machine that a crash or an earlier pair may have left, possibly incomplete, if there is one.
local function remove_leftover_stored_machine(directory)
    if fs.exists(directory) then
        cartesi.machine:remove_stored(directory, cartesi.REMOVE_FORCED)
    end
end

-- Removes the stored backup machine of the machine loaded from directory, if there is one.
local function remove_backup_machine(directory)
    remove_leftover_stored_machine(get_backup_directory(directory))
end

local backup_machine_meta = { __index = {} }
local backup_machine_methods = backup_machine_meta.__index

function backup_machine_methods:snapshot()
    assert(not self.snapshot_taken, "machine already has a snapshot")
    self.snapshot_taken = true
end

-- The machine is destroyed for the sync and the clone, and loaded again after.
function backup_machine_methods:commit(machine)
    machine:destroy()
    machine:sync_stored(self.directory)
    local backup_directory = get_backup_directory(self.directory)
    if fs.exists(backup_directory) then
        machine:remove_stored(backup_directory)
    end
    machine:clone_stored(self.directory, backup_directory)
    machine:sync_stored(backup_directory)
    machine:load(self.directory, nil, cartesi.SHARING_ALL)
    self.snapshot_taken = false
end

-- The backup machine stays until the next commit.
function backup_machine_methods:revert(machine)
    assert(self.snapshot_taken, "no snapshot to revert to")
    machine:destroy()
    machine:remove_stored(self.directory)
    machine:clone_stored(get_backup_directory(self.directory), self.directory)
    machine:load(self.directory, nil, cartesi.SHARING_ALL)
    self.snapshot_taken = false
end

-- The saved machine of the last committed state, for open_saved_machine. The backup machine holds it until the
-- next commit.
function backup_machine_methods:get_committed_entry()
    assert(not self.snapshot_taken, "machine diverged from its committed state")
    return { directory = get_backup_directory(self.directory) }
end

-- Removes the stored backup machine, once the machine is never reverted again.
function backup_machine_methods:remove()
    remove_backup_machine(self.directory)
end

-- Closing only releases the machine, if given, so an error leaves the disk as a crash would.
function backup_machine_methods.close(_, machine)
    if machine then
        machine:destroy()
    end
end

-- The machine is loaded from the directory. The first commit creates the stored backup machine.
local function new_backup_machine(directory)
    return setmetatable({ directory = directory }, backup_machine_meta)
end

-- Loads a stored machine into this process, sharing every change with its directory, and checks its
-- state hash. Its locks go with the process, so a player that crashes leaves no machine holding them.
-- The runtime configuration is optional.
local function new_stored_machine(state_hash, directory, runtime)
    local machine <close> = cartesi.new()
    machine:load(directory, runtime, cartesi.SHARING_ALL)
    fatal_assert(errors.EXIT_STATE_ERROR, machine:get_root_hash() == state_hash, "stored machine hash mismatch")
    return machine:move()
end

-- Owns a stored machine that clone_stored just created and removes it if closed before move().
local temporary_stored_machine_meta = { __index = {} }
function temporary_stored_machine_meta.__index:close()
    if self.directory then
        cartesi.machine:remove_stored(self.directory)
        self.directory = nil
    end
end
temporary_stored_machine_meta.__close = temporary_stored_machine_meta.__index.close

function temporary_stored_machine_meta.__index:move()
    local directory = self.directory
    self.directory = nil
    return directory
end

local function new_temporary_stored_machine(directory)
    return setmetatable({ directory = directory }, temporary_stored_machine_meta)
end

-- A loaded directory is locked, so its machine is destroyed around the clone and reloaded after.
-- Returns the clone's directory.
local function clone_loaded_directory(machine, directory, clone_directory)
    machine:destroy()
    machine:clone_stored(directory, clone_directory)
    local clone <close> = new_temporary_stored_machine(clone_directory)
    machine:sync_stored(clone_directory)
    machine:load(directory, nil, cartesi.SHARING_ALL)
    return clone:move()
end

-- Removes a machine stored in directory and its backup machine, those that exist.
local function remove_machine(directory)
    remove_leftover_stored_machine(directory)
    remove_leftover_stored_machine(get_backup_directory(directory))
end

-- Loads a running machine from a clone of the stored machine in stored_directory, made in directory, with its hash
-- tree rebuilt from its contents, and checks its root hash. The machine shares every change with directory.
local function load_machine(root_hash, stored_directory, directory)
    cartesi.machine:clone_stored(stored_directory, directory)
    return new_stored_machine(root_hash, directory, { clear_hash_tree = true })
end

-- A saved machine is a stored machine in its own directory, a copy of a machine at one moment.

-- Saves a copy of the machine loaded from machine_directory in directory, and returns the saved machine.
local function save_machine(machine, machine_directory, directory)
    clone_loaded_directory(machine, machine_directory, directory)
    return { directory = directory, root_hash = machine:get_root_hash() }
end

-- Names a machine save_machine left in directory with this root hash.
local function load_saved_machine(directory, root_hash)
    return { directory = directory, root_hash = root_hash }
end

-- Returns a machine loaded from a new clone of the saved machine, made in directory, and the clone's directory.
-- The saved machine stays.
local function open_saved_machine(saved, directory)
    remove_machine(directory)
    cartesi.machine:clone_stored(saved.directory, directory)
    local clone <close> = new_temporary_stored_machine(directory)
    local machine = new_stored_machine(saved.root_hash, directory)
    return machine, clone:move()
end

local function remove_saved_machine(saved)
    cartesi.machine:remove_stored(saved.directory)
end

-- Closing leaves the saved machine on disk, as a crash would.
local function close_saved_machine() end

-- State files live in a directory next to the state.json that names them, its only commit point. The caller
-- decides their names, their contents and the order of the steps.

-- Writes a state file with write, which takes its path and makes the file durable.
local function write_state_file(directory, name, write)
    write(directory .. "/" .. name)
end

-- Makes the changes of a machine loaded from directory durable there. Returns the machine to use afterwards,
-- which is released and must be loaded again before it runs.
local function make_durable(machine, directory)
    machine:destroy()
    machine:sync_stored(directory)
    return machine
end

-- Commits the state encode returns as text, after the files it names are durable.
local function commit_state(directory, encode)
    fs.write_durable_file(encode(), directory .. "/state.json")
    fs.sync_directory(directory)
end

local function remove_state_files(directory, names)
    for _, name in ipairs(names) do
        fs.remove_file(directory .. "/" .. name)
    end
end

-- Clears what a state never committed left in directory, with clear, which takes the directory.
local function clear_state(directory, clear)
    clear(directory)
end

-- The committed state, or nil if there is none.
local function load_state(directory)
    local path = directory .. "/state.json"
    if not fs.exists(path) then
        return nil
    end
    return fs.read_file(path)
end

-- The root hash of a stored machine, after rebuilding its hash tree from its contents into its directory.
-- A stored machine that was not synced before a power loss may hold a cached hash tree that does not match
-- its contents.
local function rebuild_stored_hash_tree(directory)
    local machine <close> = cartesi.machine(directory, { clear_hash_tree = true }, cartesi.SHARING_ALL)
    return machine:get_root_hash()
end

-- The root hash of a clone of a stored machine, after rebuilding the clone's hash tree. The source is only read.
local function rebuild_clone(from, to)
    cartesi.machine:clone_stored(from, to)
    return rebuild_stored_hash_tree(to)
end
-- Fails when the source is missing or cannot be cloned or loaded.
local try_rebuild_clone = util.protect(rebuild_clone)

-- Brings a stored machine and its backup machine to the state with root_hash, with hash trees rebuilt from
-- their contents. The backup machine holds that state, unless a crash came before a commit replaced it, when the
-- machine, synced at that state, holds it instead. Each copy is rebuilt in a clone, and a copy that holds the
-- state stays until a synced clone replaces the other, so an interruption at any point leaves one to start from.
local function restore_stored_machine(machine_directory, root_hash)
    local backup_directory = get_backup_directory(machine_directory)
    local temporary_directory = machine_directory .. ".tmp"
    remove_leftover_stored_machine(temporary_directory)
    if try_rebuild_clone(backup_directory, temporary_directory) == root_hash then
        -- The clone may have read pages of the backup machine that a killed process never synced
        cartesi.machine:sync_stored(backup_directory)
        cartesi.machine:sync_stored(temporary_directory)
        remove_leftover_stored_machine(machine_directory)
        cartesi.machine:rename_stored(temporary_directory, machine_directory)
        return
    end
    -- The backup machine stays until a synced copy of the machine replaces it
    remove_leftover_stored_machine(temporary_directory)
    fatal_assert(
        errors.EXIT_STATE_ERROR,
        rebuild_clone(machine_directory, temporary_directory) == root_hash,
        "the stored machine does not match its state"
    )
    cartesi.machine:sync_stored(temporary_directory)
    remove_leftover_stored_machine(backup_directory)
    cartesi.machine:rename_stored(temporary_directory, backup_directory)
    remove_leftover_stored_machine(machine_directory)
    cartesi.machine:clone_stored(backup_directory, machine_directory)
    cartesi.machine:sync_stored(machine_directory)
end

-- Stores a machine with the files write_files adds next to it, under <directory>.tmp, and renames it into
-- place, so directory holds a complete copy or does not exist. An existing directory is kept.
local function store_machine(machine, directory, write_files)
    if fs.exists(directory) then
        return
    end
    local temporary_directory = directory .. ".tmp"
    remove_leftover_stored_machine(temporary_directory)
    machine:store(temporary_directory)
    machine:sync_stored(temporary_directory)
    write_files(temporary_directory)
    cartesi.machine:rename_stored(temporary_directory, directory)
end

return {
    new_backup_machine = new_backup_machine,
    new_stored_machine = new_stored_machine,
    remove_leftover_stored_machine = remove_leftover_stored_machine,
    load_machine = load_machine,
    remove_machine = remove_machine,
    remove_backup_machine = remove_backup_machine,
    save_machine = save_machine,
    load_saved_machine = load_saved_machine,
    open_saved_machine = open_saved_machine,
    remove_saved_machine = remove_saved_machine,
    close_saved_machine = close_saved_machine,
    write_state_file = write_state_file,
    make_durable = make_durable,
    commit_state = commit_state,
    remove_state_files = remove_state_files,
    clear_state = clear_state,
    load_state = load_state,
    restore_stored_machine = restore_stored_machine,
    store_machine = store_machine,
}
