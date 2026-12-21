# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-07
crisium moved to this repository from `doc/recipes` in cartesi/machine-emulator. The changes below are relative to
the crisium of machine-emulator v0.23.0.

### Added
- Added `make install`
- Added the `crisium` command, which prepends the installed modules to `LUA_PATH_5_4`
- Added the ABIs of Dave's contracts to the installation
- Added `make install-adversaries`
- Added the release tarball `crisium.tar.gz`
- Added the `--player` option
- Added the no-rollback and idle adversaries to `--player`
- Added the `--template` option
- Added the `--min-priority-fee` option
- Added the `--help` option
- Added the `--version` and `--version-json` options
- Added the `--backlog-blocks` option
- Added the `--machine-cache-capacity` option
- Added the `--outputs-frontier` option, the frontier of the outputs a template already commits to
- Added the `--output-handler` option, which calls a function with each output of each accepted input
- Added `https://` URLs to `--rpc` and `wss://` URLs to `--ws`, which need LuaSec
- Added the exit codes 3, 4 and 5, for setup, state and chain errors that relaunching crisium cannot fix, on which
  `crisium-avert.sh` stops
- Added a backoff to `crisium-avert.sh`, from 1 second up to a minute
- Added the `--health-check-address` option, which answers health checks at `/livez` over HTTP
- Added the `--sentry` option, with which a validator whose account is a registered sentry submits each epoch's
  sentry claim
- Changed acceptance to be due at the staging block when every sentry agrees with the staged result, instead of
  after the claim staging period
- Added the `--mnemonic`, `--mnemonic-index` and `--aws` options, which sign with an account a mnemonic derives or
  with a key in AWS KMS instead of a keystore
- Added `CRISIUM_RPC` and `CRISIUM_WS`, which hold the endpoints when `--rpc` and `--ws` are absent, so that a URL
  with an API key stays off the command line
- Added the `falling_behind_dispute` anomaly, reported when a commitment or a move takes longer than the budget of
  Dave's clocks
- Added the `action_overdue` anomaly, reported by a sentinel when a join or a move of the honest commitment is still
  missing past the budget of Dave's clocks since it became due

### Changed
- Changed `--dave` to be optional when the ABIs of Dave's contracts are installed
- Moved the modules from `prt-*` to `crisium.*`
- Renamed the adversaries to the modules `crisium.adversary.*`
- Renamed `prt-supervise.sh` to `crisium-avert.sh`
- Changed the format of epoch directories, so crisium refuses the ones that earlier versions wrote
- Renamed `falling_behind` to `falling_behind_inputs`
- Changed `falling_behind_inputs` to report an input still pending `--backlog-blocks` blocks after it was delivered,
  instead of more pending inputs than the machine cache's gap
- Changed the `falling_behind_inputs` message to name the epoch and how many blocks ago the oldest pending input was
  delivered
- Changed long computations to pause about every five seconds, so a long run in one epoch no longer stops crisium
  from observing the chain and advancing the other epochs' disputes
- Changed `sentry_claim_missing` to be reported `--backlog-blocks` blocks plus one response budget after the seal
  becomes final, instead of `--warning-blocks` blocks after staging, once per sentry
- Changed the mcycle claim forests to store one hash per 2^8 periods instead of 2^4
- Replaced the `--status-file` option with `--status-socket`, which sends each status over a Unix-domain socket,
  so a test harness learns of each pass as it ends
- Changed `--anomaly-handler` to call its function with one table per anomaly, with its kind, label, epoch number,
  message and the fields of its kind, instead of the kind and the message
- Changed every anomaly message to start with where the anomaly occurred: the epoch, the input by its index in the
  application instead of its offset in the epoch, and the tournament

### Removed
- Removed the `--kind` option, which `--player` replaces

### Fixed
- Fixed crisium refusing a template that already commits to outputs. Without `--outputs-frontier`, it does not check
  the outputs Merkle root of such an application, and says so when it starts
- Fixed a settled epoch being retired while one of its transactions could still be reopened by a reorganization,
  where it would block the moves of the live epochs
- Fixed crisium stopping when the tip moves back under a numeric `--input-policy` past an input it already delivered
- Fixed crisium stopping when the node answers `safe` or `finalized` with a block past the tip it answered just
  before, as a provider whose nodes lag one another can. crisium reads both again at its next pass
- Fixed a transaction being discarded whenever a block arrived while it was signed, so that with fast blocks nothing
  was published
- Fixed crisium missing the inputs added before the consensus existed, which epoch 0 takes, and the inputs a seal
  of 2^24 inputs leaves for the next epoch
- Fixed a sentinel never reporting `missed_deadline` for a join of the honest commitment whose window closed. It
  reported only `unjoined_claim`
- Fixed an epoch reopened after its inputs reporting an `outputs_merkle_root_mismatch` at the input after the last
  it ran, or at input 0 when it had run none

[Unreleased]: https://github.com/cartesi/crisium/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/cartesi/crisium/releases/tag/v0.1.0
