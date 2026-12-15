# The version of crisium. make version prints it, and src/crisium/version.lua, which crisium --version
# reads, is made from tools/template/version.lua.template.
CRISIUM_VERSION_MAJOR=0
CRISIUM_VERSION_MINOR=1
CRISIUM_VERSION_PATCH=0
CRISIUM_VERSION_LABEL=
CRISIUM_VERSION=$(CRISIUM_VERSION_MAJOR).$(CRISIUM_VERSION_MINOR).$(CRISIUM_VERSION_PATCH)$(CRISIUM_VERSION_LABEL)

# Docker image tag of the PRT image.
TAG ?= devel

PRT_IMAGE = cartesi/crisium

# crisium is built and tested with the releases of machine-emulator, machine-solidity-step and dave that
# dependencies.lock pins. A checkout in MACHINE_EMULATOR_DIR, MACHINE_SOLIDITY_STEP_DIR or DAVE_DIR replaces
# each, so a change to one can be tested before its release. Checkouts are not checked against the lock.
#
# The PRT image installs the machine-emulator's Debian package, the release's or the one a checkout builds.
# The tests on the host use the installed emulator, which must be the release, or the checkout's build.
# Dave's contracts are built against the machine-solidity-step sources in place of the step Dave pins, so an
# emulator whose uarch changed is tested with the step that matches it.
MACHINE_EMULATOR_DIR ?=
MACHINE_SOLIDITY_STEP_DIR ?=
DAVE_DIR ?=
include dependencies.lock
ifneq ($(MACHINE_EMULATOR_DIR),)
override MACHINE_EMULATOR_DIR := $(abspath $(MACHINE_EMULATOR_DIR))
MACHINE_EMULATOR_PACKAGE_IMAGE = cartesi/machine-emulator:devel.deb
# The checkout's environment replaces the Lua paths, so crisium's sources join them again.
HOST_EMULATOR_ENV = eval "$$($(MAKE) -s -C $(MACHINE_EMULATOR_DIR) env)"; \
    export LUA_PATH_5_4="$(CURDIR)/src/?.lua;$(CURDIR)/tests/?.lua;$$LUA_PATH_5_4";
else
HOST_EMULATOR_ENV = lua5.4 -e 'local version = require("cartesi").VERSION \
    assert(version == "$(MACHINE_EMULATOR_VERSION)", \
        "the installed emulator is " .. version .. ", not $(MACHINE_EMULATOR_VERSION)")';
endif

# Docker image platform
BUILD_PLATFORM ?=

ifneq ($(BUILD_PLATFORM),)
DOCKER_PLATFORM=--platform $(BUILD_PLATFORM)
endif

REPLACE_CACHE_DIR := $(CURDIR)/cache
export REPLACE_CACHE_DIR
export LUA_PATH := $(CURDIR)/src/?.lua;$(CURDIR)/tests/?.lua;$(LUA_PATH);;
# Lua 5.4 prefers LUA_PATH_5_4, which make env sets.
ifdef LUA_PATH_5_4
export LUA_PATH_5_4 := $(CURDIR)/src/?.lua;$(CURDIR)/tests/?.lua;$(LUA_PATH_5_4)
endif

.DELETE_ON_ERROR:

.PHONY: build-prt-image run-prt-bridge
build-prt-image:
ifneq ($(MACHINE_EMULATOR_DIR),)
	$(MAKE) -C $(MACHINE_EMULATOR_DIR) build-debian-package
