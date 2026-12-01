# syntax=docker/dockerfile:1

ARG ELIXIR_IMAGE="hexpm/elixir:1.20.5-erlang-29.1.3-debian-trixie-20261123-slim"
ARG DEBIAN_IMAGE="debian:trixie-20261123-slim"
ARG RUNNER_IMAGE="ghcr.io/dish-books/rail-runner:main"

FROM ${RUNNER_IMAGE} AS rail-runner

FROM ${ELIXIR_IMAGE} AS build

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

FROM ${DEBIAN_IMAGE}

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
