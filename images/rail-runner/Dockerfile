# syntax=docker/dockerfile:1

ARG GO_IMAGE="golang:1.27.4-trixie"
ARG DEBIAN_IMAGE="debian:trixie-20261123-slim"

FROM ${GO_IMAGE} AS runner-build

WORKDIR /runner
COPY runner/go.mod runner/go.sum ./
RUN go mod download
COPY runner ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o /out/rail-runner .

FROM ${DEBIAN_IMAGE} AS claude

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
  && rm -rf /var/lib/apt/lists/*

ARG CLAUDE_CODE_VERSION=2.1.332
RUN curl -fsSL https://claude.ai/install.sh | bash -s -- "${CLAUDE_CODE_VERSION}" \
  && install -D -m 755 "$(readlink -f /root/.local/bin/claude)" /out/claude \
  && /out/claude --version | grep -F "${CLAUDE_CODE_VERSION}"

FROM scratch

ARG REVISION=unknown
LABEL org.opencontainers.image.source="https://github.com/Dish-Books/rail" \
      org.opencontainers.image.description="rail-runner and the Claude Code CLI, to copy into a sandbox image" \
      org.opencontainers.image.revision="${REVISION}"

COPY --from=runner-build /out/rail-runner /usr/local/bin/rail-runner
COPY --from=claude /out/claude /usr/local/bin/claude
