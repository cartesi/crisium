# Testing

The demo, the transaction tests and the proof tests run crisium against Dave's
real contracts on a local Anvil chain, with a fixture application that boots
without Linux. The demo deploys a Dave application, streams two fixture epochs
into it, and lets the honest player and seven scripted adversaries dispute each
epoch, watched by a sentinel, until the honest result is accepted and the bonds
are recovered. Epoch zero stays empty, as in a normal
Dave deployment. The README lists the make targets that run each suite.

| File | Responsibility |
| --- | --- |
| [demo.sh](../tests/demo.sh) | Prepare the run directory and keystores, and start and stop Anvil |
| [deploy.lua](../tests/deploy.lua) | Deploy Dave's contracts and the application, for the demo and the proof tests |
| [demo.lua](../tests/demo.lua) | The harness. Launch the players, post inputs, mine, and check each epoch's outcome |
| [adversary/](../src/crisium/adversary/) | The scripted adversaries, one module each, built on the same player with the ephemeral driver. Tests run them with `--player` |
| [fixture/](../tests/fixture/) | The fixture application, and the script that stores its template and inputs |
| [player-test.lua](../tests/player-test.lua) | The player with synthetic state, and against the fixture machines |
| [player-machine-test.sh](../tests/player-machine-test.sh) | Compute the fixture's computation hashes with the CLI and run player-test.lua against them |
| [release-test.sh](../tests/release-test.sh) | Install the release tarball, load every module it installs, and run the crisium command up to its first RPC call |
| [bridge-test.lua](../tests/bridge-test.lua) | Encoding, scheduling, log history, input streaming, and process-boundary fixtures |
| [transactions-test.lua](../tests/transactions-test.lua) | Gas surges, dropped transactions, cancellation, journal reload, and nonce reorgs |
| [proof-test.lua](../tests/proof-test.lua) | Native and Solidity transition verification over the fixture inputs |

## Image and deployment

The Dockerfile fetches the Dave release `dependencies.lock` pins (v3.0.0-beta.1,
which includes [Dave pull request 297](https://github.com/cartesi/dave/pull/297)
and the events the bridge consumes). Its consensus seals at most 2^24 pending inputs per epoch and leaves
the rest for later epochs. [prt-contracts.patch](../contracts/prt-contracts.patch) replaces only Dave's
two-level tournament table with the test geometry. It keeps Dave's events,
gas allocations, and commitment budget. The build checks and applies the patch
and compiles through Dave's `just build-smart-contracts`, so a run deploys
packaged artifacts and compiles nothing.

The test geometry's root tournament has height 62 and stride 2<sup>30</sup>, and its
leaf tournaments have height 30 and stride 1. This is the players'
`prt.new_geometry(10)` (2<sup>10</sup>-mcycle periods). Dave's own table (root
height 54 at stride 2<sup>38</sup>, so 2<sup>18</sup>-mcycle periods) would make
each uarch claim about 256 times more expensive to build. Every player reads the
table from the factory and refuses one that is not a two-level PRT geometry.

The release's `machine/step` is generated against the emulator release this
build uses, so their pristine uarch states match. A matching `CM_MARCHID` does
not guarantee that, which is why each player compares the deployed verifier's
pristine hash with the emulator's before playing.

`deploy.lua` deploys, in order, the `Tournament` implementation and the
`CartesiStateTransition` verifier, `CanonicalTournamentParametersProvider` and
`MultiLevelTournamentFactory`, the Rollups `InputBox` and `ApplicationFactory`,
and Dave's `DaveAppFactory`. It then calls `newDaveApp`, which creates the
application and its `DaveConsensus` in one transaction. The application
configures no withdrawals, refund portals, or sentries, and its staging period
is ten blocks. The deployer and the input sender use account zero, and each
player uses the same one of accounts one through eight in every epoch.

## Epochs

| Dave epoch | Global input indices | Payloads | New global output indices |
| --- | --- | --- | --- |
| 0 | none | empty bootstrap | none |
| 1 | 0-2 | `6*2^1024 + 3*2^512`, `invalid input`, `2^2048` | 0-1 |
| 2 | 3-5 | `(2^256 - 1) * (2^256 - 1)`, `2^0.5`, `355/113` | 2-4 |

The two input groups are numbered one and two to keep Dave's empty epoch zero.
Each payload ends with a newline. The fixture application (`tests/fixture/app.c`)
rejects a payload with a lowercase letter, so `invalid input` adds no output, and
accepts every other one with the same notice.

| Step | Computation and storage | Chain |
| --- | --- | --- |
| Deploy | crisium stores the template from `--template` as `checkpoints/epoch-0/`, refusing one whose contents do not have the application's template hash. The bootstrap player seals epoch 0 from it and stores `checkpoints/epoch-1/` | The application and consensus are created, and epoch 0 is sealed |
| Accumulate epoch 1 | Load `checkpoints/epoch-1/` and process inputs 0-2 as they are confirmed | Inputs enter the `InputBox` while epoch 0 is unsettled |
| Settle epoch 0 | On the next seal, finalize epoch 1 and store `checkpoints/epoch-2/` | Epoch 0 is staged and accepted, which seals epoch 1 |
| Accumulate epoch 2 | Load `checkpoints/epoch-2/` and process inputs 3-5 as they are confirmed | Inputs enter the `InputBox` while epoch 1 is unsettled |
| Settle epoch 1 | On the next seal, finalize epoch 2 and store `checkpoints/epoch-3/` | Epoch 1's disputes resolve, and its result is staged and accepted, which seals epoch 2 |
| Settle epoch 2 | Check its accepted result against `checkpoints/epoch-3/` | Epoch 2's disputes resolve, and its result is accepted, which seals empty epoch 3 |

