NAME       := diff-pretty

# Builds use Forge when it is on PATH (the buildlib forge tool installs it),
# and plain cargo otherwise.
CARGO ?= $(if $(shell command -v forge 2>/dev/null),forge,cargo)
HOST       := $(shell rustc -vV | awk '/^host:/ {print $$2}')
TARGET     ?= $(subst -unknown-linux-gnu,-unknown-linux-musl,$(HOST))
TARGET_ENV := $(shell printf '%s' "$(TARGET)" | tr '[:lower:]-' '[:upper:]_')
CARGO_CMD  := $(if $(findstring -linux-musl,$(TARGET)),$(shell command -v musl-cargo 2>/dev/null || printf cargo),cargo)
comma      := ,
# Setting RUSTFLAGS replaces the target rustflags from .cargo/config.toml, so the
# macOS unused-dylib link argument is repeated for release builds.
RELEASE_RUSTFLAGS := -Zlocation-detail=none -Zunstable-options -Cpanic=immediate-abort $(if $(findstring apple-darwin,$(TARGET)),-Clink-arg=-Wl$(comma)-dead_strip_dylibs)
cargo = $(if $(findstring -linux-musl,$(TARGET)),,$(if $(filter release-static test,$(1)),CARGO_TARGET_$(TARGET_ENV)_LINKER=clang ,)$(if $(filter release-static,$(1)),RUSTFLAGS="$(RELEASE_RUSTFLAGS)")) MUSL_TARGET="$(TARGET)" MUSL_BUILD_MODE="$(1)" $(if $(filter release-static,$(1)),$(CARGO_CMD),$(CARGO))

RUSTYBENCH  ?= cargo run --quiet --manifest-path ../rustybench/Cargo.toml --

.PHONY: build test test-ci lint coverage release verify-release install
.PHONY: scrl bench bench-check bench-list bench-baseline bench-diff

build:
	$(call cargo,dev) build

test:
	python3 -B benches/test_driver.py
	$(CARGO) test --workspace --release

test-ci:
	$(call cargo,test) test --quiet --release

lint:
	CARGO_BUILD_WARNINGS=deny $(CARGO) check --all-targets --all-features

coverage:
	cargo llvm-cov --workspace --branch --html --output-dir .work/coverage
	cargo llvm-cov report --workspace --branch --summary-only

release:
	$(call cargo,release-static) clean -p $(NAME) --profile dist --target $(TARGET)
	$(call cargo,release-static) build --profile dist \
	  -Z build-std=std \
	  -Z build-std-features= \
	  --target $(TARGET)

verify-release:
	@test -f "target/$(TARGET)/dist/$(NAME)"
	@if echo "$(TARGET)" | grep -q -- '-linux-musl$$'; then \
		command -v readelf >/dev/null || { echo 'readelf is required for release verification'; exit 1; }; \
		file "target/$(TARGET)/dist/$(NAME)" | grep -Eq 'static-pie linked|statically linked' || { echo 'release is not statically linked'; exit 1; }; \
		file "target/$(TARGET)/dist/$(NAME)" | grep -q 'stripped' || { echo 'release is not stripped'; exit 1; }; \
		! readelf -l "target/$(TARGET)/dist/$(NAME)" | grep -q INTERP || { echo 'release has a dynamic ELF interpreter'; exit 1; }; \
		! readelf -d "target/$(TARGET)/dist/$(NAME)" | grep -q NEEDED || { echo 'release has dynamic dependencies'; exit 1; }; \
	else \
		echo "Skipping ELF checks for $(TARGET)"; \
	fi

install: release
	cp target/$(TARGET)/dist/$(NAME) ~/.local/bin/$(NAME)
	@if test "$$(uname -s)" = Darwin; then \
		codesign -fs - ~/.local/bin/$(NAME); \
	fi

scrl:
	$(CARGO) build --release -p scrl

bench:
	@python3 -B benches/driver.py $(BENCH_ARGS)

bench-check:
	@python3 -B benches/driver.py --check $(BENCH_ARGS)

bench-list:
	@python3 -B benches/driver.py --list

# Run the curated rustybench suite and persist a host baseline (see benches/bench.rs
# for what is measured and why).
bench-baseline:
	@$(RUSTYBENCH) baseline --root "$(CURDIR)" --baseline "$(CURDIR)/benches/baseline.json" -- cargo bench --bench bench

# Compare a candidate baseline against the persisted host baseline.
# Usage: make bench-diff AFTER=path/to/baseline.json
bench-diff:
	@BASELINE="$(CURDIR)/benches/baseline.json"; \
	test -f "$$BASELINE" || { echo "no baseline yet; run 'make bench-baseline' first" >&2; exit 1; }; \
	$(RUSTYBENCH) diff "$$BASELINE" "$(AFTER)"

# BASE must name the target branch or its merge base; SHARD is one CI partition.
.PHONY: mutants-diff mutants-gate-test
export BASE SHARD
mutants-diff:
	@test -n "$$BASE" && test -n "$$SHARD" || { echo 'BASE and SHARD are required' >&2; exit 2; }
	python3 -B scripts/mutants_gate.py "$$BASE" --shard "$$SHARD"

mutants-gate-test:
	python3 -B -m unittest discover -s scripts -p test_mutants_gate.py

.PHONY: clean
clean:
	@if test -L ./target || { test -e ./target && ! test -d ./target; }; then \
	  printf '%s\n' 'make clean: ./target must be a local build directory' >&2; exit 1; \
	fi
	rm -rf -- ./target