endif
	docker build $(DOCKER_PLATFORM) \
		--build-arg MACHINE_EMULATOR_TAG=$(MACHINE_EMULATOR_TAG) \
		--build-arg MACHINE_EMULATOR_DEB_AMD64_SHA256=$(MACHINE_EMULATOR_DEB_AMD64_SHA256) \
		--build-arg MACHINE_EMULATOR_DEB_ARM64_SHA256=$(MACHINE_EMULATOR_DEB_ARM64_SHA256) \
		$(if $(MACHINE_EMULATOR_DIR),--build-arg MACHINE_EMULATOR_SOURCE=checkout \
		    --build-arg MACHINE_EMULATOR_PACKAGE_IMAGE=$(MACHINE_EMULATOR_PACKAGE_IMAGE)) \
		--build-arg MACHINE_SOLIDITY_STEP_TAG=$(MACHINE_SOLIDITY_STEP_TAG) \
		--build-arg MACHINE_SOLIDITY_STEP_COMMIT=$(MACHINE_SOLIDITY_STEP_COMMIT) \
		$(if $(MACHINE_SOLIDITY_STEP_DIR),--build-arg MACHINE_SOLIDITY_STEP_SOURCE=checkout \
		    --build-context machine-solidity-step=$(abspath $(MACHINE_SOLIDITY_STEP_DIR))/src) \
		--build-arg DAVE_TAG=$(DAVE_TAG) --build-arg DAVE_COMMIT=$(DAVE_COMMIT) \
		$(if $(DAVE_DIR),--build-arg DAVE_SOURCE=checkout --build-context dave=$(abspath $(DAVE_DIR))) \
		--target runtime -t $(PRT_IMAGE):$(TAG) -f Dockerfile .

PRT_OUTPUT_DIR ?= $(REPLACE_CACHE_DIR)/prt-chain
PRT_INPUT_CONFIRMATIONS ?= 8
PRT_DISPUTE_CONFIRMATIONS ?= 4
PRT_TEST_REORG ?= no
PRT_TEST_RESTART ?= no
PRT_TEST_SENTINEL ?= no
PRT_PROFILE ?= no
PRT_FEE_BUMP_BLOCKS ?= 3
PRT_FEE_BUMP_PERCENT ?= 15
PRT_MAX_FEE_PER_GAS ?= 100000000000
PRT_MAX_PRIORITY_FEE_PER_GAS ?= 10000000000
# test-player fails when its temporary directory has no reflinks, which the crash cut points need. With
# PRT_REQUIRE_REFLINKS=no, it skips them instead. Docker Desktop's containers have no reflinks, but its
# host, macOS, does, with HOST=yes.
PRT_REQUIRE_REFLINKS ?= yes
PRT_OBSERVATION_ENV = -e PRT_INPUT_CONFIRMATIONS=$(PRT_INPUT_CONFIRMATIONS) \
    -e PRT_DISPUTE_CONFIRMATIONS=$(PRT_DISPUTE_CONFIRMATIONS) -e PRT_TEST_REORG=$(PRT_TEST_REORG) -e PRT_TEST_RESTART=$(PRT_TEST_RESTART) \
    -e PRT_TEST_SENTINEL=$(PRT_TEST_SENTINEL) -e PRT_REQUIRE_REFLINKS=$(PRT_REQUIRE_REFLINKS) \
    -e PRT_PROFILE=$(PRT_PROFILE) \
    -e PRT_FEE_BUMP_BLOCKS=$(PRT_FEE_BUMP_BLOCKS) -e PRT_FEE_BUMP_PERCENT=$(PRT_FEE_BUMP_PERCENT) \
    -e PRT_MAX_FEE_PER_GAS=$(PRT_MAX_FEE_PER_GAS) -e PRT_MAX_PRIORITY_FEE_PER_GAS=$(PRT_MAX_PRIORITY_FEE_PER_GAS)
PRT_HOST_ENV = PRT_INPUT_CONFIRMATIONS=$(PRT_INPUT_CONFIRMATIONS) \
    PRT_DISPUTE_CONFIRMATIONS=$(PRT_DISPUTE_CONFIRMATIONS) PRT_TEST_REORG=$(PRT_TEST_REORG) PRT_TEST_RESTART=$(PRT_TEST_RESTART) \
    PRT_TEST_SENTINEL=$(PRT_TEST_SENTINEL) PRT_REQUIRE_REFLINKS=$(PRT_REQUIRE_REFLINKS) \
    PRT_PROFILE=$(PRT_PROFILE) \
    PRT_FEE_BUMP_BLOCKS=$(PRT_FEE_BUMP_BLOCKS) PRT_FEE_BUMP_PERCENT=$(PRT_FEE_BUMP_PERCENT) \
    PRT_MAX_FEE_PER_GAS=$(PRT_MAX_FEE_PER_GAS) PRT_MAX_PRIORITY_FEE_PER_GAS=$(PRT_MAX_PRIORITY_FEE_PER_GAS)
