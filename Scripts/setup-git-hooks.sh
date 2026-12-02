#!/bin/sh
#
# Configures git to use the hooks versioned in .githooks/

set -e

ROOT_DIR=$(git rev-parse --show-toplevel)

git -C "$ROOT_DIR" config core.hooksPath .githooks
chmod +x "$ROOT_DIR"/.githooks/*

echo "Git hooks configured (core.hooksPath = .githooks)"
