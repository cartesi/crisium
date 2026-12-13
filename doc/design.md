# Design

crisium has two parts. The player computes an epoch's honest claim with the
Cartesi Machine and answers the dispute's requests for bisection openings, uarch
claims, and transition proofs. The bridge connects the player to Dave's
contracts.

Computing the claim is the easy half. Time is chain time, so a player that
computes too long misses its window. And every response is a signed transaction,
so a player must track what it published, survive reorgs, and restart without
losing its claims. The bridge is the code that does this. It turns contract
events into calls on the player and the player's answers into transactions.

## Events as calls

The goal is a validator that is simple to write. Dave's contracts define and
enforce the dispute rules. Their events should tell a validator what to do next
without making it rebuild the dispute's state or reproduce the contracts' logic.

Each event therefore reads as a remote procedure call into the validator. It
means "once the chain reaches this block, call this contract method with this
context and the data you compute off chain." The event names the claims, the
tree node to open, and the window in which to answer. The validator computes the
missing claim data or proof, and nothing else. For example, a `MatchAdvanced`
event lets the player answer the next bisection without replaying the match's
earlier moves.

The validator keeps its own claims, the computations behind them, and the
transactions it signed. Everything else is derived again from the logs on every
observation. Each observation starts from an empty set of candidate calls and
applies the events in order. Later events replace or cancel the calls earlier
ones authorized. Restarting, or switching to another branch after a reorg, needs
no recovery procedure for the dispute, since the next observation derives
everything again.

```mermaid
flowchart LR
    A["Dave contracts"] -->|"events"| B["Bridge"]
    B -->|"computation requests"| P["Player"]
    P -->|"claims, openings, proofs"| B
    B -->|"signed transactions"| A
```

The contracts own pairing, clocks, move validity, and results. The player owns
machine execution, computation hashes, and proofs. The bridge turns events
into player requests and transactions.

| File | Responsibility |
| --- | --- |
| [crisium.lua](../src/crisium.lua) | One player process. Discover the deployment from the application and follow its epochs |
| [crisium-avert.sh](../src/crisium-avert.sh) | Relaunch a player whenever it exits |
| [epoch.lua](../src/crisium/epoch.lua) | The epoch listener. Deliver the inputs and the seal, then start the dispute bridge |
| [bridge.lua](../src/crisium/bridge.lua) | The dispute bridge. Observe the dispute, derive calls, ask the player, encode its answers in Dave's formats, and submit |
| [log-history.lua](../src/crisium/log-history.lua) | Fetch logs incrementally, in pages, and drop the ones a reorg replaced |
| [transactions.lua](../src/crisium/transactions.lua) | Journal signed transactions, reconcile nonces, and replace pending ones within fee limits |
| [ethereum.lua](../src/crisium/ethereum.lua) | Load contract artifacts, decode events, encode calls, and encode signed transactions |
| [rpc.lua](../src/crisium/rpc.lua) | JSON-RPC over a persistent HTTP connection |
| [signer.lua](../src/crisium/signer.lua) | Sign and check transactions with `cast`, for a player that publishes them |
| [command.lua](../src/crisium/command.lua) | Run external commands such as `cast` |
| [websocket.lua](../src/crisium/websocket.lua) | Subscribe to new block headers over WebSocket |
| [player.lua](../src/crisium/player.lua) | The player. Execute inputs, build claims and proofs, validate proofs natively, keep each epoch's state through a driver, and store checkpoints |
| [durable-driver.lua](../src/crisium/durable-driver.lua) | Stored machines and durable files, so the player reopens after a crash |
| [ephemeral-driver.lua](../src/crisium/ephemeral-driver.lua) | Forked machines in memory, with every persistence step a no-op |

### One process per player

Each player runs as its own process, `crisium.lua`, under `crisium-avert.sh`,
which relaunches it when it exits. Each run of the process leads its own process
group, and the supervisor ends the group with the process, so no machine server
outlives it. From the application's address alone, the process discovers the
consensus, the input box, the tournament factory and its geometry, the
deployment block, and the claim staging period. It checks the template hash and
the verifier's pristine uarch hash before playing. Its other settings are
arguments, listed at the top of `crisium.lua`. With a WebSocket endpoint, it
waits for the node to push each new block header, and still reads the tip once
per poll interval in case it missed one. Otherwise it reads the tip once per
poll interval. A player refuses to start if its account already has pending
transactions its journal does not know, since it must own every nonce of its
account.

