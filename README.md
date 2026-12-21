# crisium

crisium is a validator for applications that settle disputes with Cartesi's permissionless refereed tournaments (PRT)
on Dave. It computes the honest claim of each epoch with the Cartesi Machine emulator and defends it in the tournament.
Run as a sentinel, the default, it computes the same claims without signing anything and reports when the honest claim
is at risk.

These reports, the anomalies, are the reason crisium exists. A claim that conflicts with local execution, a staged
result that differs from it, a missed deadline or a lost match can come from a bug in Dave, in the emulator, or in
another validator node. An operator who learns of it in time can react before the epoch settles.
[doc/design.md](doc/design.md#anomalies) lists every kind.

crisium was developed in cartesi/machine-emulator, under `doc/recipes`, and moved to this repository.

## Installing

crisium needs the Cartesi Machine emulator with its Lua 5.4 bindings, at the version `dependencies.lock` pins, and
the `dkjson` and LuaSocket Lua libraries, plus LuaSec for `https://` and `wss://` URLs. A validator also needs
Foundry's `cast`, which signs its transactions.

```sh
make install PREFIX=/usr/local
```

This installs the `crisium` command and `crisium-avert.sh` in `PREFIX/bin`, the Lua modules in
`PREFIX/share/lua/5.4`, and the ABIs of Dave's contracts in `PREFIX/share/crisium/dave`. `DESTDIR` stages the
installation for a package. `make install-adversaries` also installs the scripted adversaries the tests use, as the
modules `crisium.adversary.*`, which a validator runs with `--player`.

Each release attaches `crisium.tar.gz`, the installation that `make install` and `make install-adversaries` stage
under `/usr`, with its SHA-256 checksum in the release notes, and the `dependencies.lock` it was tested with.
`make release-tarball` makes it in `build`, with GNU tar. The version is set in the `Makefile`, and `make version`
prints it.

The ABIs come from the Dave release `dependencies.lock` pins, and are kept in `contracts/dave`. After a change to
that release, `make prt-image-exec CONTAINER_COMMAND='make update-dave-abis'` writes them again from the PRT image's
build of Dave, and `check-dave-abis` fails while they differ. `--dave` replaces them with the ones in a Dave
checkout, with the `out` directories that Dave's `just build-smart-contracts` leaves in `prt/contracts` and
`cartesi-rollups/contracts`.

## Running

A sentinel needs the node's RPC endpoint, the application's address, a state directory, a checkpoint directory, and,
while epoch 0 has no checkpoint, the application's template.

```sh
crisium --rpc=URL --application=ADDRESS --state=DIRECTORY --checkpoints=DIRECTORY \
    --template=DIRECTORY
```

From the application's address, crisium discovers the consensus, the input box and the tournament factory. It follows
every epoch from `--first-epoch` (0 by default) or the oldest checkpoint present, whichever comes later. Epoch N starts
from the machine in `epoch-N` of the checkpoint directory, which the epoch's seal must match. When epoch 0's checkpoint
is missing, crisium stores it from `--template`, the stored machine of the application's template, which must have the
template hash the application names. A template that already commits to outputs also needs `--outputs-frontier`, the
frontier of those outputs, for crisium to check the outputs Merkle root. At each seal, it stores the next epoch's
checkpoint.

The state directory holds the transaction journal, the inputs of each epoch crisium follows, and one epoch directory
per epoch, from which a relaunched crisium resumes. crisium removes an epoch's inputs once the epoch finishes. It keeps
the checkpoints and epoch directories of the newest `--keep-epochs` finished epochs (1 by default) and removes older
ones.

A validator plays the dispute. It signs with an account of its own, which no other process may use: a keystore, the
account at an index of a mnemonic, or a key in AWS KMS.

```sh
crisium --mode=validator --keystore=FILE --password-file=FILE ...
crisium --mode=validator --mnemonic=FILE --mnemonic-index=N ...
AWS_KMS_KEY_ID=KEY crisium --mode=validator --aws ...
```

With `--aws`, `cast` reads the region and the credentials from the environment, as the AWS tools do.

With `--sentry`, a validator whose account is one of the application's registered sentries also acts as that
sentry, and claims the final machine state of each epoch it computes. Every validator accepts a staged result as
soon as every sentry agrees with it, instead of after the claim staging period.

crisium observes inputs at the `finalized` block and dispute events four blocks behind the tip, unless
`--input-policy` and `--dispute-policy` choose otherwise. With `--ws=URL`, crisium waits for the node to push new block
headers, and still reads the tip once per `--poll-interval` in case it missed one. `crisium --help` describes every
option, and `crisium --version` prints the version. `crisium-avert.sh PID_FILE crisium ...` relaunches crisium
whenever it exits, waiting 1 second, twice as long after each run shorter than a minute, up to a minute.

When relaunching cannot help, crisium exits with a code that says what the operator must fix, and `crisium-avert.sh`
then stops with the same code. Code 3 (setup error) means crisium was launched wrong for the deployment, such as with
an invalid option, a template or state directory of another application, chain or signer, or a TLS certificate
crisium does not trust. Code 4 (state error) means crisium's own files are damaged, unreadable or of another format
version, such as a corrupt journal or epoch directory. Code 5 (chain error) means the chain contradicts what crisium
recorded, such as an epoch history that changed under the inputs crisium stored, or cannot accept a transaction
crisium must send. Its last line on stderr, `crisium: <message>`, says why. Any other error exits 1, and
`crisium-avert.sh` relaunches it.

With `--health-check-address=HOST:PORT`, crisium answers health checks over HTTP. `/livez` answers 200, which shows
that crisium's loop is still turning. crisium answers between its turns. A machine run pauses for that about every
five seconds, but storing a machine or building a proof does not, and before crisium follows the chain it may spend
minutes storing the first checkpoint. Give a probe a timeout longer than that, or a startup grace period, so that it does not kill a
crisium that is computing. A health check whose whole request does not arrive within a second is closed without an
answer.

`--rpc` takes an `http://` or `https://` URL, and `--ws` a `ws://` or `wss://` URL. Without them, crisium reads the
URLs from `CRISIUM_RPC` and `CRISIUM_WS`. A URL that carries a provider's API key belongs there, since every user of
the host can read crisium's command line, while only its own user can read its environment. Over TLS, crisium checks
that the node's certificate comes from a CA in the file `SSL_CERT_FILE` names, or else in the system's CA file, and
that it names the URL's host.

By default crisium prints each anomaly to stderr as `<label>: <kind> <message>`, where the message says where the
anomaly occurred, such as `at epoch 7, input 1042: ...`, and what happened. With `--anomaly-handler=MODULE`, it calls
the function the Lua module `MODULE` returns with each anomaly instead: a table with its `kind`, `label`, `epoch_number`
and `message`, the `input_index` or `tournament` where it occurred, if any, and the fields of its kind, which
[doc/design.md](doc/design.md#anomalies) lists. The handler runs inside crisium's pass, so it must return quickly and
hand slow work, such as alerting someone, to another process. After a long stop, a relaunched crisium has the inputs
that arrived meanwhile to run, and reports `falling_behind_inputs` once if running them takes more than
`--backlog-blocks` blocks. That report is expected, and crisium catches up.

With `--output-handler=MODULE`, crisium calls the function the Lua module `MODULE` returns with each output of each
accepted input, so a deployment can apply its own rules to them, such as limits on the tokens a voucher transfers. The
handler also runs inside crisium's pass, which it delays. Analyze each output in the handler, unless sending it to
another process takes less time than the analysis would. [doc/design.md](doc/design.md#outputs) describes the table
it receives.

## Building and testing

```sh
make build-prt-image
make run-prt-bridge PRT_MODE=smoke
make run-prt-bridge
```

`build-prt-image` builds the PRT image `cartesi/crisium:devel`, which holds the emulator, the fixture application and
its machines, Dave's compiled contracts, Foundry, the RISC-V gcc, luacheck, StyLua, and crisium's sources.
`run-prt-bridge` runs the demo in it, on a local Anvil chain, with the sources the image was built with. Smoke mode
plays the honest player and a sentinel. The default disputes mode adds seven adversaries.
[doc/testing.md](doc/testing.md) describes what the demo deploys and checks.

`dependencies.lock` pins the releases of `machine-emulator`, `machine-solidity-step` and `dave` the image is built
with. A checkout in `MACHINE_EMULATOR_DIR`, `MACHINE_SOLIDITY_STEP_DIR` or `DAVE_DIR` replaces each, so a change to one
can be tested before its release. The image installs the emulator's Debian package, the release's or the one a
checkout builds. Dave's contracts are built against the `machine-solidity-step` sources instead of the step Dave pins,
so an emulator whose uarch changed is tested with the step that matches it.

| Target | Runs |
| --- | --- |
| `test` | The Lua checks, the check of Dave's ABIs, the release tarball test, the bridge, TLS, signer, transaction, proof and player tests, and the smoke demo, for every commit |
| `test-end-to-end` | The demo with disputes, with a restart and with a reorg, for changes to persistence or the bridge, and before releases |
| `test-prt-bridge` | The demo with the current sources on the host, with only Anvil in the PRT image |
| `test-prt-bridge-unit` | The bridge tests |
| `test-tls` | The TLS tests, against a local node with a certificate from a CA the test makes |
| `test-signer` | The tests of the mnemonic and AWS KMS signers, against a local fake of KMS |
| `test-prt-transactions` | The transaction tests, on Anvil |
| `test-prt-proofs` | The proof tests, on a chain of their own |
| `test-player` | The player tests, with synthetic state and then against the fixture machines |
| `test-release-tarball` | Make the release tarball in the PRT image, then install it in a fresh container and run it |

The tests run in the PRT image with the current sources. `test-prt-bridge`, and `test-player` with `HOST=yes`, run on
the host instead, with the installed emulator, which must be the release `dependencies.lock` pins, or with the build
of the checkout in `MACHINE_EMULATOR_DIR`. `test-prt-bridge` publishes Anvil on `127.0.0.1` at `PRT_RPC_PORT` (8545 by
default), copies Dave's compiled contracts out of the image once per image, and needs Foundry's `cast` and the
`dkjson` rock on the host.

The crash cut points of `test-player` clone epoch directories, which needs a filesystem with reflinks. Without them
the test fails, unless `PRT_REQUIRE_REFLINKS=no` skips them. Docker Desktop's containers have no reflinks, but macOS
does, so `make test-player HOST=yes` runs them on a Mac. `PRT_TMPDIR` names a host directory for the test's temporary
files, such as one on an XFS made with reflinks, and the PRT image mounts it.

The demo targets accept these variables.

| Variable | Default | Effect |
| --- | --- | --- |
| `PRT_MODE` | `disputes` | `disputes` or `smoke` |
| `PRT_INPUT_CONFIRMATIONS` | `8` | Observation policy for inputs and seals |
| `PRT_DISPUTE_CONFIRMATIONS` | `4` | Observation policy for dispute events |
| `PRT_FEE_BUMP_BLOCKS` | `3` | Blocks a transaction may stay pending before it is replaced |
| `PRT_FEE_BUMP_PERCENT` | `15` | Minimum fee increase of a replacement |
| `PRT_MAX_FEE_PER_GAS` | 100 gwei | Fee ceiling |
| `PRT_MAX_PRIORITY_FEE_PER_GAS` | 10 gwei | Tip ceiling |
| `PRT_TEST_REORG` | `no` | Reorganize epoch one's dispute (see [The demo harness](doc/testing.md#the-demo-harness)) |
| `PRT_TEST_RESTART` | `no` | Kill the honest player during epoch one (see [The demo harness](doc/testing.md#the-demo-harness)) |
| `PRT_TEST_SENTINEL` | `no` | Make the honest side fail, and check that the sentinel reports it (see [The demo harness](doc/testing.md#the-demo-harness)) |
| `PRT_PROFILE` | `no` | Time each player's RPC calls, decoding, handlers, and passes, reported in its status |

These values are demo settings, not a guarantee of timely inclusion or of safety against reorgs.

Each demo run writes to `cache/prt-chain/run/`, or to `run/` under the absolute host path in `PRT_OUTPUT_DIR`, and
replaces the previous run's files.

| Path | Contents |
| --- | --- |
| `deployment.json` | The deployed addresses |
| `anvil.log` | The chain's own log |
| `reorg.json` | With `PRT_TEST_REORG=yes`, the replaced tip, the observation height, and the depth |
| `checkpoints/epoch-N/` | The machine every player starts epoch N from |
| `players/<label>/` | The player's state directory, its `log.txt`, and the `pid` its supervisor last started |
| `players/<label>/journal.json` | The transactions the player signed that a reorg could still reopen |
| `players/honest/epoch-N/` | The honest player's epoch directory |

The Lua checks run in the PRT image, with `make prt-image-exec CONTAINER_COMMAND='make check-format-lua check-lua'`,
and `format-lua` formats the sources. CI builds the image on amd64 and arm64. It runs the format and lint checks once,
and on each architecture the tests and the demo in each mode, with a restart and with a reorg.

## Documentation

- [doc/design.md](doc/design.md) describes how crisium turns contract events into calls, observes the chain, proves
  transitions, manages its transactions, and reports anomalies.
- [doc/testing.md](doc/testing.md) describes the test deployment, the fixture application and its epochs, the demo
  harness, and what each suite checks.

## License

crisium is licensed under the LGPL 3.0. See [COPYING](COPYING).
