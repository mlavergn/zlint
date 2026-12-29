###############################################
#
# Makefile — zigbase
#
# `make validate` is the pre-commit gate; `make build` is the entry point.
#
###############################################

# Optional include to extend the makefile targets
-include ../styleguide/Makefile.in

.DEFAULT_GOAL := all

.PHONY: build dist run install sign pkg pkginstall

# ---------------------------------------------
# Configuration
# ---------------------------------------------

# The released version, read from build.zig.zon (the source of truth).
VERSION := $(shell sed -n -E 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' build.zig.zon)

# What `sign` and `pkg` sign as: the Apple team, the zigsecrets store holding
# its Developer ID identities, and the identifier, whose last two parts are
# where the package installs (/usr/local/cloneable/zlint).
SIGN_TEAM ?= TC9XK72M6S
SIGN_STORE ?= $(HOME)/.config/secrets/cloneable.zsec
SIGN_IDENTIFIER ?= ai.cloneable.zlint

# A release build that knows its version, as CI's releases are.
RELEASE_FLAGS := --release=fast -Dversion=v$(VERSION)
SIGN_FLAGS := -Dsign-store="$(SIGN_STORE)" -Dsign-team="$(SIGN_TEAM)" -Dsign-identifier="$(SIGN_IDENTIFIER)"

# ---------------------------------------------
# Primary workflows
# ---------------------------------------------

# Build, format, and test.
all: build format test
	@echo "done"

# ---------------------------------------------
# Build
# ---------------------------------------------

# Build the library and CLI.
build:
	zig build

# Build optimized for release.
dist:
	zig build --release=fast

# Build and run the CLI. Pass arguments with `make run ARGS="Zig"`.
run:
	zig build run -- $(ARGS)

# Build and run the web console on a random port; it opens a browser itself.
demo:
	zig build serve

# ---------------------------------------------
# Cross-compilation
# ---------------------------------------------

# Compile for Linux.
linux:
	zig build -Dtarget=x86_64-linux

# Compile for Windows.
windows:
	zig build -Dtarget=x86_64-windows

# List every target Zig can build for.
targets:
	zig targets

# ---------------------------------------------
# Test
# ---------------------------------------------

# Run the unit test suite.
test:
	zig build test --summary all

# ---------------------------------------------
# Documentation
# ---------------------------------------------

# Build the API docs and serve them locally.
docs:
	zig build docs
	open "http://127.0.0.1:8080" &
	python3 -m http.server -b 127.0.0.1 8080 -d zig-out/docs

# ---------------------------------------------
# Install & package
# ---------------------------------------------

# Install a release build for this user as ~/.local/bin/zlint (zigbuildx's
# UserInstall, from package.zon).
install:
	zig build user-install $(RELEASE_FLAGS)

# Sign a release build with the team's Developer ID, into zig-out/signed/zlint.
# Asks for Touch ID.
sign:
	zig build sign $(RELEASE_FLAGS) $(SIGN_FLAGS)

# Build the signed installer, zig-out/zlint-<version>.pkg (zigbuildx's Pkg; it
# replaces styleguide's zigpkg target). Asks for Touch ID. Not notarized.
pkg:
	zig build pkg $(RELEASE_FLAGS) $(SIGN_FLAGS)

# Build the installer and install it, which asks for an administrator password.
pkginstall: pkg
	sudo installer -pkg "zig-out/zlint-$(VERSION).pkg" -target /

# ---------------------------------------------
# Release
# ---------------------------------------------

# Tag the build.zig.zon version (e.g. 1.0.0) and push it.
tag:
	@test -n "$(VERSION)" || { echo "❌ could not read .version from build.zig.zon"; exit 1; }
	git tag -a "$(VERSION)" -m "$(VERSION)"
	git push
	git push --tags

# ---------------------------------------------
# Environment
# ---------------------------------------------

# Open the working copy in SourceTree.
st:
	open -a SourceTree .

# Open the project in the editor.
open:
	code .

# Open the repository on GitHub.
github:
	open "https://github.com/mlavergn/zigbase"

# Clone a fresh working copy.
clone:
	git clone git@github.com:mlavergn/zigbase.git

# Start Claude Code here.
claude:
	claude

# ---------------------------------------------
# Housekeeping
# ---------------------------------------------

# Remove every build artifact.
clean:
	rm -rf .zig-cache
	rm -rf zig-out
