# rail-host: see README.md and docs/mac-host.md.
GO ?= go
VERSION ?= $(shell git describe --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)

.PHONY: build test clean

# dist/darwin-arm64/rail-host, for the Mac mini.
build:
	CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o dist/darwin-arm64/rail-host .

# The CI lane: gofmt, vet, race tests with coverage held at 100%.
test:
	@out=$$(gofmt -l .); if [ -n "$$out" ]; then echo "gofmt -l:"; echo "$$out"; exit 1; fi
	$(GO) vet ./...
	./coverage.sh

clean:
	rm -rf ./dist cover.out