## The demo harness

After the deployment, Anvil mines only when the harness asks, and the harness
posts its inputs through a transaction journal of its own, as a player does.
Each player writes a status after every pass (the tip it saw, whether it
published, the next block it needs, and its progress through each epoch) to a
temporary directory outside the run directory. Once every player has reported
the current tip without publishing, the harness mines. The transactions sent
since the last block go into one block of their own, so every player observes
them before the harness skips ahead. Otherwise the harness mines straight to the
next block any player needs, and to the block where each input and seal reaches
the input policy's depth. No deadline passes while a player is still computing.

A run repeats exactly. Each block's timestamp is its parent's plus 12 seconds,
and Anvil derives prevRandao from the chain. Anvil orders a block's transactions
by fee, and each player pays a priority fee of its own (`--min-priority-fee`)
above the 1 gwei of the harness's inputs, so the order never depends on which
process sent first. A failing run therefore fails again the same way. Outside
the demo, nothing waits for players. The harness's mining requests may take as
long as Anvil needs, while every other request waits at most 60 seconds. Anvil
keeps only its 256 newest states, since a full history of every block outgrows
the Docker VM's memory before the demo ends.

The harness observes the contract events through a bridge of its own that has
no player or signer. An epoch succeeds when the accepted machine and outputs
Merkle root match `checkpoints/epoch-N+1/`, no account has anything pending, and
the root bond has been recovered. The winner of the root then holds the honest
claim. A child tournament of a match the honest claim plays holds one too. Any
player may join it first, so it is the winner the child tournament paid its bond
to, and a join by the honest player's account must be that winner. In these
tournaments, every other commitment must lose or be eliminated. Child
tournaments of matches between other commitments are left to those commitments,
and nobody on the honest side reports them.

The harness also runs a sentinel next to the players. It has no account, and it
computes its own checkpoints in `players/sentinel/checkpoints/` from the
template on. Its last checkpoint must have the honest player's final state and
outputs Merkle root. The sentinel and the honest player must each report every
commitment that conflicts with the honest claim as `conflicting_claim`, naming
the honest commitment as the one computed locally, and report no other anomaly.
Each report must be made once, except that a reorg, and for the honest player a
restart, may repeat it. In disputes mode, every adversary must have joined a
conflicting claim, or it tested nothing.

With `PRT_TEST_SENTINEL` set to a drill, the honest side fails on purpose, and
the run succeeds as soon as the sentinel reports the drill's anomalies. With
`stop-honest`, the harness stops the honest player and its supervisor for good
at epoch one's first bisection, and the sentinel must report `action_overdue`,
`deadline_near` and `missed_deadline`. This drill needs the adversaries of disputes mode. With
`stop-cleanup`, the honest player runs without cleanup, so nobody accepts a
staged result, and the sentinel must report `stalled_action`.

With `PRT_TEST_REORG=yes`, the harness snapshots the chain before each pass of
epoch one. Once a child tournament (a root join in smoke mode) is mined, it
mines one block at a time until the players have observed it at their dispute
depth. It then reverts to the snapshot from before that block and mines a
replacement. The reorg is deeper than the players' confirmations and shallower
than finality, and the harness fails if it would cross the finalized block. The
same players must still accept both fixture epochs and recover the root
bonds.

With `PRT_TEST_RESTART=yes`, the harness kills the honest player with `SIGKILL`
at five points of epoch one (after its first input, after the seal, during a
bisection, after it joins a uarch tournament, and before the root's result is
staged). It kills only while every player has reported the current tip, and
waits for the relaunched process before mining again. The relaunched player
reopens its stored epochs, its listener delivers every event again, and its
bridge derives its claims from the chain. The run must reach every point and
still accept both fixture epochs with the honest claim.

The demo streams and accepts the two fixture epochs. Accepting epoch two seals
the empty epoch three, and the demo stops there. It does not leave a chain
running for interactive use. With no sentries, acceptance waits the full staging
period. The geometry, the deployment, and the players are fixed.

## Validation

A passing disputes run produces these epochs.

| Epoch | Input range, end excluded | Cumulative outputs |
| --- | --- | --- |
| 0 | [0, 0) | 0 |
| 1 | [0, 3) | 2 |
| 2 | [3, 6) | 5 |

The adversaries' invalid transition proofs fail the Solidity simulation and are
never broadcast. The fixtures and suites also cover the following.

- The player with synthetic state, covering computation-hash builders, trees
  and bundles, fixed points, replay through rejected inputs and terminal
  machines, output monitoring, bisection responses, machine leaks, the anomaly
  handler, and an empty continuation of a checkpoint. Against the fixture
  machines, it covers replay, the epoch directory, and every crash cut point of
  the durable driver, each reopened, and the first of each kind continued.
- Five native and Solidity proof classes over the fixture inputs, namely input
  delivery, an ordinary step, the uarch reset at the end of an instruction, that
  reset late in a period, and an absent input.
- Shell quoting and exit status, deadline boundaries, ordered input delivery,
  replay protection, mismatched seals, and changed input history.
- Confirmation depths and tags without fallback, delayed replacement inputs,
  tip-based deadlines, retries after branch changes, child replacement at the
  same address, and incremental, paged log fetching across reorgs.
- Gas surges with mining disabled, same-nonce replacement, fee ceilings and
  recovery, insufficient funds, dropped candidates, underpriced replacements,
  write-before-publish, cancellation and older-candidate races, reverted
  receipts, out-of-gas retries, multi-nonce reorgs, journal reload after a
  crash, candidates lost at the ceiling, and provider errors during preflight.
- Job derivation without side effects, expiry during claim computation, and
  cancellation decisions refreshed after a head change.