PRT_RPC_PORT ?= 8545
run-prt-bridge:
	mkdir -p "$(PRT_OUTPUT_DIR)"
	docker run --rm $(DOCKER_PLATFORM) --user "$$(id -u):$$(id -g)" \
		$(PRT_OBSERVATION_ENV) \
		-v "$(PRT_OUTPUT_DIR):/work" $(PRT_IMAGE):$(TAG) $(PRT_MODE)

PRT_MODE ?= disputes
PRT_TEST_COMMAND ?= bash tests/demo.sh $(PRT_MODE)
.PHONY: test-prt-bridge test-prt-bridge-unit test-tls test-signer test-prt-transactions test-prt-proofs prt-container-exec
test-prt-bridge-unit: PRT_TEST_COMMAND = lua5.4 tests/bridge-test.lua
test-prt-bridge-unit: prt-container-exec

test-tls: PRT_TEST_COMMAND = bash tests/tls-test.sh
test-tls: prt-container-exec

test-signer: PRT_TEST_COMMAND = bash tests/signer-test.sh
test-signer: prt-container-exec

test-prt-transactions: PRT_TEST_COMMAND = bash tests/demo.sh transactions
test-prt-transactions: prt-container-exec

test-prt-proofs: PRT_TEST_COMMAND = bash tests/demo.sh proofs
test-prt-proofs: prt-container-exec

# The demo. The PRT image plays the chain, and deployment, mining, narration, and every player run
# on the host, whose filesystem has reflinks. The Dave artifacts the host reads are copied from the
# image, once per image id.
test-prt-bridge: src/crisium/version.lua
	@set -e; \
	dave="$(REPLACE_CACHE_DIR)/dave-$$(docker image inspect --format '{{.Id}}' $(PRT_IMAGE):$(TAG) | cut -c8-19)"; \
	if [ ! -d "$$dave" ]; then \
	    container=$$(docker create $(DOCKER_PLATFORM) $(PRT_IMAGE):$(TAG)); \
	    mkdir -p "$$dave.tmp/prt/contracts" "$$dave.tmp/cartesi-rollups/contracts"; \
	    docker cp "$$container:/opt/dave/prt/contracts/out" "$$dave.tmp/prt/contracts/"; \
	    docker cp "$$container:/opt/dave/cartesi-rollups/contracts/out" "$$dave.tmp/cartesi-rollups/contracts/"; \
	    docker rm "$$container" > /dev/null; \
	    mv "$$dave.tmp" "$$dave"; \
	fi; \
	chain=$$(docker run -d --rm $(DOCKER_PLATFORM) -p 127.0.0.1:$(PRT_RPC_PORT):8545 -v "$(CURDIR):/work" \
	    --entrypoint bash $(PRT_IMAGE):$(TAG) /work/tests/demo.sh chain); \
	trap 'docker logs "$$chain" > "$(PRT_OUTPUT_DIR)/anvil.log" 2>&1; docker stop "$$chain" > /dev/null' EXIT; \
	$(HOST_EMULATOR_ENV) \
	export LUA_PATH_5_4="$$LUA_PATH_5_4;$$(luarocks --lua-version 5.4 path --lr-path)"; \
	$(PRT_HOST_ENV) MAKE=$(MAKE) PRT_OUTPUT_DIR=$(PRT_OUTPUT_DIR) GAME_TEST_DIR=$(HOST_GAME_TEST_DIR) \
	    PRT_RPC_URL=http://127.0.0.1:$(PRT_RPC_PORT) PRT_DAVE_DIR="$$dave" \
	    bash $(CURDIR)/tests/demo.sh $(PRT_MODE)

