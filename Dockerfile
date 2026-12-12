# Each repository crisium is built with comes from the release dependencies.lock pins, or with its
# _SOURCE argument set to checkout, from a checkout. The machine-emulator comes as its Debian package, a
# checkout's from the image its make build-debian-package left in MACHINE_EMULATOR_PACKAGE_IMAGE. A
# machine-solidity-step checkout is the src directory given as the machine-solidity-step build context,
# and a dave checkout, with its submodules, is the dave build context.
ARG MACHINE_EMULATOR_SOURCE=release
ARG MACHINE_EMULATOR_PACKAGE_IMAGE=cartesi/machine-emulator:devel.deb
ARG MACHINE_SOLIDITY_STEP_SOURCE=release
ARG DAVE_SOURCE=release
ARG DEBIAN_BASE=debian:trixie-20250811-slim
FROM ghcr.io/foundry-rs/foundry:v1.5.1 AS foundry

FROM scratch AS machine-solidity-step

FROM scratch AS dave

FROM ${DEBIAN_BASE} AS machine-emulator-release
ARG TARGETARCH
ARG MACHINE_EMULATOR_TAG
ARG MACHINE_EMULATOR_DEB_AMD64_SHA256
ARG MACHINE_EMULATOR_DEB_ARM64_SHA256
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl && \
    rm -rf /var/lib/apt/lists/* && \
    case "$TARGETARCH" in \
      amd64) sha256=$MACHINE_EMULATOR_DEB_AMD64_SHA256 ;; \
      arm64) sha256=$MACHINE_EMULATOR_DEB_ARM64_SHA256 ;; \
      *) exit 1 ;; esac && \
    curl -fsSL -o /machine-emulator.deb \
        "https://github.com/cartesi/machine-emulator/releases/download/$MACHINE_EMULATOR_TAG/machine-emulator_$TARGETARCH.deb" && \
    echo "$sha256  /machine-emulator.deb" | sha256sum -c -

FROM ${MACHINE_EMULATOR_PACKAGE_IMAGE} AS machine-emulator-checkout
ARG TARGETARCH
RUN cp /usr/src/emulator/machine-emulator_${TARGETARCH}.deb /machine-emulator.deb

FROM machine-emulator-${MACHINE_EMULATOR_SOURCE} AS machine-emulator-package

# The emulator and the Lua libraries crisium uses, and the tools that compile the fixture application
# and format and lint the Lua, at the versions the machine-emulator's toolchain image uses.
FROM ${DEBIAN_BASE} AS emulator
COPY --from=machine-emulator-package /machine-emulator.deb /tmp/machine-emulator.deb
RUN apt-get update && apt-get install -y --no-install-recommends \
    /tmp/machine-emulator.deb lua-dkjson lua-socket lua-sec make \
    ca-certificates gcc-riscv64-unknown-elf=14.2.0+19 lua-check unzip wget && \
    rm -rf /var/lib/apt/lists/* /tmp/machine-emulator.deb
RUN case "$(uname -m)" in \
      aarch64) stylua_sha=376b675766bc0b9261b2b82c8d0f624c7e5f78e83bd8490330e0bf3d8f770ad7 ;; \
      x86_64) stylua_sha=28eddb9257bf85b20b1c337e536b7a3d16ba308863f067d447c1f4d24c6dec64 ;; \
      *) exit 1 ;; esac && \
    wget -q -O /tmp/stylua.zip "https://github.com/JohnnyMorganz/StyLua/releases/download/v0.20.0/stylua-linux-$(uname -m).zip" && \
    echo "$stylua_sha  /tmp/stylua.zip" | sha256sum -c - && \
    unzip -q /tmp/stylua.zip -d /usr/local/bin && rm /tmp/stylua.zip

FROM emulator AS tools
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl git jq && rm -rf /var/lib/apt/lists/*
# Match Dave's CI tool version; Debian's just predates stable script recipes.
RUN case "$(uname -m)" in \
      aarch64) just_sha=f225044a81adea6e0b3a8b9370aaf374e6af76c8735ae263ac993df55fd137ec ;; \
      x86_64) just_sha=45b548094283cb9739af8f13273b8cddeee869f5b4ef2bb631b1f311cb566155 ;; \
      *) exit 1 ;; esac && \
    wget -q -O /tmp/just.tar.gz "https://github.com/casey/just/releases/download/1.57.0/just-1.57.0-$(uname -m)-unknown-linux-musl.tar.gz" && \
    echo "$just_sha  /tmp/just.tar.gz" | sha256sum -c - && \
    tar -xzf /tmp/just.tar.gz -C /usr/local/bin just && rm /tmp/just.tar.gz
COPY --from=foundry /usr/local/bin/forge /usr/local/bin/cast /usr/local/bin/anvil /usr/local/bin/
ENV GIT_CONFIG_GLOBAL=/dev/null
WORKDIR /opt/dave
ENTRYPOINT []

FROM tools AS machine-solidity-step-release
ARG MACHINE_SOLIDITY_STEP_TAG
ARG MACHINE_SOLIDITY_STEP_COMMIT
RUN git init /tmp/machine-solidity-step && cd /tmp/machine-solidity-step && \
    git fetch --depth 1 https://github.com/cartesi/machine-solidity-step.git \
        "refs/tags/$MACHINE_SOLIDITY_STEP_TAG" && \
    test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "$MACHINE_SOLIDITY_STEP_COMMIT" && \
    git checkout --detach FETCH_HEAD && mv src /machine-solidity-step && \
    cd / && rm -rf /tmp/machine-solidity-step

FROM tools AS machine-solidity-step-checkout
COPY --from=machine-solidity-step / /machine-solidity-step/

FROM machine-solidity-step-${MACHINE_SOLIDITY_STEP_SOURCE} AS machine-solidity-step-source

FROM tools AS dave-release
ARG DAVE_TAG
ARG DAVE_COMMIT
RUN git init /dave && cd /dave && \
    git fetch --depth 1 https://github.com/cartesi/dave.git "refs/tags/$DAVE_TAG" && \
    test "$(git rev-parse 'FETCH_HEAD^{commit}')" = "$DAVE_COMMIT" && \
    git checkout --detach FETCH_HEAD && git submodule update --init machine/step

FROM tools AS dave-checkout
COPY --from=dave / /dave/

FROM dave-${DAVE_SOURCE} AS dave-source

# Dave's contracts, built against the machine-solidity-step sources in place of the step Dave pins.
FROM tools AS contracts
COPY --from=dave-source /dave /opt/dave
COPY --from=machine-solidity-step-source /machine-solidity-step /tmp/machine-solidity-step/
RUN rm -rf machine/step/src && cp -R /tmp/machine-solidity-step machine/step/src && \
    rm -rf /tmp/machine-solidity-step && \
    just prt-contracts::install-deps && just rollups-contracts::install-deps
COPY contracts/prt-contracts.patch /tmp/prt-contracts.patch
RUN git apply --check /tmp/prt-contracts.patch && git apply /tmp/prt-contracts.patch && \
    git add prt/contracts && \
    git -c user.name='PRT recipe build' -c user.email='prt-recipe@localhost' \
        commit -m 'Apply the local-chain recipe geometry' && \
    just install-solc && just build-smart-contracts

# The fixture application.
FROM emulator AS fixture-app
COPY Makefile dependencies.lock /opt/prt/
COPY tests/fixture /opt/prt/tests/fixture
RUN make -C /opt/prt fixture-app-data fixture-app-compile

FROM contracts AS runtime
COPY Makefile dependencies.lock /opt/prt/
COPY src /opt/prt/src
COPY tests /opt/prt/tests
COPY tools /opt/prt/tools
COPY --from=fixture-app /opt/prt/build/fixture/app.bin /opt/prt/build/fixture/app.bin
ENV PRT_OUTPUT_DIR=/work
RUN make -C /opt/prt src/crisium/version.lua && make -C /opt/prt RECIPE_TEST_ENV=yes prt-demo-fixture
WORKDIR /work
ENTRYPOINT ["bash", "/opt/prt/tests/demo.sh"]
CMD ["disputes"]