The process follows every epoch from its first one. For each epoch, an epoch
listener delivers the inputs and the seal to a player, and then a dispute bridge
answers the epoch's tournament.

The epochs take turns in one thread. Each epoch works in a coroutine of its own,
either a pass over the tip (the listener polls, and the bridge ticks once the
epoch is sealed) or a step of the player's work without a deadline. A long
computation pauses about every five seconds, and the process gives the other
epochs their turn and reads the tip before resuming it. A paused computation is
always resumed, and nothing else calls into its player in the meantime. The
bridge runs each call to a player in a coroutine of its own, so it sees each
pause, and reports `falling_behind_dispute` once the computation has run past
the budget Dave's clocks grant it. A new block starts a pass for every epoch,
and the status is sent to `--status-socket` once every epoch has passed the same block.
Health checks are answered between turns, so one waits while a turn computes.

The honest player stores each epoch in `epoch-N` of its state directory, which
holds the epoch machine and its snapshot, the machine cache, the claim forests,
and the epoch's inputs and outputs. Its stored machines are clones that share
every unchanged block, so an epoch costs only the pages its inputs changed. They
run in the player's own process, so their locks end with it, and a relaunched
process reopens them. A player that `--player` names, such as the tests'
adversaries, keeps its epochs in memory and computes them again after a
relaunch.

## Epochs

`DaveConsensus` seals epoch zero at deployment. Its inputs for the next epoch
arrive while it awaits settlement, so each epoch's inputs are executed before
its seal arrives, and the seal only finalizes the claim.