# Runs CONTAINER_COMMAND in the PRT image, over the current sources. A host directory in PRT_TMPDIR,
# such as one on a filesystem with reflinks, is mounted at the same path and holds the temporary files.
PRT_TMPDIR ?=
prt-image-exec: src/crisium/version.lua
	docker run --rm $(DOCKER_PLATFORM) --entrypoint bash --user "$$(id -u):$$(id -g)" \
		$(PRT_OBSERVATION_ENV) \
		-e PRT_OUTPUT_DIR=/work/cache/prt-chain \
		-e 'LUA_PATH=/work/src/?.lua;/work/tests/?.lua;;' \
		$(if $(PRT_TMPDIR),-v "$(abspath $(PRT_TMPDIR)):$(abspath $(PRT_TMPDIR))" -e TMPDIR=$(abspath $(PRT_TMPDIR))) \
		-v "$(CURDIR):/work" \
		-w /work $(PRT_IMAGE):$(TAG) -c '$(CONTAINER_COMMAND)'

# Runs PRT_TEST_COMMAND in the PRT image, with the fixture application built.
prt-container-exec:
	$(MAKE) prt-image-exec CONTAINER_COMMAND='$(PRT_TEST_COMMAND)'

# The fixture application, the RAM image the test machines boot instead of Linux. app-data.lua computes
# its data with the emulator's Lua, and the RISC-V gcc compiles it with the emulator headers. The host
# runs both steps in the PRT image. Containers without docker, such as the PRT image, use the build the
# host left in FIXTURE_APP_DIR, and the PRT image builds its own in the same two steps.
FIXTURE_APP_DIR := $(CURDIR)/build/fixture
FIXTURE_APP := $(FIXTURE_APP_DIR)/app.bin
FIXTURE_APP_SOURCES := tests/fixture/entry.S tests/fixture/app.c
FIXTURE_APP_CFLAGS := -O2 -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -mno-relax -static \
    -ffreestanding -nostdlib -nostartfiles -fno-stack-protector -fno-tree-loop-distribute-patterns \
    -Wall -Wextra -I$(FIXTURE_APP_DIR)/include -I$(FIXTURE_APP_DIR)
EMULATOR_INCLUDE_DIR ?= /usr/include/cartesi-machine

.PHONY: fixture-app-data fixture-app-compile
fixture-app-data:
	mkdir -p $(FIXTURE_APP_DIR)/include/cartesi-machine
	cp $(EMULATOR_INCLUDE_DIR)/cm.h $(EMULATOR_INCLUDE_DIR)/cm-version.h $(FIXTURE_APP_DIR)/include/cartesi-machine
	lua5.4 tests/fixture/app-data.lua > $(FIXTURE_APP_DIR)/app-data.h

fixture-app-compile:
	riscv64-unknown-elf-gcc $(FIXTURE_APP_CFLAGS) -Ttests/fixture/link.ld -o $(FIXTURE_APP_DIR)/app.elf \
	    $(FIXTURE_APP_SOURCES)
	riscv64-unknown-elf-objcopy -O binary $(FIXTURE_APP_DIR)/app.elf $(FIXTURE_APP)

ifneq ($(shell command -v docker 2> /dev/null),)
$(FIXTURE_APP): tests/fixture/app-data.lua tests/fixture/link.ld $(FIXTURE_APP_SOURCES)
	$(MAKE) prt-image-exec CONTAINER_COMMAND="make fixture-app-data fixture-app-compile"
endif

# The PRT container builds its fixture from the host's build.
prt-container-exec: $(FIXTURE_APP)

# Standalone recipe tests never read template.d or render the documentation.
RECIPE_TEST_ENV ?= no
# The fixtures made on the host and in the PRT image link to different paths, so each has its own
# directory. Docker Desktop also writes the image's files as its own user, whom the host user may not be.
GAME_TEST_DIR := $(REPLACE_CACHE_DIR)/game-tests
HOST_GAME_TEST_DIR := $(REPLACE_CACHE_DIR)/game-tests-host
.PHONY: test-player

