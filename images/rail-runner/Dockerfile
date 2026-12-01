# syntax=docker/dockerfile:1

# ghcr.io/dish-books/rail-runner: rail-runner and the pinned Claude Code CLI, at /usr/local/bin, and nothing else.
# It is only ever copied from. A project's sandbox image takes both with
#
#   COPY --from=ghcr.io/dish-books/rail-runner:<tag> /usr/local/bin/ /usr/local/bin/
#
# and images/rail takes claude from it. linux/arm64 only, for GKE's C4A nodes. Built from the repo root:
#
#   docker buildx build --platform linux/arm64 -f images/rail-runner/Dockerfile .
#
# claude is a glibc build, so the image that copies it needs glibc (Debian, Ubuntu; not Alpine).

# Keep in step with mise.toml.
ARG GO_IMAGE="golang:1.27.4-trixie"
ARG DEBIAN_IMAGE="debian:trixie-20261123-slim"

# ------------------------------------------------------------------------------
# rail-runner
# ------------------------------------------------------------------------------
FROM ${GO_IMAGE} AS runner-build

WORKDIR /runner
COPY runner/go.mod runner/go.sum ./
RUN go mod download
COPY runner ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o /out/rail-runner .

# ------------------------------------------------------------------------------
# Claude Code
# ------------------------------------------------------------------------------
FROM ${DEBIAN_IMAGE} AS claude

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
  && rm -rf /var/lib/apt/lists/*

# Pinned: the layer is cached and the sandboxes run it with the auto-updater off, so the version only moves when this
# does. Bump it to pick up a new model. The installer leaves ~/.local/bin/claude as a symlink into
# ~/.local/share/claude/versions; the binary it points at is what ships.
ARG CLAUDE_CODE_VERSION=2.1.332
RUN curl -fsSL https://claude.ai/install.sh | bash -s -- "${CLAUDE_CODE_VERSION}" \
  && install -D -m 755 "$(readlink -f /root/.local/bin/claude)" /out/claude \
  && /out/claude --version | grep -F "${CLAUDE_CODE_VERSION}"

# ------------------------------------------------------------------------------
# The image
# ------------------------------------------------------------------------------
FROM scratch

ARG REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/Dish-Books/rail" \
      org.opencontainers.image.description="rail-runner and the Claude Code CLI, to copy into a sandbox image" \
      org.opencontainers.image.revision="${REVISION}"

COPY --from=runner-build /out/rail-runner /usr/local/bin/rail-runner
COPY --from=claude /out/claude /usr/local/bin/claude