The epoch listener reads the `InputBox` and consensus logs through the block its
input policy selects, from the previous seal's block, or the consensus
deployment block for epoch zero. A seal takes the inputs added before it up to
the epoch's input limit, so only two kinds of epoch can have inputs in earlier
blocks: epoch zero, whose seal takes the inputs added before the consensus
existed, and an epoch after a seal that took the limit. Their listener starts at
the block of the epoch's first input instead, found by its index. For each `InputAdded` of the application, it requires
consecutive global indices and calls the player's `input_added(index -
input_begin, filename)` with the exact input bytes in a file the listener
writes under `<state>/inputs/epoch-N/`, which lasts until the epoch is finished.
The player keeps only the file's path and reads it when it replays or proves the
input. The bytes include the
`InputBox` metadata, and proofs always use them, even when a dishonest player
substitutes a forged input.

On `EpochSealed`, the listener checks the initial machine hash, the preceding
outputs Merkle root, and both input bounds against what it processed. It seals the
player with `epoch_sealed(input_count)` and then starts the dispute bridge. A
relaunched process delivers every input and the seal again from the chain, and
the player ignores the ones it already applied. A changed input history aborts. Once sealed, the listener only checks
that the seal's block is still canonical. A reorg that crosses the seal requires
rebuilding the epoch, while ordinary dispute reorgs leave the player intact.

### Checkpoints

A checkpoint is the machine the next epoch starts from. Each
`checkpoints/epoch-N/` holds the stored machine, `outputs-frontier.json` (the
outputs frontier in the format of the `cartesi-machine` `outputs_frontier`
option), and `epoch.json` (the format version, the initial and final machine
hashes, the outputs Merkle root and count, the input count, and the period geometry).
The outputs frontier lets the next epoch continue the output history and check
the outputs Merkle root the machine writes. An epoch without outputs leaves it
unchanged. The template's checkpoint holds the frontier given with
`--outputs-frontier`, whose root must be the template's outputs Merkle root, or
an empty one for a template that commits to no outputs. A template that commits
to outputs without `--outputs-frontier` gets a checkpoint with neither the
frontier nor the output count. No later checkpoint has them either, so crisium
checks no outputs Merkle root, and says so when it starts.

A checkpoint is written under `<directory>.tmp` and renamed into place, so it is
either complete or absent. The honest player runs on the durable driver with the
next epoch's checkpoint directory. It stores the checkpoint at the seal, before
it commits the seal to its epoch directory, so a seal delivered again after a
crash stores it again. Starting a player from a checkpoint looks like this.

```lua
local prt = require("crisium.player")
local durable_driver = require("crisium.durable-driver")
local dapp, previous_outputs_frontier = prt.load_epoch_checkpoint(checkpoint_directory)
local player <close> = prt.new_player(dapp, {
    driver = durable_driver,
    previous_outputs_frontier = previous_outputs_frontier,
    epoch_directory = epoch_directory,
    checkpoint_directory = next_checkpoint_directory,
})
```

`prt.load_epoch_checkpoint` validates the manifest and the outputs frontier. The player
checks the machine hash and binds the frontier's root to the machine's CMIO TX
buffer. The demo checks that every accepted epoch matches the next checkpoint,
and the player tests seal an empty continuation of a checkpoint and check that
its machine and outputs Merkle root are unchanged.

## Observing the dispute

### Observation policies

Inputs and dispute events are observed at separate depths. A policy is a number
of blocks behind the tip (depth k selects block max(0, tip - k)), or the RPC tag
`safe` or `finalized`. A missing tag fails instead of falling back to the tip.
crisium defaults to `finalized` for inputs and four blocks for disputes. The
demo uses eight and four blocks, so delayed observation is exercised. Anvil's
tags do not reproduce Ethereum's consensus, which is why the demo uses depths.

The observed block authorizes calls, but the tip decides whether a call is still
in time, since a transaction is included after the tip. Confirmation delay,
computation, RPC latency, and inclusion delay must together fit the windows the
events give.

### Logs

The bridge fetches the logs of the factory, the consensus, the root tournament,
and every child tournament a `NewInnerTournament` event announces, through the
observed block. `log-history.lua` fetches incrementally. An address's first
request starts at the consensus deployment block (a child's at the block that
created it), and later observations fetch only the blocks after the last one
fetched. After a reorg it drops the logs past the newest block it knows is still
canonical and fetches again from there. Providers limit the block range or log
count of a request in different ways, so the range is fetched in pages. The
first page is the whole range. A failed request halves the page and a successful
one doubles it. A failure on a single block is raised.

Event layouts come from the compiled ABIs, and `cartesi.evmu` decodes them with
full 256-bit coordinates. The bridge sorts the logs by block and log index and
rejects duplicate positions. A removed log, two hashes for one block, or an
observed block that is no longer canonical discards the observation, and the
next one fetches everything again. The bridge also checks that the epoch seal
binds the configured root tournament to the expected initial machine hash.

All reads go over one persistent HTTP connection, replaced when the node has
closed it. A request is never sent twice, since after a failure only observing
the chain can tell whether the node acted on it.

### From events to calls

Each observation derives the candidate calls, which we call jobs, from the
events. A job holds the contract and method, the arguments the events supply,
the first block at which the call is valid, an optional expiry (the first block
at which it is not), and the computation still needed from the player.

Some jobs act on one match. They answer a request to open a node or prove a
transition, claim a timeout win, or eliminate the match. A `MatchAdvanced` event
replaces the match's jobs, and `MatchDeleted` cancels them. Other jobs act on a
tournament's result. They propagate a child's winner to its parent, eliminate a
finished child, stage a root result, or recover a bond. A `StandingChanged`
event replaces the tournament's result jobs, but each remains a separate call,
so propagating a winner leaves its bond recovery pending. Match jobs are keyed
by tournament, match, and kind (respond, timeout win, or eliminate). Result jobs
are keyed by tournament and kind (propagate, eliminate, stage, or recover).

The table follows the tournament ABI of the pinned Dave revision. H is the
emitted descriptor height. own(x) means the player holds commitment x in that
context. claimer(x) means the player holds x and the bridge's own join
established it, as the submitter of `CommitmentJoined` shows. A tournament's
joining deadline is descriptor.startInstant + descriptor.allowance. Everyone
means every bridge created with cleanup, which in the demo is only the honest
player's. A claim's root children come from
`player.trees[computation_hash]:get_child_hashes(player, 0, tree.height)`, and parent
propagation uses the parent claim's tree.

| Event | Action-set changes | Player computation | Window |
|---|---|---|---|
| TournamentCreated(R, descriptor, bondValue) | Populate R's context with the emitted descriptor and bond, pending association with EpochSealed | None | Immediate |
| InputAdded(app, index, input) | Verify and materialize the input for this application | input_added(index - lo, filename) on the open epoch player | As inputs arrive, before sealing |
| EpochSealed(e, lo, hi, initialHash, R) | Record the root tournament and epoch association, watch R, install join with the descriptor and bond from TournamentCreated | Check initialHash and the processed input bounds, epoch_sealed(hi - lo), then commit_mcycle_claim | Before R's joining deadline |
| MatchCreated(h, one, two, leftOfTwo, responderDeadline, eliminableAt) | Holder of one responds. Holder of two may win by timeout. Everyone installs elimination | Respond with reveal_bisection(one, 0, H, leftOfTwo), or seal_divergence(one, 0, leftOfTwo) for H = 1. Timeout uses the root children of two. Elimination needs no computation | Respond before responderDeadline. Timeout in [responderDeadline, eliminableAt). Eliminate from eliminableAt |
| MatchAdvanced(h, one, two, otherParent, leftNode, pos, currentHeight, responderDeadline, eliminableAt) | Replace all three match jobs. Responder r is one when H - currentHeight is even, otherwise two. Holder of r responds. Holder of the other side may win by timeout. Everyone installs elimination | reveal_bisection(r, pos, currentHeight, leftNode), or seal_divergence(r, pos, leftNode) at height 1. Timeout uses the root children of the other claim | Same as MatchCreated |
| LeafMatchSealed(h, one, two, agreeState, pos, f1, f2, d1, d2, eliminableAt) | Replace match jobs. Either holder proves. Holder of the longer clock may win by timeout. Everyone installs elimination | prove_state_transition at split(baseCycle + (pos << log2Stride)), plus the held claim's root children for winLeafMatch. Timeout uses the root children of the longer-clock claim | Prove before min(d1, d2). Timeout in [min, max), absent when equal. Eliminate from max |
| NewInnerTournament(h, C, one, two, f1, f2, descriptor, bondValue) | Cancel parent's three match jobs. Record C -> (emitter, h), populate C's context with the emitted descriptor and bond, watch C. Install initial parent.eliminateInnerTournament(C). Holders of one or two join C with its bond | commit_uarch_claim(epoch_input_offset, input_period_offset from C.baseCycle, {f1, f2}) | Join before C's joining deadline. Initial elimination from C's joining deadline |
| MatchDeleted(h, one, two, reason, winner) | Cancel match jobs and linked child tournament's propagation/elimination. Preserve its bond recovery | None | Immediate |
| StandingChanged(n, d, pc, resultAt, expiresAt), child tournament C of P | Replace C's result group. With n > 0 install no result work. With n = 0 and d nonzero, holder of pc propagates, everyone eliminates at expiry, claimer(d) recovers. With n = 0 and d zero, everyone eliminates at resultAt | Propagation uses the root children of pc for P.winInnerTournament(C, children). Elimination and recovery need no computation | Propagate in [resultAt, expiresAt). Eliminate from expiresAt, or resultAt with no candidate. Recover from resultAt |
| StandingChanged(n, d, 0, resultAt, 0), root tournament R of epoch e | Replace R's result group. With n = 0, own(d) installs the stage job only if the winner's final state satisfies MachineValidityProof. claimer(d) independently installs the recover job. Report a terminal winner without scheduling staging. Otherwise install no transaction jobs | prove_outputs_merkle_root for staging and the final-state validity check | From resultAt |
| CommitmentJoined | Complete our matching join job, including when another submitter joined the same commitment | None | Immediate |
| EpochStaged | Complete the named epoch's stage job, regardless of sender. Preserve recovery | None | Immediate |
| BondRecovered | Complete that tournament's recovery job, regardless of sender | None | Immediate |

A new child tournament schedules its own elimination at its joining deadline, in
case nobody joins. For a finished child, the bridge prefers to propagate the
winner before recovering the bond, and for a finished root, to stage the result
before recovering the bond. The calls are independent, so recovery stays
eligible if someone else stages first or the bridge's own attempt fails. A
winning claim whose final state cannot be staged (an application that reached a
terminal state) is reported, and the player stops without staging it.

After `EpochStaged`, the cleanup bridge accepts the result with
`acceptStagedTournamentResult` once the claim staging period has passed, which
seals the next epoch. `PartialBondRefund` needs no action.

The bridge selects the responder from the bisection's parity but does not
reproduce the contracts' clock discounts or child-return refills. It uses the
emitted deadlines as they are. Windows include their start and exclude their
end, and are tested at the tip plus one, never at the observed block plus one.

### Coordinates

The bridge checks that the root tournament comes from the configured factory and
that each child has an observed parent. Dave meta-cycles are 92-bit integers.
The bridge decodes them with evmu's big-integer type and passes the player only
split coordinates that fit.

```text
epoch_input_offset      = cycle >> 68
input_mcycle_offset     = (cycle >> 20) & (2^48 - 1)
input_period_offset     = input_mcycle_offset >> log2_period
state_transition_offset =
    ((input_mcycle_offset & (2^log2_period - 1)) << 20) |
    (cycle & (2^20 - 1))
