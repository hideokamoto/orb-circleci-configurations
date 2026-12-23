#!/usr/bin/env bats

load test_helper

# Build the per-test fixture: a PATH-prepended bin dir with a stub for
# `circleci-agent` (records its args to $HALT_LOG) plus a stub CLI
# (implements only `env subst`, echoing its argument back verbatim) that
# $CIRCLECI_CLI is pointed at directly — the script under test never
# resolves `circleci` off PATH, matching the real cimg/base job
# environment where only /usr/bin/circleci exists. Also builds a temp
# $BASH_ENV file, a local non-bare git repo ("repo") wired to a local bare
# "remote.git" as its `origin` (no real network target), exports the
# default PARAM_* values every test starts from, and points $SCRIPT at
# the script under test.
#
# Arguments: none (bats-core calls this automatically before each @test).
# Returns: bats-core's own semantics; a non-zero exit here fails the test.
# Side effects: creates $TEST_DIR and its contents; mutates $PATH,
#   $BASH_ENV, $CIRCLE_SHA1, $CIRCLECI_CLI, and the PARAM_* environment
#   variables for the duration of the test; changes the shell's working
#   directory into the fixture repo.
setup() {
    ORIG_PATH="$PATH"
    TEST_DIR="$(mktemp -d)"
    BIN_DIR="$TEST_DIR/bin"
    mkdir -p "$BIN_DIR"

    export BASH_ENV="$TEST_DIR/bash_env"
    : > "$BASH_ENV"

    HALT_LOG="$TEST_DIR/halt.log"
    cat > "$BIN_DIR/circleci-agent" <<EOF
#!/usr/bin/env bash
echo "\$@" >> "$HALT_LOG"
exit 0
EOF
    chmod +x "$BIN_DIR/circleci-agent"

    # Stub for `env subst <value>`: none of these tests feed pipeline value
    # templates through the parameters, so it just echoes its argument back,
    # matching env subst's behavior on plain strings. The script under test
    # never looks this up on PATH — it calls it via $CIRCLECI_CLI, set below
    # to this stub's full path, the same way it calls /usr/bin/circleci in a
    # real job.
    cat > "$BIN_DIR/circleci-cli-stub" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "env" ] && [ "$2" = "subst" ]; then
    printf '%s' "$3"
    exit 0
fi
exit 1
EOF
    chmod +x "$BIN_DIR/circleci-cli-stub"
    export CIRCLECI_CLI="$BIN_DIR/circleci-cli-stub"

    export PATH="$BIN_DIR:$PATH"

    REPO_DIR="$TEST_DIR/repo"
    REMOTE_DIR="$TEST_DIR/remote.git"
    git init --quiet --bare "$REMOTE_DIR"
    git init --quiet "$REPO_DIR"
    cd "$REPO_DIR" || return 1
    git config user.email "test@example.com"
    git config user.name "Test"
    git remote add origin "$REMOTE_DIR"
    echo one > file.txt
    git add file.txt
    git commit --quiet -m "first"
    git push --quiet origin HEAD:main

    CIRCLE_SHA1="$(git rev-parse HEAD)"
    export CIRCLE_SHA1

    SCRIPT="$BATS_TEST_DIRNAME/../scripts/resolve_deploy_tag.sh"

    export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
    export PARAM_COMMIT=""
    export PARAM_OUTPUT_ENV="RELEASE_TAG"
    export PARAM_HALT_IF_MISSING="true"
}

# Undo setup(): restore the original $PATH and remove the temp fixture
# directory (repo, bare remote, stub bins, $BASH_ENV, $HALT_LOG).
#
# Arguments: none (bats-core calls this automatically after each @test).
# Returns: 0 (the trailing `|| true` on the `cd` guards against a removed
#   cwd from failing teardown itself).
# Side effects: restores $PATH; deletes $TEST_DIR and everything under it.
teardown() {
    cd / || true
    export PATH="$ORIG_PATH"
    rm -rf "$TEST_DIR"
}

@test "halts via circleci-agent when no tag matches the commit" {
    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -f "$HALT_LOG" ]
    grep -q "step halt" "$HALT_LOG"
    ! grep -q "RELEASE_TAG" "$BASH_ENV" || false
}

@test "does not halt when halt_if_missing is false and no tag matches" {
    export PARAM_HALT_IF_MISSING="false"

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    [ ! -f "$HALT_LOG" ]
    ! grep -q "RELEASE_TAG" "$BASH_ENV" || false
}

@test "halts when halt_if_missing is \"1\" (how CircleCI renders a true boolean in environment)" {
    export PARAM_HALT_IF_MISSING="1"

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -f "$HALT_LOG" ]
    grep -q "step halt" "$HALT_LOG"
}

@test "does not halt when halt_if_missing is \"0\" (how CircleCI renders a false boolean in environment)" {
    export PARAM_HALT_IF_MISSING="0"

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    [ ! -f "$HALT_LOG" ]
}