# HOST=yes runs the tests outside the PRT image, against the installed emulator or the build of the
# checkout in MACHINE_EMULATOR_DIR. A checkout's command names link to the CLI scripts in its source tree.
HOST ?= no
ifeq ($(HOST),yes)
RECIPE_TEST_ENV := yes
RECIPE_EMULATOR_ENV = $(HOST_EMULATOR_ENV)
GAME_TEST_DIR := $(HOST_GAME_TEST_DIR)
# Timestamps print as in the PRT image.
export TZ := UTC
# The tests expect GNU tools, as in the PRT image. MacPorts keeps them under their usual
# names in GNU_BIN_DIR.
GNU_BIN_DIR ?= /opt/local/libexec/gnubin
export PATH := $(GNU_BIN_DIR):$(PATH)
ifneq ($(MACHINE_EMULATOR_DIR),)
HOST_COMMANDS := $(MACHINE_EMULATOR_DIR)/src/cartesi-machine $(MACHINE_EMULATOR_DIR)/src/cartesi-machine-stored-hash

$(HOST_COMMANDS): $(MACHINE_EMULATOR_DIR)/src/%:
	ln -s $*.lua $@

$(GAME_TEST_DIR)/initial-hash: | $(HOST_COMMANDS)
endif
endif

ifeq ($(RECIPE_TEST_ENV),yes)
.PHONY: prt-demo-fixture
prt-demo-fixture: $(GAME_TEST_DIR)/initial-hash

$(GAME_TEST_DIR)/initial-hash: tests/fixture/game-test-fixtures.sh $(FIXTURE_APP) tests/fixture/find-yield.lua \
    tests/fixture/find-uarch-tohost-sd.lua tests/fixture/cartesi-rollup-data.lua
	mkdir -p $(GAME_TEST_DIR)
	$(RECIPE_EMULATOR_ENV) cd $(GAME_TEST_DIR) && FIXTURE_APP=$(FIXTURE_APP) \
	    bash $(CURDIR)/tests/fixture/game-test-fixtures.sh

# The player's own tests, with synthetic state and then against the machine fixture.
test-player: $(GAME_TEST_DIR)/initial-hash
	@$(RECIPE_EMULATOR_ENV) work=$$(mktemp -d); \
	    trap 'cd / && rmdir "$$work" || exit 1' EXIT; \
	    cd "$$work" && lua5.4 $(CURDIR)/tests/player-test.lua
	mkdir -p $(GAME_TEST_DIR)/player-machine
	$(RECIPE_EMULATOR_ENV) cd $(GAME_TEST_DIR)/player-machine && \
	    bash $(CURDIR)/tests/player-machine-test.sh $(GAME_TEST_DIR)
else
test-player: $(FIXTURE_APP)
	$(MAKE) prt-image-exec CONTAINER_COMMAND="make $@ RECIPE_TEST_ENV=yes"
endif

# Lua formatting and linting. Run them inside the PRT image, which has the versions of the tools the
# machine-emulator uses, for example
# make prt-image-exec CONTAINER_COMMAND='make check-format-lua check-lua'. Their settings are in
# .stylua.toml and .luacheckrc. The cache and build directories hold test output, so both tools skip them.
STYLUA=stylua
STYLUA_FLAGS=--respect-ignores

.PHONY: format-lua check-format-lua check-lua
format-lua:
	@$(STYLUA) $(STYLUA_FLAGS) .

check-format-lua:
	@$(STYLUA) $(STYLUA_FLAGS) --check .

check-lua:
	luacheck .

# The tests in two tiers. test, for every commit, runs the Lua checks, the check of Dave's ABIs, the release
# tarball test, the bridge, transaction, proof and player tests, and the smoke demo, in about three minutes.
# test-end-to-end runs the demo with disputes, with a restart and with a reorg, in about ten minutes, for
# changes to persistence or the bridge and before releases. Variables given on the command line, such as PRT_TMPDIR, reach each target.
.PHONY: test test-end-to-end
test:
	$(MAKE) prt-image-exec CONTAINER_COMMAND='make check-format-lua check-lua check-dave-abis'
	$(MAKE) test-release-tarball
	$(MAKE) test-prt-bridge-unit
	$(MAKE) test-tls
	$(MAKE) test-signer
	$(MAKE) test-prt-transactions
	$(MAKE) test-prt-proofs
	$(MAKE) test-player
	$(MAKE) run-prt-bridge PRT_MODE=smoke

