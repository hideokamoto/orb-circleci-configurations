#!/usr/bin/env bats
# Covers limit_pnpm_workers.sh: later steps see one pnpm worker by default,
# and a value that is already set wins.

load test_helper

setup() {
    REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    SCRIPT="${REPO_ROOT}/src/scripts/limit_pnpm_workers.sh"
    BASH_ENV="$(mktemp)"
    export BASH_ENV
    unset PNPM_MAX_WORKERS PNPM_WORKERS
}

teardown() {
    rm -f "${BASH_ENV}"
}

# What a later `run` step sees: a new bash that sources $BASH_ENV.
later_step() {
    # shellcheck disable=SC2016
    bash -c 'echo "${PNPM_MAX_WORKERS:-unset} ${PNPM_WORKERS:-unset}"'
}

@test "later steps run pnpm with one worker by default" {
    run_step "${SCRIPT}"
    [ "$status" -eq 0 ]
    [ "$(later_step)" = "1 1000" ]
}

@test "values already set are kept" {
    export PNPM_MAX_WORKERS=4 PNPM_WORKERS=2
    run_step "${SCRIPT}"
    [ "$status" -eq 0 ]
    unset PNPM_MAX_WORKERS PNPM_WORKERS
    [ "$(later_step)" = "4 2" ]
}

@test "existing BASH_ENV content is kept" {
    echo 'export OTHER=kept' >"${BASH_ENV}"
    run_step "${SCRIPT}"
    [ "$status" -eq 0 ]
    # shellcheck disable=SC2016
    [ "$(bash -c 'echo "${OTHER}"')" = "kept" ]
}

@test "PNPM_WORKERS alone is not overridden by a default PNPM_MAX_WORKERS" {
    export PNPM_WORKERS=2
    run_step "${SCRIPT}"
    [ "$status" -eq 0 ]
    unset PNPM_WORKERS
    [ "$(later_step)" = "unset 2" ]
}

@test "BASH_ENV without a trailing newline is not corrupted" {
    printf 'export OTHER=kept' >"${BASH_ENV}"
    run_step "${SCRIPT}"
    [ "$status" -eq 0 ]
    # shellcheck disable=SC2016
    [ "$(bash -c 'echo "${OTHER}"')" = "kept" ]
    [ "$(later_step)" = "1 1000" ]
}