```

Tree node requests pass the event's position and height unchanged. The
transition request is `prove_state_transition(epoch_input_offset,
input_period_offset, state_transition_offset)`.

### A tick

A tick is one pass of the bridge.

1. Observe the chain at the dispute policy's block, and refresh the player's
   claims. If the player computed a new claim, observe again, since computing
   can take longer than the joining window.
2. Derive the jobs from that observation, and select those due at the tip plus
   one, earliest expiry first and then by key. A job without expiry comes last,
   and the key order puts staging before recovery.
3. Reconcile the account's pending transaction (see [Transactions](#transactions)).
   A pending transaction for a job that is still due keeps its nonce, unless it has
   no window end and a due job has one, which then replaces it. One whose job is
   gone is replaced by a due job, or cancelled. A job mined but not yet observed, or
   rejected at the tip, is never preferred over one that can be submitted.
4. Ask the player for the selected job's missing data. Computation takes time,
   so observe again and derive the jobs again, and keep the result only if the
   same job is still due with the same claim. Otherwise end the tick, and keep the
   result for a later one.
5. Simulate the exact call against the current state, recheck that the
   observed block is canonical and the window is open, and publish at most one
   transaction.

Each refresh rebuilds tournament bindings from the observation, parents before
children, while retaining cached computations. A claim stays bound while the
observed joining window is open, and afterward only if anyone joined its
commitment. An absent join is reported once per tournament when the observed
head includes the last eligible join block. The live tip still controls whether
a new transaction can enter the window, so delayed observations neither allow
late joins nor prematurely report missing ones.

Nothing executes while historical events are processed, so a skipped head never
triggers an expired job. Completion events from any participant complete the
matching jobs before selection. A job whose simulation reverts is skipped until
the tip changes, so one reverting call cannot block the others.

## Proofs

The bridge calls the player's handlers for claims, node openings, divergence
seals, transition proofs, and outputs Merkle root proofs, and converts their
results into the arguments of Dave's contracts. `CartesiStateTransition` interprets a
leaf coordinate as one transition, with `agreeState` as its predecessor, and the
witness carries the player's logs in the order the verifier consumes them.

| Position | Witness segments, in order |
|---|---|
| Input-window opening, cycle modulo 2^68 = 0 | Eight-byte big-endian input length, the exact input bytes, the CMIO access log when an input exists, then the uarch-step access log |
| Closing transition of a uarch span, cycle modulo 2^20 = 2^20 - 1 | Uarch-step access log, then uarch-reset access log |
| Every other position | Uarch-step access log |

An absent input is encoded as length zero without a CMIO log, and the uarch step
still executes. An existing empty input also has length zero but carries its
CMIO log, and so does delivery to a terminal machine, as a no-op. For each
access, the witness holds the raw read value of an eight-byte word, the 32-byte
raw value and the read hash of a larger read, or the read hash of a larger
write, followed by the access's sibling hashes. Eight-byte accesses serialize
their whole authenticated 32-byte leaf. Accesses and logs are concatenated
without padding, and the whole witness is `winLeafMatch`'s bytes argument. The
verifier rejects trailing and truncated data, and input bytes supplied for an
absent input.

Every transition proof also runs through the native verifier, the player's
`validate_state_transition_response`, against the emitted agreed state and the
`InputBox` bytes, and the bridge requires the
result to agree with an `eth_call` pinned to the observed block. An invalid
witness is remembered for that event and never broadcast. A later revert against
the current state can instead mean someone else already answered, so it is not
treated as a disagreement.

## Transactions

Each player signs with one exclusive account and keeps at most one pending
transaction. Before each publication, `transactions.lua` stores the player's
`journal.json`. It holds every signed candidate of each nonce a reorg could
still reopen (its hash, nonce, fee fields, job, window end, and observation).
The journal is written to a temporary file, synced, renamed into place, and its
directory synced, and only then are the raw bytes published with
`eth_sendRawTransaction`.
A crash therefore never leaves a broadcast transaction unrecorded, and a
relaunched player reuses the recorded nonce instead of allocating another. A
nonce leaves the journal once one of its candidates has a receipt at or below
both the finalized block and the observed block. The journal belongs to the
player's signer and records its nonces in order from the oldest it has not
forgotten, so the highest nonce ever published is never lowered.

Nonce reconciliation reads the current state, not the delayed observation. A
tracked nonce below the account nonce was consumed. A tracked nonce equal to it
is still pending. A tracked nonce above it means a reorg orphaned mined
transactions. Every nonce from the account nonce to the highest one published
may still carry a candidate the network keeps queued, so each must be consumed
or replaced again. A consumed nonce completes nothing by itself. Only events
complete jobs, and a receipt only suppresses republishing while its event is
still behind the observation depth (an orphaned receipt stops suppressing).

The initial fee cap is twice the base fee plus the suggested tip, with a 1 gwei
floor for the tip. A transaction still pending after `PRT_FEE_BUMP_BLOCKS` is
replaced at the same nonce, with both fee fields raised by at least
`PRT_FEE_BUMP_PERCENT`, within the fee ceilings. A player at a ceiling reports
it as an anomaly, keeps the nonce, and resumes if fees fall. A player whose
balance cannot cover a transaction's value plus its gas limit at the fee cap
reports that too, and signs and stores nothing until the funds arrive. Before
preflight, a balance below the value reports that value as the minimum needed;
after gas estimation, the required amount includes gas. A candidate the node no
longer holds (lost to a crash before publication or a dropped mempool) sets no
replacement floor, so the next action at its nonce is signed at current fees. A
candidate survives an underpriced or ambiguous publication response, and a
later attempt raises the fees at the same nonce. A pending transaction whose job
became obsolete is replaced at once by a due job, or by a zero-value transfer to
itself that cancels it. A replacement is only a higher bid for the nonce, and
the original may still be included.

Before signing, the bridge simulates the exact call, signer, and bond, and
estimates gas. It signs twice the estimate, since creating a match (the branch a
join or a win can switch to before inclusion) costs less than the action that
creates it. A job whose previous transaction ran out of gas signs twice that
limit. The limit stops at the block gas limit, and an estimate above it aborts.
A call that reverts is dropped for that tip, so dishonest moves fail here
without broadcasting. The bridge encodes each transaction itself (a type-2
transaction with an explicit chain id, nonce, gas, value, and both fee fields),
and `cast wallet sign` signs only its 32-byte digest with the keystore and
password file, since a leaf proof's calldata can exceed the size of a command
argument. `cast` then decodes the signed transaction from stdin, and the bridge
checks the signer and every field before publishing. Diagnostics never print
signer paths, credentials, or endpoints.

Every join carries the creation event's bond. A player must budget for the root
bond, the bond of the child tournament it is in, gas, and further joins before
earlier recoveries pay out. Recovery pays the claimer whose join established the
winning claim, which is the bridge's signer only when its own join did. A
payment can fail without reverting, so recovery completes only on
`BondRecovered`.

Contracts validate every call, so most stale calls revert. A stale root join
does not. `joinTournament` checks the bond, the commitment's final leaf, and the
deadline, but not that the commitment covers the epoch's current inputs. A join
broadcast before a reorg changed those inputs can therefore post a claim over
inputs the chain no longer has, and expose its bond. The next observation shows
it as a `CommitmentJoined` from the bridge's own signer for a commitment that is
not its claim. The bridge does not defend it, but still eliminates its matches
like any others. If the joining window is still open, it joins again with the
correct claim, which costs another bond. Otherwise it reports that the correct
claim can no longer enter the epoch.

## Anomalies

The player, the listener and the bridge report what they observe but cannot
fix. Each anomaly is a table with its `kind`, a `detail` that describes it, and
the fields of its kind. The three report to the epoch's reporter, which crisium
creates before the player, since a player reports while it creates or reopens its
epoch, and passes to the player in its `reporter` option and to the listener,
which passes it to the bridge. Each layer gives only the context it owns. The
player and the listener give the input by its offset in the epoch, as
`epoch_input_offset`, and the bridge gives the tournament's address, as
`tournament`. The reporter adds the `label` and the `epoch_number`, replaces
`epoch_input_offset` with the input's index in the application, `input_index`,
and composes the `message` from them,
such as `at epoch 7, input 1042: <detail>`. By default it prints
`<label>: <kind> <message>` to stderr. With `--anomaly-handler=MODULE`, crisium
loads the Lua module `MODULE` through `LUA_PATH`. The module returns a function,
and the reporter calls it with the anomaly instead of printing. The handler runs
synchronously, so it must return quickly and hand slow work to another process.
If it raises an error, the reporter prints the anomaly with the error, and the
layer that reported continues.

| Kind | Meaning | Fields |
| --- | --- | --- |
| `outputs_merkle_root_mismatch` | The outputs Merkle root the machine wrote when it accepted an input differs from the root built from the outputs it emitted, or a checkpoint's root differs from its outputs frontier | `input_index` or `epoch_boundary` (`start` or `end`), `outputs_merkle_root`, `outputs_frontier_root_hash` |
| `oversized_output` | An output declared a length larger than the TX buffer | `input_index`, `input_output_offset` |
| `delegate_call_voucher` | An emitted output starts with the four-byte selector of `DelegateCallVoucher(address,bytes)`. The output is numbered from zero within its input. Only the prefix is checked, so malformed arguments also report. Emission is reported even if the input later rejects; proof replay and reopening completed inputs do not repeat it. Re-execution of an interrupted input can report again | `input_index`, `input_output_offset` |
| `execution_stopped` | The machine halted, reached its cycle limit, or yielded an exception or an unexpected manual reason. Reported when the epoch first stops, and once on each reopening of a stopped epoch without the original input or cause. Later skipped inputs and proof replay do not repeat the report; the player continues defending its claim | `input_index` and `cause`, except on reopening |
| `uarch_claim_failed` | Building a uarch claim failed during replay, storage, RPC operations or uarch execution. The player reports the failure once per period and retries on subsequent requests. A successful construction clears the reporting state | `input_index`, `input_period_offset`, `error` |
| `staging_proof_failed` | The winning state's outputs Merkle root validity proof failed local validation. Reported before the existing terminal stop | `tournament`, `error` |
| `transition_verification_mismatch` | Native verification and Solidity simulation at the canonical observed block disagree on acceptance of a leaf proof. Reported before the existing assertion stops execution. RPC failures and rejected observations are not classified as disagreements | `tournament`, `block_hash`, `native_accepted`, `solidity_accepted`, `expected_final_state_hash`, and `obtained_final_state_hash` or `error` |
| `falling_behind_inputs` | The oldest input the player has not yet run was delivered to it at least `--backlog-blocks` blocks before the tip. The input is the oldest pending one. Reported once each time the player falls behind. A relaunch delivers the inputs again, so the replay that follows counts from the relaunch | `input_index`, `pending_input_count`, `waited_blocks` |
| `falling_behind_dispute` | A call from the bridge to the player has run for at least the tournament's budget, in blocks, since the tip at which it started. Building a commitment has the commitment budget, and computing a move the response budget, both read from the tournament factory. Reported once per call | `event_handler_name`, `elapsed_blocks`, `budget` |
| `unjoined_claim` | A tournament's joining window closed without the player's commitment | `tournament`, `local_commitment`, `deadline_block` |
| `conflicting_claim` | An observed `CommitmentJoined` differs from the locally computed commitment. Validators and sentinels report it even if the local claim can no longer join. Reported once per join log per process; a replacement log after a reorg or a restart can report again | `tournament`, `commitment`, `final_state_hash`, `submitter`, `local_commitment`, `local_final_state_hash` |
| `sentry_claim_mismatch` | A registered sentry's `SentryClaim` for this consensus and epoch differs from the locally computed final machine state. Validators and sentinels report it once per claim log per process, even if the local claim did not join. A replacement log after a reorg or a restart can report again | `sentry_address`, `final_state_hash`, `local_final_state_hash` |
| `sentry_claim_missing` | A sentinel observes an unsettled epoch whose seal became final at least `--backlog-blocks` blocks plus one response budget of level 0 ago, and a registered sentry has not claimed. Reported with the sentry's current address once per sentry ID per process. A restart can report again | `sentry_address`, `sentry_id` |
| `staged_tournament_result_mismatch` | An observed `EpochStaged` has a machine-state hash or outputs Merkle root that differs from local execution. Reported once per staging log per process, including after restart, even if the local claim did not join. A replacement staging log after a reorg can report again | `staged_final_state_hash`, `staged_outputs_merkle_root`, `local_final_state_hash`, `local_outputs_merkle_root` (absent when unavailable) |
| `fee_ceiling` | A pending transaction reached the fee ceiling, and keeps its nonce | `nonce` |
| `insufficient_funds` | The account cannot pay a transaction's value or its value plus gas at the fee cap | `nonce`, `needed`, `available` |
| `action_overdue` | A sentinel's expected join or move of the honest commitment is still missing past the budget Dave's clocks give it since it became due. Reported once per action | `tournament`, `action`, `due_block`, `budget` |
| `deadline_near` | A sentinel's expected action, such as the honest commitment's answer to a match, is still missing and its window ends within the warning blocks | `tournament`, `action`, `deadline_block` |
| `missed_deadline` | A sentinel's expected action is still missing and its window closed, including a join of the honest commitment whose window closed without it | `tournament`, `action`, `deadline_block` |
| `stalled_action` | A sentinel's expected action without a window, such as staging a won result, has been due for the warning blocks | `tournament`, `action`, `due_block` |
| `lost_match` | A match of the locally computed commitment was deleted with its opponent as the winner, or with both eliminated. Validators and sentinels report it once per deletion log per process, even if the missed move's window closed between observations. A replacement deletion log after a reorg or a restart can report again | `tournament`, `local_commitment`, `outcome` (`lost` or `eliminated`) |

The fatal proof reports are delivered once per job per process. Restarting can
report the same failure again. Reporting preserves the verification checks and
stopping behavior; a failed proof is not published.

The bridge schedules `acceptStagedTournamentResult` only after both staged hashes
match the local result. The expected outputs Merkle root comes from the machine's outputs
proof. Missing local data does not authorize acceptance. Each observation recomputes
the comparison; a prepared acceptance is checked again before publication, and a
pending acceptance that becomes ineligible follows the existing cancellation path.
A sentinel likewise does not expect acceptance of a result it disagrees with.

Dave's registered sentries submit on-chain state claims that can shorten the
staging period when they all agree with the staged result. They are distinct from
crisium's sentinel, which monitors without signing transactions. Missing-claim
reporting uses the sentry registry and epoch voting bitmap at the observation's
block hash, after the configured confirmation policy. Address rotation preserves
the sentry ID and any vote already submitted under it. A late claim stops being
missing, and settled epochs or deployments without sentries produce no missing
claim reports. A sentry can claim from the seal, and an honest one claims soon
after the seal is final, since its claim is built while the inputs arrive. A
sentinel expects each claim within `--backlog-blocks` blocks plus one response
budget of level 0 after the seal became final, which it takes as the seal's
block plus the blocks between the tip and the finalized block. That is a
monitoring threshold, not a contract deadline for sentry claims. These reports
do not submit sentry claims.

With `--sentry`, a validator whose account is a registered sentry submits the
sentry claim itself. Once it has computed the root claim, each observation of an
unsettled epoch reads its account's sentry ID at the observation's block hash, so
a rotation of the address takes effect at the next observation. While no
`SentryClaim` of that ID for the epoch is observed, it submits `submitSentryClaim`
with the root claim's final machine state. It does so even when the root join's
window closed without its join. The contract accepts the claim from the seal
until the settlement, but once a staged result is past its claim staging period
it can be accepted without the claim, so the claim's window ends there. When
every sentry agrees with the staged result, which the consensus reports through
`canAcceptStagedTournamentResult`, acceptance is due at the staging block instead
of after the claim staging period, for a validator and for a sentinel's
expectations alike.

A sentinel also expects each join and move of the honest commitment within the
budget Dave's clocks give it, read from the tournament factory. A move is due
from the match event that calls for it and has the response budget of its
level. An inner join is due from the inner tournament's creation, and first
builds its commitment, so it has the commitment budget plus the response budget
of its level. The root join is due once the seal is final and has the same
budget as a sentry's claim. A join or a move still missing past its budget is
reported as `action_overdue`, long before its window closes.

## Outputs

With `--output-handler=MODULE`, crisium loads the Lua module `MODULE` through
`LUA_PATH`, and the reporter calls the function it returns with each output of
each accepted input, as a table:

| Field | Meaning |
| --- | --- |
| `label` | crisium's `--label` |
| `epoch_number` | The epoch of the input |
| `input_index` | The input's index in the application |
| `input_output_offset` | The output's position among the outputs of its input, from zero |
| `output_index` | The output's index in the application's outputs tree, which `executeOutput` takes. Absent when the player has no outputs frontier, because the template commits to outputs and the checkpoint of epoch 0 was stored without `--outputs-frontier` |
| `output_data` | The output, in hex |

The player reports the outputs once the input is accepted, as it adds them to
its outputs frontier. The outputs of a rejected input never become executable,
so the handler does not receive them. Proof replay and reopening completed
inputs do not report them again. An input that runs again after crisium stopped
in its middle can report them again. The handler runs synchronously, inside
crisium's pass, which it delays. Analyze each output in the handler, unless
sending it to another process takes less time than the analysis would. If the
handler raises an error, the reporter prints it with the output's epoch, input
and offset, and the player continues.

## Current limits

The journal assumes a single writer. Before publishing a transaction, it removes
settled nonces whose canonical receipts are at or below both the finalized block
and the observation head. A reorg that crosses accepted input history or a seal
fails closed, and a confirmation depth is a policy, not finality.
