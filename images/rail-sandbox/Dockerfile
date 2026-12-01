# syntax=docker/dockerfile:1

# ghcr.io/dish-books/rail-sandbox: the sandbox of the Rail project itself, the pod a Rail task's agents, setup and CI
# work in. linux/arm64 only, for GKE's C4A nodes. It holds the toolchain mise.toml names, rail-runner and claude, and
# a checkout of the commit it was built from at /workspace, .git included, with its deps fetched, dev and test
# compiled and assets/node_modules installed, so a task starts from a warm tree. Chrome runs in a container of its
# own and Postgres in a pgvector/pgvector:pg17-trixie sidecar; there is no Rail release here.
#
# The build context is the repo root with its .git, so the ignore file is this Dockerfile's own
# (Dockerfile.dockerignore beside it), not the root .dockerignore. From a full clone (not a git worktree, whose .git
# is only a pointer):
#
#   docker buildx build --platform linux/arm64 -f images/rail-sandbox/Dockerfile .

ARG DEBIAN_IMAGE="debian:trixie-20261123-slim"
# Where rail-runner and claude come from. The images workflow points this stage at the rail-runner it built in the
# same run.
ARG RUNNER_IMAGE="ghcr.io/dish-books/rail-runner:main"

FROM ${RUNNER_IMAGE} AS rail-runner

FROM ${DEBIAN_IMAGE}

# The build tools let mise compile Erlang (kerl wants ps too); python because agents reach for it to script whatever the shell makes
# awkward. The Postgres client is the sidecar's major version, because pg_dump must match it.
RUN apt-get update -y && apt-get install -y --no-install-recommends \
    autoconf \
    bash \
    build-essential \
    ca-certificates \
    curl \
    git \
    inotify-tools \
    jq \
    libncurses-dev \
    libssl-dev \
    locales \
    m4 \
    openssh-client \
    postgresql-client-17 \
    procps \
    python-is-python3 \
    python3 \
    rsync \
    unzip \
    xz-utils \
  && sed -i -e 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
  && locale-gen \
  && rm -rf /var/lib/apt/lists/*

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

RUN groupadd -g 1000 rail && \
    useradd -u 1000 -g rail -m -s /bin/bash rail

COPY --from=rail-runner /usr/local/bin/ /usr/local/bin/
ENV DISABLE_AUTOUPDATER=1

# ------------------------------------------------------------------------------
# Toolchain
# ------------------------------------------------------------------------------
# mise, pinned, at /usr/local/bin. Its tools live in /opt/mise rather than under the home folder, so they are still
# there when a pod mounts a volume over /home/rail; rail owns it, so a task that bumps a version can install it.
ARG MISE_VERSION=v2026.12.0
RUN curl -fsSL https://mise.run | MISE_VERSION="${MISE_VERSION}" MISE_INSTALL_PATH=/usr/local/bin/mise sh \
  && mkdir -p /opt/mise /etc/mise /workspace \
  && chown rail:rail /opt/mise /workspace \
  && echo 'export PATH="/opt/mise/shims:$PATH"' > /etc/profile.d/mise.sh

# The shims on PATH; /etc/profile.d/mise.sh puts them back for a login shell, whose /etc/profile resets PATH.
ENV MISE_DATA_DIR=/opt/mise
ENV MISE_TRUSTED_CONFIG_PATHS=/workspace
ENV PATH=/opt/mise/shims:$PATH

# mise.toml's [tools], as the system config: the shims then work in any folder, not only under /workspace, and this
# layer only rebuilds when mise.toml does.
COPY mise.toml /tmp/mise.toml
RUN awk '/^\[/ { tools = ($0 == "[tools]") } tools' /tmp/mise.toml > /etc/mise/config.toml \
  && rm /tmp/mise.toml

USER rail
WORKDIR /workspace

# Erlang is compiled from source; it is the slow step.
RUN KERL_BUILD_DOCS=no \
    KERL_CONFIGURE_OPTIONS="--without-javac --without-wx --without-odbc" \
    MAKEFLAGS="-j$(nproc)" \
    mise install \
  && mise ls \
  && mix local.hex --force \
  && mix local.rebar --force \
  && rm -rf /home/rail/.cache/mise

# ------------------------------------------------------------------------------
# The checkout
# ------------------------------------------------------------------------------
# Deps and node_modules first, from the files that pin them, so a commit that changes neither reuses these layers.
COPY --chown=rail:rail mix.exs mix.lock ./
COPY --chown=rail:rail config config
COPY --chown=rail:rail credo credo
RUN mix deps.get \
  && MIX_ENV=dev mix deps.compile \
  && MIX_ENV=test mix deps.compile

COPY --chown=rail:rail assets/package.json assets/pnpm-lock.yaml assets/
RUN cd assets && pnpm install --frozen-lockfile

# The whole tree, .git included. The checkout must come out clean: a file the ignore file left out by mistake would
# show as deleted. Then the app itself, dev and test, and the tailwind and esbuild binaries `mix setup` fetches.
# `mise install` here runs mise.toml's postinstall hook, which installs the pre-push hook into .git/hooks.
COPY --chown=rail:rail . /workspace
RUN git config --local --unset-all http.https://github.com/.extraheader || true; \
    if grep -qi authorization .git/config; then echo ".git/config carries a credential" >&2; exit 1; fi \
  && if [ -n "$(git status --porcelain)" ]; then git status >&2; exit 1; fi \
  && MIX_ENV=dev mix compile \
  && MIX_ENV=test mix compile \
  && mix tailwind.install --if-missing \
  && mix esbuild.install --if-missing \
  && mise install \
  && if [ -n "$(git status --porcelain)" ]; then git status >&2; exit 1; fi

ARG REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/Dish-Books/rail" \
      org.opencontainers.image.description="The sandbox of the Rail project, with its checkout at /workspace" \
      org.opencontainers.image.revision="${REVISION}"
