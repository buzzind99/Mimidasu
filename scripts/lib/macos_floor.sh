#!/usr/bin/env bash
#
# Single source of truth for the oldest macOS version the shipped app and the
# native dylibs it bundles may target.
#
# Sourced by:
#   scripts/build_runtime.sh    — stamps every runtime Mach-O with this minos
#   scripts/build_tokenizer.sh  — stamps the dictionary tokenizer dylib with it
#   scripts/lib/staging.sh      — refuses to package a dylib built above it
#
# Must match MACOSX_DEPLOYMENT_TARGET (and deploymentTarget.macOS) in
# project.yml. The app's deployment target is the contract: a dylib reporting a
# newer minos cannot be loaded on it, so starting the packaged app there would
# silently fall back to the mock transcriber.
#
# Not executable on its own.

# shellcheck disable=SC2034 # consumed by the scripts that source this file
MACOS_FLOOR="15.5"
