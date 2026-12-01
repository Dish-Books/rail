# syntax=docker/dockerfile:1

# ghcr.io/dish-books/rail: the production Rail service, linux/arm64 only, for GKE's C4A nodes. Built from the repo
# root:
#
#   docker buildx build --platform linux/arm64 -f images/rail/Dockerfile .
#
# It runs the Elixir release and what the release itself shells out to, nothing more: agents, setup and CI run in
# their task's sandbox pod, Chrome in a container of its own.

ARG ELIXIR_IMAGE="hexpm/elixir:1.20.5-erlang-29.1.3-debian-trixie-20261123-slim"
ARG DEBIAN_IMAGE="debian:trixie-20261123-slim"
# Where claude comes from. The images workflow points this stage at the rail-runner it built in the same run.
ARG RUNNER_IMAGE="ghcr.io/dish-books/rail-runner:main"

FROM ${RUNNER_IMAGE} AS rail-runner

# ------------------------------------------------------------------------------
# Build
# ------------------------------------------------------------------------------
FROM ${ELIXIR_IMAGE} AS build

# Keep in step with mise.toml.
ARG PNPM_VERSION=12.23.0

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    git \
    nodejs \
    npm \
  && npm install -g "pnpm@${PNPM_VERSION}" \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

ENV MIX_ENV=prod

RUN mix local.hex --force && \
    mix local.rebar --force

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

COPY priv priv
COPY assets assets
COPY lib lib

RUN mix assets.deploy

COPY config/runtime.exs config/
RUN mix compile

RUN mix release rail

# ------------------------------------------------------------------------------
# The image
# ------------------------------------------------------------------------------
FROM ${DEBIAN_IMAGE}

# git and ssh-keygen for commits, their signatures and certificates; ffmpeg encodes demos. The rest is the release's
# own runtime: ERTS links libstdc++, ncurses and OpenSSL.
RUN apt-get update -y && apt-get install -y --no-install-recommends \
    ca-certificates \
    ffmpeg \
    git \
    libncurses6 \
    libstdc++6 \
    locales \
    openssh-client \
    openssl \
  && sed -i -e 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
  && locale-gen \
  && rm -rf /var/lib/apt/lists/*

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

RUN groupadd -g 1000 rail && \
    useradd -u 1000 -g rail -m -s /bin/bash rail

# Rail runs claude only for account login, token refresh and the usage probe; agents run their sandbox's own.
COPY --from=rail-runner /usr/local/bin/claude /usr/local/bin/claude
ENV DISABLE_AUTOUPDATER=1

WORKDIR /app
RUN chown rail:rail /app
USER rail

COPY --from=build --chown=rail:rail /app/_build/prod/rel/rail ./

ENV PHX_SERVER=true
ENV PORT=4000
ENV MIX_ENV=prod

EXPOSE 4000

ARG REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/Dish-Books/rail" \
      org.opencontainers.image.description="Rail" \
      org.opencontainers.image.revision="${REVISION}"

ENTRYPOINT ["/app/bin/rail"]
CMD ["start"]