@test "returns the alphabetically-first regex-matching tag when several match the same commit" {
    git tag 2026.09.03-bbbbbbb
    git tag 2026.09.03-aaaaaaa
    git tag not-a-release-tag

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    [ ! -f "$HALT_LOG" ]
    grep -q 'export RELEASE_TAG=2026.09.03-aaaaaaa' "$BASH_ENV"
}

@test "ignores tags that do not match tag_regex" {
    git tag release-v9
    git tag 2026.01.01-1234567

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q 'export RELEASE_TAG=2026.01.01-1234567' "$BASH_ENV"
    ! grep -q "release-v9" "$BASH_ENV" || false
}

@test "falls back to CIRCLE_SHA1 when commit parameter is empty" {
    git tag 2026.05.05-deadbee

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q 'export RELEASE_TAG=2026.05.05-deadbee' "$BASH_ENV"
}

@test "honors a custom output_env name" {
    git tag 2026.05.05-deadbee
    export PARAM_OUTPUT_ENV="MY_TAG"

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q 'export MY_TAG=2026.05.05-deadbee' "$BASH_ENV"
}

@test "resolves an explicit commit parameter instead of CIRCLE_SHA1" {
    echo two > file2.txt
    git add file2.txt
    git commit --quiet -m "second"
    SECOND_SHA="$(git rev-parse HEAD)"
    git tag 2026.06.06-cafebee "$SECOND_SHA"

    export PARAM_COMMIT="$SECOND_SHA"
    export CIRCLE_SHA1="0000000000000000000000000000000000000"

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    grep -q 'export RELEASE_TAG=2026.06.06-cafebee' "$BASH_ENV"
}

@test "fails without halting or exporting when tag_regex is an invalid ERE" {
    git tag 2026.09.03-abcdef0
    export PARAM_TAG_REGEX='['

    run_step "$SCRIPT"

    [ "$status" -ne 0 ]
    [ ! -f "$HALT_LOG" ]
    ! grep -q "RELEASE_TAG" "$BASH_ENV" || false
}

@test "rejects an invalid tag_regex before doing any network I/O" {
    # A `git fetch` here would attempt to reach the "origin" remote (a local
    # bare fixture repo, never a real network target — see setup()), so a
    # fetch marker proves whether the fetch ran without needing to fake a
    # network failure.
    FETCH_MARKER="$TEST_DIR/git-fetch-invoked"
    GIT_REAL="$(command -v git)"
    cat > "$BIN_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "fetch" ]; then
    touch "$FETCH_MARKER"
fi
exec "$GIT_REAL" "\$@"
EOF
    chmod +x "$BIN_DIR/git"

    export PARAM_TAG_REGEX='['

    run_step "$SCRIPT"

    [ "$status" -ne 0 ]
    [ ! -f "$FETCH_MARKER" ]
}

@test "does not select a tag that only partially matches an unanchored custom tag_regex" {
    git tag v1.0.0

    export PARAM_TAG_REGEX='v1'

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    [ -f "$HALT_LOG" ]
    ! grep -q "RELEASE_TAG" "$BASH_ENV" || false
}

@test "fails when git tag --points-at itself fails" {
    GIT_REAL="$(command -v git)"
    cat > "$BIN_DIR/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "tag" ] && [ "\$2" = "--points-at" ]; then
    exit 128
fi
exec "$GIT_REAL" "\$@"
EOF
    chmod +x "$BIN_DIR/git"

    run_step "$SCRIPT"

    [ "$status" -ne 0 ]
    [ ! -f "$HALT_LOG" ]
    ! grep -q "RELEASE_TAG" "$BASH_ENV" || false
}

@test "fails without halting or exporting when output_env is not a valid Bash identifier" {
    git tag 2026.09.03-abcdef0
    export PARAM_OUTPUT_ENV="BAD-NAME"

    run_step "$SCRIPT"

    [ "$status" -ne 0 ]
    [ ! -f "$HALT_LOG" ]
    [ ! -s "$BASH_ENV" ]
}

@test "fails when output_env starts with a digit" {
    git tag 2026.09.03-abcdef0
    export PARAM_OUTPUT_ENV="1ABC"

    run_step "$SCRIPT"

    [ "$status" -ne 0 ]
    [ ! -f "$HALT_LOG" ]
    [ ! -s "$BASH_ENV" ]
}

@test "does not execute command substitution embedded in a tag name when BASH_ENV is sourced" {
    # A valid git ref (per git-check-ref-format; refs cannot contain spaces
    # or ':', which rules out most shell commands with arguments, but a
    # bare `$(id)` needs neither) that would run a command if it were
    # written unescaped into $BASH_ENV and later sourced.
    TAG='release-$(id)'
    git tag -- "$TAG"

    export PARAM_TAG_REGEX='^release-.*$'

    run_step "$SCRIPT"

    [ "$status" -eq 0 ]
    (
        set -eu
        . "$BASH_ENV"
        # If command substitution had run, RELEASE_TAG would hold `id`'s
        # output instead of the literal tag text.
        [ "$RELEASE_TAG" = "$TAG" ]
    )
}
