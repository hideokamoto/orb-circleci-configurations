#!/usr/bin/env bash
set -euo pipefail

# Makes the later steps of the job run pnpm with one worker thread, so that
# `pnpm install` fits in a small (2GB) container.
#
# pnpm 10, and 11 before 11.28.9, size their worker pool from the host's CPU
# count instead of the container's CPU quota
# (https://github.com/pnpm/pnpm/issues/17382). On a CircleCI Docker executor
# that starts dozens of workers, and an install without a cache can be
# OOM-killed.
#
# PNPM_MAX_WORKERS is the pool size (pnpm 10 / 11). pnpm 9 reads PNPM_WORKERS
# instead, the number of CPUs to leave idle, so a large value selects its
# minimum of one worker. Same values as circleci-configurations'
# workflows/validation/npm.yaml and npm-package.yaml.
#
# Env: PNPM_MAX_WORKERS / PNPM_WORKERS - kept as they are when already set
# (Project or Context environment variables). pnpm 10 / 11 read
# PNPM_MAX_WORKERS first, so it gets no default when only PNPM_WORKERS is set.
# Side effects: appends exports to $BASH_ENV; writes a message to stdout.
limit_pnpm_workers() {
    local max_workers="${PNPM_MAX_WORKERS:-}" reserved="${PNPM_WORKERS:-}"
    if [ -z "${max_workers}" ] && [ -z "${reserved}" ]; then
        max_workers=1
    fi
    reserved="${reserved:-1000}"

    # The leading newline ends a last line that has none.
    {
        printf '\n'
        if [ -n "${max_workers}" ]; then
            printf 'export PNPM_MAX_WORKERS=%q\n' "${max_workers}"
        fi
        printf 'export PNPM_WORKERS=%q\n' "${reserved}"
    } >>"${BASH_ENV}"
    echo "PNPM_MAX_WORKERS=${max_workers:-(unset)} PNPM_WORKERS=${reserved}"
}

# Will not run if sourced for bats-core tests.
ORB_TEST_ENV="bats-core"
if [ "${0#*"$ORB_TEST_ENV"}" = "$0" ]; then
    limit_pnpm_workers
fi