test-end-to-end:
	$(MAKE) run-prt-bridge PRT_MODE=disputes
	$(MAKE) run-prt-bridge PRT_MODE=disputes PRT_TEST_RESTART=yes
	$(MAKE) run-prt-bridge PRT_MODE=disputes PRT_TEST_REORG=yes

# Installation assumes only an installed emulator, plus dkjson, LuaSocket, Foundry's cast, and LuaSec for TLS. The
# modules go to the Lua path, and the crisium command runs crisium.lua from there.
PREFIX= /usr
BIN_RUNTIME_PATH= $(PREFIX)/bin
LUA_RUNTIME_PATH= $(PREFIX)/share/lua/5.4
BIN_INSTALL_PATH= $(abspath $(DESTDIR)$(BIN_RUNTIME_PATH))
LUA_INSTALL_PATH= $(abspath $(DESTDIR)$(LUA_RUNTIME_PATH))
INSTALL_FILE= install -m0644
INSTALL_EXEC= install -m0755
CHMOD_EXEC= chmod 0755
CRISIUM_TO_LUA_PATH= \
    src/crisium/version.lua \
    src/crisium/bridge.lua \
    src/crisium/command.lua \
    src/crisium/durable-driver.lua \
    src/crisium/ephemeral-driver.lua \
    src/crisium/epoch.lua \
    src/crisium/errors.lua \
    src/crisium/ethereum.lua \
    src/crisium/log-history.lua \
    src/crisium/player.lua \
    src/crisium/rpc.lua \
    src/crisium/signer.lua \
    src/crisium/transactions.lua \
    src/crisium/transport.lua \
    src/crisium/websocket.lua
# The scripted adversaries, which install-adversaries adds for --player
ADVERSARY_TO_LUA_PATH= \
    src/crisium/adversary/dishonest-player.lua \
    src/crisium/adversary/fabulist.lua \
    src/crisium/adversary/forger.lua \
    src/crisium/adversary/idle.lua \
    src/crisium/adversary/no-rollback.lua \
    src/crisium/adversary/tamperer.lua \
    src/crisium/adversary/vandal.lua
# The ABIs of the Dave contracts crisium reads, from the Dave release dependencies.lock pins, in
# contracts/dave with the layout --dave expects. The crisium command reads the installed copy unless given
# --dave.
DAVE_ABI_DIR= contracts/dave
DAVE_RUNTIME_PATH= $(PREFIX)/share/crisium/dave
DAVE_INSTALL_PATH= $(abspath $(DESTDIR)$(DAVE_RUNTIME_PATH))
DAVE_ABIS= \
    cartesi-rollups/contracts/out/Application.sol/Application.json \
    cartesi-rollups/contracts/out/DaveConsensus.sol/DaveConsensus.json \
    cartesi-rollups/contracts/out/InputBox.sol/InputBox.json \
    prt/contracts/out/MultiLevelTournamentFactory.sol/MultiLevelTournamentFactory.json \
    prt/contracts/out/Tournament.sol/Tournament.json

.PHONY: install install-lua-libs install-bins install-dave-abis install-adversaries
$(BIN_INSTALL_PATH) $(LUA_INSTALL_PATH)/crisium $(LUA_INSTALL_PATH)/crisium/adversary:
	mkdir -m 0755 -p $@

install-lua-libs: $(LUA_INSTALL_PATH)/crisium src/crisium/version.lua
	$(INSTALL_FILE) src/crisium.lua $(LUA_INSTALL_PATH)
	$(INSTALL_FILE) $(CRISIUM_TO_LUA_PATH) $(LUA_INSTALL_PATH)/crisium

install-bins: $(BIN_INSTALL_PATH)
	cat tools/template/crisium.template | sed 's|ARG_LUA_PATH|$(LUA_RUNTIME_PATH)/?.lua|g;s|ARG_LUA_RUNTIME_PATH|$(LUA_RUNTIME_PATH)|g;s|ARG_DAVE_PATH|$(DAVE_RUNTIME_PATH)|g' > $(BIN_INSTALL_PATH)/crisium
	$(CHMOD_EXEC) $(BIN_INSTALL_PATH)/crisium
	$(INSTALL_EXEC) src/crisium-avert.sh $(BIN_INSTALL_PATH)

