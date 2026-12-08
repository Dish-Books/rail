# syntax=docker/dockerfile:1

ARG DEBIAN_IMAGE="debian:trixie-20261123-slim"
ARG RUNNER_IMAGE="ghcr.io/dish-books/rail-runner:main"

FROM ${RUNNER_IMAGE} AS rail-runner

FROM ${DEBIAN_IMAGE}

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
ENV PGHOST=localhost
ENV PGUSER=postgres
ENV PGPASSWORD=postgres

RUN groupadd -g 1000 rail && \
    useradd -u 1000 -g rail -m -s /bin/bash rail

ENV DISABLE_AUTOUPDATER=1

# Google's modern-web-guidance Claude plugin, for Rail runs only; .rail/prompts name its skill.
ARG MODERN_WEB_GUIDANCE_REF=583b65a74d801452949eee62242c1e432b804b1e
RUN git init -q /opt/modern-web-guidance \
  && git -C /opt/modern-web-guidance fetch -q --depth 1 https://github.com/GoogleChrome/modern-web-guidance "${MODERN_WEB_GUIDANCE_REF}" \
  && git -C /opt/modern-web-guidance checkout -q FETCH_HEAD \
  && rm -rf /opt/modern-web-guidance/.git
ENV CLAUDE_CODE_PLUGIN_DIRS=/opt/modern-web-guidance

ARG MISE_VERSION=v2026.12.5
RUN curl -fsSL https://mise.run | MISE_VERSION="${MISE_VERSION}" MISE_INSTALL_PATH=/usr/local/bin/mise sh \
  && mkdir -p /opt/mise /etc/mise /workspace \
  && chown rail:rail /opt/mise /workspace \
  && echo 'export PATH="/opt/mise/shims:$PATH"' > /etc/profile.d/mise.sh

ENV MISE_DATA_DIR=/opt/mise
ENV MISE_TRUSTED_CONFIG_PATHS=/workspace
ENV PATH=/opt/mise/shims:$PATH

COPY mise.toml /tmp/mise.toml
RUN awk '/^\[/ { tools = ($0 == "[tools]") } tools' /tmp/mise.toml > /etc/mise/config.toml \
  && rm /tmp/mise.toml

USER rail
WORKDIR /workspace

RUN KERL_BUILD_DOCS=no \
    KERL_CONFIGURE_OPTIONS="--without-javac --without-wx --without-odbc" \
    MAKEFLAGS="-j$(nproc)" \
    mise install \
  && mise ls \
  && mix local.hex --force \
  && mix local.rebar --force \
  && rm -rf /home/rail/.cache/mise

COPY --from=rail-runner /usr/local/bin/ /usr/local/bin/

COPY --chown=rail:rail mix.exs mix.lock ./
COPY --chown=rail:rail config config
COPY --chown=rail:rail credo credo
RUN mix deps.get \
  && MIX_ENV=dev mix deps.compile \
  && MIX_ENV=test mix deps.compile

COPY --chown=rail:rail assets/package.json assets/pnpm-lock.yaml assets/
RUN cd assets && pnpm install --frozen-lockfile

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
