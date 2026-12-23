# Copyright © 2026 Michael Shields
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

.DEFAULT_GOAL := setup

BUN_FMT = $(BUN) fmt --no-config --no-error-on-unmatched-pattern
DOCS = "**/*.md" "**/*.json" "**/*.json5" "**/*.yaml" "**/*.yml" "**/*.toml" "**/*.html"
TEST_BROKER_REVISION = 99fa50f30e325609394c324c8ff71cfbbe95d8ab
TEST_BROKER_SOURCE = .build/mosquitto-source
TEST_BROKER_BUILD = .build/mosquitto-build
TEST_PATH = $(abspath $(TEST_BROKER_BUILD)/src):$(PATH)
IMAGE ?= tuya-mqtt:test
NODE ?= node
HOBOKEN_SOURCE ?=
IMAGE_PLATFORM ?= linux/$(shell uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')
REVISION ?= $(shell git rev-parse HEAD)
# Computed on first use and then fixed, so a check and the build it guards see the
# same value; a plain assignment, so only the command line can set it, not the
# environment.
VERSION = $(eval VERSION := $$(shell ./scripts/gitcalver.sh --dirty -dev))$(VERSION)
SOURCE_DATE_EPOCH ?= $(shell git show -s --format=%ct HEAD)
CRANE_VERSION = 0.22.1
CRANE_SHA256_arm64 = 898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110
CRANE_SHA256_x86_64 = 0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0
CRANE_ARCH = $(shell uname -m | sed 's/aarch64/arm64/')
export REVISION

# package.json pins Bun as its platform builds. Recipes run this machine's as
# $(BUN) because GNU Make 3.81, which macOS ships, finds a recipe's command on
# the PATH it started with; the scripts that recipes run get the exported PATH.
BUN_BUILD := bun-$(shell uname -sm | LC_ALL=C tr 'A-Z ' 'a-z-' | sed 's/arm64/aarch64/; s/x86_64/x64/')
BUN := $(CURDIR)/node_modules/@oven/$(BUN_BUILD)/bin/bun
BUN_VERSION := $(or $(shell sed -n 's/.*"@oven\/$(BUN_BUILD)":[[:space:]]*"\([^"]*\)".*/\1/p' package.json),none)
export PATH := $(dir $(BUN)):$(PATH)

# Every target that runs Bun depends on bun-install, which runs on every make:
# bun install finds what is out of date and changes nothing otherwise. bun.lock
# is a prerequisite because, with no lockfile, bun install --frozen-lockfile
# installs whatever it resolves and succeeds. CI bootstraps from packageManager,
# so it must equal the pinned version. The install runs the pinned build when it
# is current and otherwise a Bun from outside node_modules, since the build it
# replaces may be broken or too old to read bun.lock. Its report goes to stderr
# so that stdout carries only the output of the targets that depend on it. bun
# install only warns when a download fails and keeps an older build, so the
# version is checked afterwards. The recipe deletes nothing in node_modules,
# since another make's install may be writing the build.
.PHONY: bun-install
bun-install: bun.lock
	@grep -q '"packageManager":[[:space:]]*"bun@$(BUN_VERSION)"' package.json || { echo "package.json must pin @oven/$(BUN_BUILD) and set packageManager to bun@ that version." >&2; exit 1; }
	@if test "$$($(BUN) --version 2>/dev/null)" = "$(BUN_VERSION)"; then $(BUN) install --frozen-lockfile >&2; else PATH='$(subst ','\'',$(subst $(dir $(BUN)):,,$(PATH)))' bun install --frozen-lockfile >&2; fi
	@test "$$($(BUN) --version 2>/dev/null)" = "$(BUN_VERSION)" || { echo "bun install did not install Bun $(BUN_VERSION) at $(BUN). Remove node_modules/@oven/$(BUN_BUILD)/package.json and run make again; if that fails, run bun pm cache rm first." >&2; exit 1; }

.PHONY: setup build run fmt lint test integration homekit test-broker test-broker-deps image test-image image-export release-tools release

setup: bun-install
	uv sync --frozen
	$(BUN) x --no-install lefthook install

build:
	uv build

run:
	uv run --frozen tuya-mqtt run --config config.json

fmt: bun-install
	uv run --frozen ruff check --fix .
	uv run --frozen ruff format .
	$(BUN_FMT) $(DOCS)

lint: bun-install actions-lock-verify-local
	uv run --frozen ruff format --check .
	uv run --frozen ruff check .
	uv run --frozen ty check src
	$(BUN_FMT) --check $(DOCS)
	uv run --frozen zizmor --offline --persona pedantic --strict-collection .

test: bun-install
	PATH="$(TEST_PATH)" uv run --frozen pytest --cov --cov-branch --cov-report=term-missing

integration:
	PATH="$(TEST_PATH)" uv run --frozen pytest -m integration

homekit:
	test -x "$(abspath $(TEST_BROKER_BUILD)/src/mosquitto)"
	PATH="$(TEST_PATH)" HOBOKEN_SOURCE="$(HOBOKEN_SOURCE)" NODE="$(NODE)" uv run --frozen python -m pytest -p tests.conftest qualification

image:
	test -n "$(VERSION)"
	docker buildx build --network host --platform "$(IMAGE_PLATFORM)" --provenance=false --build-arg REVISION="$(REVISION)" --build-arg VERSION="$(VERSION)" --build-arg SOURCE_DATE_EPOCH="$(SOURCE_DATE_EPOCH)" --output type=docker,rewrite-timestamp=true --tag "$(IMAGE)" .