install-dave-abis:
	for abi in $(DAVE_ABIS); do \
	    mkdir -m 0755 -p $(DAVE_INSTALL_PATH)/$$(dirname $$abi) && \
	    $(INSTALL_FILE) $(DAVE_ABI_DIR)/$$abi $(DAVE_INSTALL_PATH)/$$abi || exit 1; \
	done

install: install-lua-libs install-bins install-dave-abis

install-adversaries: $(LUA_INSTALL_PATH)/crisium/adversary
	$(INSTALL_FILE) $(ADVERSARY_TO_LUA_PATH) $(LUA_INSTALL_PATH)/crisium/adversary

# update-dave-abis writes the ABIs again from the artifacts of a Dave checkout whose contracts are built,
# with jq, after a change to the Dave release in dependencies.lock. check-dave-abis fails when they differ.
# Both read the PRT image's checkout by default, for example
# make prt-image-exec CONTAINER_COMMAND='make update-dave-abis'.
DAVE_BUILD_DIR= /opt/dave

.PHONY: update-dave-abis check-dave-abis
update-dave-abis:
	for abi in $(DAVE_ABIS); do \
	    mkdir -p $(DAVE_ABI_DIR)/$$(dirname $$abi) && \
	    jq '{abi}' $(DAVE_BUILD_DIR)/$$abi > $(DAVE_ABI_DIR)/$$abi || exit 1; \
	done

check-dave-abis:
	directory=$$(mktemp -d) && \
	$(MAKE) -s update-dave-abis DAVE_ABI_DIR=$$directory && \
	diff -r $(DAVE_ABI_DIR) $$directory; \
	status=$$?; rm -rf $$directory; exit $$status

# The release tarball, the tree make install and make install-adversaries stage under /usr, with its
# SHA-256 checksum next to it. Owners, modes and times are fixed, so the same sources make the same
# tarball. It needs GNU tar, so make it in the PRT image, for example
# make prt-image-exec CONTAINER_COMMAND='make release-tarball'. test-release-tarball makes it there and
# checks it in a fresh container of the PRT image.
RELEASE_DIR= build/release
RELEASE_TARBALL= build/crisium.tar.gz

.PHONY: release-tarball test-release-tarball
release-tarball:
	rm -rf $(RELEASE_DIR)
	$(MAKE) install install-adversaries DESTDIR=$(abspath $(RELEASE_DIR)) PREFIX=/usr
	tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=go-w,a+rX \
	    -C $(RELEASE_DIR) -cf - usr | gzip -n > $(RELEASE_TARBALL)
	cd $(dir $(RELEASE_TARBALL)) && sha256sum $(notdir $(RELEASE_TARBALL)) > $(notdir $(RELEASE_TARBALL)).sha256

test-release-tarball:
	$(MAKE) prt-image-exec CONTAINER_COMMAND='make release-tarball'
	docker run --rm $(DOCKER_PLATFORM) --entrypoint bash -v "$(CURDIR):/work:ro" -w /work \
	    $(PRT_IMAGE):$(TAG) tests/release-test.sh $(RELEASE_TARBALL) $(CRISIUM_VERSION)

.PHONY: version
version:
	@echo $(CRISIUM_VERSION)

src/crisium/version.lua: tools/template/version.lua.template Makefile
	sed "s|CRISIUM_VERSION_MAJOR|$(CRISIUM_VERSION_MAJOR)|g;s|CRISIUM_VERSION_MINOR|$(CRISIUM_VERSION_MINOR)|g;s|CRISIUM_VERSION_PATCH|$(CRISIUM_VERSION_PATCH)|g;s|CRISIUM_VERSION_LABEL|$(CRISIUM_VERSION_LABEL)|g" $< > $@

# Also removes the fixture application's build and the generated version module
clean:
	rm -rf cache
	rm -rf build
	rm -f src/crisium/version.lua
