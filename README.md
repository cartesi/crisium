# crisium

crisium is a validator for applications that settle disputes with Cartesi's permissionless refereed tournaments (PRT)
on Dave. It computes the honest claim of each epoch with the Cartesi Machine emulator and defends it in the tournament.
Run as a sentinel, it computes the same claims without signing anything and reports when the honest claim is at risk.

crisium was developed in cartesi/machine-emulator, under `doc/recipes`, and its history was extracted from there. Its
layout, build and CI are being set up (cartesi/machine-emulator#457).

## Running the recipe

Run these from the crisium repository.

```sh
make build-prt-image
make run-prt-bridge PRT_MODE=smoke
make run-prt-bridge
```

`build-prt-image` builds the runtime image `cartesi/crisium:devel`, which holds
the emulator, the machine fixture, the compiled Dave contracts, Foundry, and the
Lua scripts. `dependencies.lock` pins the releases of `machine-emulator`,
`machine-solidity-step` and `dave` it is built with, and a checkout in
`MACHINE_EMULATOR_DIR`, `MACHINE_SOLIDITY_STEP_DIR` or `DAVE_DIR` replaces each,
so a change to one can be tested before its release. The image installs the
emulator's Debian package, the release's or the one a checkout builds, and the
tests on the host use the installed emulator, which must be the release, or
the checkout's build. Dave's contracts are built against the
`machine-solidity-step` sources instead of the step Dave pins, so an emulator
whose uarch changed is tested with the step that matches it. `run-prt-bridge` runs everything inside
the container. Smoke mode uses one honest player. The default disputes mode adds
seven adversaries per calculator epoch.

For development, `make test-prt-bridge` runs the current sources on the
host. The container runs only Anvil, published on `127.0.0.1` at `PRT_RPC_PORT`
(default `8545`). Deployment, the harness, and every player run on the host,
whose filesystem has the reflinks stored machines rely on. The target copies the
Dave contract artifacts out of the image once per image, and needs Foundry's
`cast` and the `dkjson` rock on the host.

| Target | Runs |
| --- | --- |
| `test-prt-bridge` | The disputes, on the host |
| `test-prt-bridge-unit` | The bridge fixtures |
| `test-prt-transactions` | The transaction tests on Anvil (`PRT_MODE=transactions` in the container) |
| `test-prt-proofs` | The proof tests on a chain of their own (`PRT_MODE=proofs` in the container) |
| `test-player` | The player's own tests, with synthetic state and then against the machine fixture |

The run targets accept these variables.

| Variable | Default | Effect |
| --- | --- | --- |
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

These values are demo settings, not a guarantee of timely inclusion or of safety
against reorgs.

Each run creates a directory under `doc/recipes/cache/prt-chain/` (or under the
absolute host path in `PRT_OUTPUT_DIR`).

| Path | Contents |
| --- | --- |
| `deployment.json` | The deployed addresses |
| `anvil.log` | The chain's own log |
| `reorg.json` | With `PRT_TEST_REORG=yes`, the replaced tip, the observation height, and the depth |
| `checkpoints/epoch-N/` | The machine every player starts epoch N from |
| `players/<label>/` | The player's state, its `log.txt`, and the `pid` its supervisor last started |
| `players/<label>/journal.json` | The transactions the player signed that a reorg could still reopen |
| `players/honest/epoch-N/` | The honest player's stored epoch |

## License

crisium is licensed under the LGPL 3.0. See [COPYING](COPYING).