test-image:
	test -n "$(VERSION)"
	PATH="$(TEST_PATH)" TUCSON_IMAGE="$(IMAGE)" TUCSON_REVISION="$(REVISION)" TUCSON_VERSION="$(VERSION)" TUCSON_PLATFORM="$(IMAGE_PLATFORM)" uv run --frozen python -m pytest -p tests.broker -p tests.tcp image

image-export:
	mkdir -p .build/images
	docker image save --output ".build/images/$(subst linux/,,$(IMAGE_PLATFORM)).tar" "$(IMAGE)"

release-tools:
	mkdir -p .build/tools
	curl --fail --silent --show-error --location "https://github.com/google/go-containerregistry/releases/download/v$(CRANE_VERSION)/go-containerregistry_Linux_$(CRANE_ARCH).tar.gz" --output .build/tools/crane.tar.gz
	printf '%s  %s\n' '$(CRANE_SHA256_$(CRANE_ARCH))' '.build/tools/crane.tar.gz' | sha256sum --check
	tar -xzf .build/tools/crane.tar.gz -C .build/tools crane

# grep validates line by line, so the case rejects a multi-line value first.
release:
	@set -eu; \
	case "$$RELEASE_TAG$$REVISION" in *[!0-9a-f.]*) exit 1;; esac; \
	printf '%s\n' "$$RELEASE_TAG" | grep -Eq '^[0-9]{8}\.[1-9][0-9]*$$'; \
	printf '%s\n' "$$REVISION" | grep -Eq '^[0-9a-f]{40}$$'; \
	test -n "$$IMAGE_REPOSITORY"; test -n "$$RUN_SUFFIX"; \
	for arch in amd64 arm64; do test -f ".build/images/$$arch.tar"; done; \
	mkdir -p .build/release; \
	staging="$$IMAGE_REPOSITORY:build-$$RUN_SUFFIX"; \
	for arch in amd64 arm64; do \
		crane push ".build/images/$$arch.tar" "$$staging-$$arch"; \
		crane config "$$staging-$$arch" > ".build/release/$$arch.json"; \
		jq --exit-status --arg revision "$$REVISION" --arg version "$$RELEASE_TAG" --arg arch "$$arch" '.architecture == $$arch and .os == "linux" and .config.Labels["org.opencontainers.image.revision"] == $$revision and .config.Labels["org.opencontainers.image.version"] == $$version' ".build/release/$$arch.json" || { \
			printf 'Image %s does not match linux/%s, revision %s, and version %s; it has:\n' "$$staging-$$arch" "$$arch" "$$REVISION" "$$RELEASE_TAG" >&2; \
			jq --compact-output '{architecture, os, revision: .config.Labels["org.opencontainers.image.revision"], version: .config.Labels["org.opencontainers.image.version"]}' ".build/release/$$arch.json" >&2; \
			exit 1; }; \
	done; \
	crane index append --manifest "$$staging-amd64" --manifest "$$staging-arm64" --tag "$$staging"; \
	digest=$$(crane digest "$$staging"); \
	crane ls "$$IMAGE_REPOSITORY" > .build/release/tags; \
	for tag in "sha-$$REVISION" "$$RELEASE_TAG"; do \
		if grep -Fxq -- "$$tag" .build/release/tags; then \
			existing=$$(crane digest "$$IMAGE_REPOSITORY:$$tag"); \
			test "$$existing" = "$$digest" || { printf 'Refusing to replace immutable tag %s\n' "$$tag" >&2; exit 1; }; \
		fi; \
	done; \
	for tag in "sha-$$REVISION" "$$RELEASE_TAG"; do crane tag "$$IMAGE_REPOSITORY@$$digest" "$$tag"; done

test-broker-deps:
	sudo apt-get update
	sudo apt-get install --yes --no-install-recommends build-essential cmake libssl-dev libcjson-dev

test-broker:
	mkdir -p $(TEST_BROKER_SOURCE)
	git -C $(TEST_BROKER_SOURCE) init
	git -C $(TEST_BROKER_SOURCE) fetch --depth 1 https://github.com/eclipse-mosquitto/mosquitto.git $(TEST_BROKER_REVISION)
	git -C $(TEST_BROKER_SOURCE) checkout --detach FETCH_HEAD
	test "$$(git -C $(TEST_BROKER_SOURCE) rev-parse HEAD)" = "$(TEST_BROKER_REVISION)"
	git -C $(TEST_BROKER_SOURCE) diff --exit-code HEAD
	cmake -S $(TEST_BROKER_SOURCE) -B $(TEST_BROKER_BUILD) -DWITH_TESTS=OFF -DWITH_DOCS=OFF -DWITH_APPS=OFF -DWITH_PLUGINS=OFF -DWITH_CLIENTS=OFF -DWITH_CTRL_SHELL=OFF
	cmake --build $(TEST_BROKER_BUILD) --target mosquitto --parallel

.PHONY: actions-lock-install actions-lock actions-lock-verify-local actions-lock-verify

# `gh extension install` leaves an installed extension unchanged, and `--force`
# upgrades an out-of-date one to the latest release, unpinned. Remove it first.
actions-lock-install:
	installed=$$(gh extension list) && \
		if printf '%s\n' "$$installed" | grep -q '^gh actions-lock[[:space:]]'; then gh extension remove actions-lock; fi
	gh extension install github/gh-actions-lock --pin v0.5.1

actions-lock:
	gh actions-lock --no-interactive

actions-lock-verify-local:
	gh actions-lock --verify-local

actions-lock-verify:
	gh actions-lock --verify
