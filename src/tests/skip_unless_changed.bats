#!/usr/bin/env bats
# Covers src/scripts/skip_unless_changed.sh: base-revision resolution
# (explicit param, deploy-tag fallback with and without a tag present,
# parent-commit fallback, merge-base fallback on a branch and on the default
# branch), the fail-safe continue paths, and both skip modes.

load test_helper

# bats-core lifecycle hook, run before every @test in this file. Takes no
# arguments (bats calls it with none). Builds a throwaway git fixture (a
# bare "origin" plus a clone checked out as the working repo), stubs
# circleci-agent (to record halt calls) and the circleci CLI referenced via
# CIRCLECI_CLI (so tests never depend on a real circleci binary), and
# exports the PARAM_* env vars each @test's script invocation reads, set to
# the command's own parameter defaults. Side effects: creates a temp
# directory tree, prepends it to PATH, cds into the fixture repo, and
# exports TEST_DIR/STUB_DIR/HALT_LOG/ORIGIN/REPO/CIRCLECI_CLI plus the
# PARAM_* variables for the test body to read or override.
setup() {
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/src/scripts/skip_unless_changed.sh"

    TEST_DIR="$(mktemp -d)"
    STUB_DIR="$TEST_DIR/stubs"
    mkdir -p "$STUB_DIR"

    # circleci-agent stub: records every call so tests can assert whether
    # (and how) the job was halted.
    HALT_LOG="$TEST_DIR/halt.log"
    cat > "$STUB_DIR/circleci-agent" <<'EOF'
#!/usr/bin/env bash
echo "$@" >> "$HALT_LOG"
EOF
    chmod +x "$STUB_DIR/circleci-agent"
    PATH="$STUB_DIR:$PATH"

    # circleci CLI stub, referenced via CIRCLECI_CLI (not PATH) exactly as
    # the script does, so this suite exercises the same indirection real
    # jobs use on images without a circleci binary on PATH (e.g. cimg/base).
    # None of the fixtures below pass parameter values containing a $VAR
    # reference, so a verbatim passthrough of `env subst`'s argument is a
    # faithful enough stand-in for the real subcommand's behavior here.
    CIRCLECI_CLI="$STUB_DIR/circleci-cli"
    cat > "$CIRCLECI_CLI" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "env" ] && [ "$2" = "subst" ]; then
    printf '%s' "$3"
fi
EOF
    chmod +x "$CIRCLECI_CLI"

    # Fixture repo: a local origin plus a clone that steps run against, so
    # that "git fetch --tags origin" in the deploy_tag fallback has a real
    # remote to talk to without touching the network.
    ORIGIN="$TEST_DIR/origin.git"
    git init --quiet --bare "$ORIGIN"

    REPO="$TEST_DIR/repo"
    git clone --quiet "$ORIGIN" "$REPO"
    cd "$REPO"
    git config user.email "test@example.com"
    git config user.name "Test"

    export TEST_DIR STUB_DIR HALT_LOG ORIGIN REPO CIRCLECI_CLI

    # Defaults matching the command's parameter defaults; each test
    # overrides only what it needs.
    export PARAM_BASE_REVISION=""
    export PARAM_HEAD_REVISION=""
    export PARAM_FALLBACK="deploy_tag"
    export PARAM_MODE="skip_if_only_matches"
    export PARAM_PATTERN='(^\.claude/|\.md$)'
    export PARAM_DEPLOY_TAG_GLOB='[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9]-*'
}

# bats-core lifecycle hook, run after every @test in this file. Takes no
# arguments. Side effect: recursively removes TEST_DIR (the fixture repo,
# stubs, and halt log created by setup), leaving no state behind.
teardown() {
    rm -rf "$TEST_DIR"
}

# Test helper: writes $2 as the content of file $1 (creating parent
# directories as needed), stages it, and commits it in the current git
# repo (the fixture REPO checked out by setup). Args: $1 path, $2 file
# content. No output; side effect is the new commit, and it leaves HEAD
# pointing at it.
commit_file() {
    # commit_file <path> <content>
    mkdir -p "$(dirname "$1")"
    printf '%s' "$2" > "$1"
    git add "$1"
    git commit --quiet -m "commit $1"
}

# Test helper for fallback=merge_base: makes `main` the default branch of the
# fixture origin, holding app.js and web/specs/app.qnt, and leaves REPO checked
# out on it. A second commit on top gives main a parent to compare with.
start_main() {
    git --git-dir="$ORIGIN" symbolic-ref HEAD refs/heads/main
    git checkout --quiet -B main
    commit_file "web/specs/app.qnt" "spec v1"
    commit_file "app.js" "v1"
    git push --quiet origin main
}

# Test helper: exports what a GitHub App pipeline gives the command when it is
# configured to run a spec check only for web/specs/ changes. $1 is the branch
# the pipeline runs for (empty for a tag pipeline); the head is the current HEAD.
use_merge_base_on() {
    export PARAM_BASE_REVISION=""
    export PARAM_HEAD_REVISION=""
    export PARAM_FALLBACK="merge_base"
    export PARAM_MODE="skip_unless_matches"
    export PARAM_PATTERN='^web/specs/'
    export CIRCLE_SHA1 CIRCLE_BRANCH="$1"
    CIRCLE_SHA1="$(git rev-parse HEAD)"
}

@test "base_revision parameter explicit: skips when all changed files match pattern" {
    commit_file "README.md" "one"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "docs/notes.md" "two"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Base revision: ${BASE_SHA}"* ]]
    [[ "$output" == *"source: base_revision parameter"* ]]
    [[ "$output" == *"halting this job"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "base_revision parameter explicit: continues when a changed file does not match pattern" {
    commit_file "README.md" "one"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "docs/notes.md" "two"
    commit_file "src/app.js" "code"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "empty base_revision falls back to the most recent deploy tag reachable from head" {
    commit_file "app.js" "v1"
    git tag "2026.01.01-abc1234"
    commit_file "README.md" "docs only"
    HEAD_SHA="$(git rev-parse HEAD)"
    git push --quiet origin --tags

    export PARAM_BASE_REVISION=""
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_FALLBACK="deploy_tag"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"most recent deploy tag 2026.01.01-abc1234"* ]]
    [[ "$output" == *"halting this job"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "empty base_revision with deploy_tag fallback and no tag continues (fail-safe)" {
    commit_file "app.js" "v1"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION=""
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_FALLBACK="deploy_tag"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not determine a base revision; continuing"* ]]
    [[ "$output" == *"undetermined"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "empty base_revision with parent_commit fallback resolves to HEAD^1" {
    commit_file "app.js" "v1"
    commit_file "README.md" "docs only"
    HEAD_SHA="$(git rev-parse HEAD)"
    PARENT_SHA="$(git rev-parse HEAD^1)"

    export PARAM_BASE_REVISION=""
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_FALLBACK="parent_commit"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Base revision: ${PARENT_SHA}"* ]]
    [[ "$output" == *"HEAD^1 (fallback"* ]]
    [[ "$output" == *"halting this job"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "empty base_revision with fallback=none never resolves and continues" {
    commit_file "app.js" "v1"
    git tag "2026.01.01-abc1234"
    commit_file "README.md" "docs only"
    HEAD_SHA="$(git rev-parse HEAD)"
    git push --quiet origin --tags

    export PARAM_BASE_REVISION=""
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_FALLBACK="none"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"not resolved"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "base equal to head continues without diffing" {
    commit_file "app.js" "v1"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$HEAD_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not determine a base revision; continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "empty diff between base and head continues (fail-safe)" {
    commit_file "app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"
    git commit --quiet --allow-empty -m "empty commit"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"No changed files between base and head; continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "head_revision empty falls back to CIRCLE_SHA1" {
    commit_file "README.md" "one"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "docs/more.md" "two"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION=""
    export CIRCLE_SHA1="$HEAD_SHA"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Head revision: ${HEAD_SHA}"* ]]
    [[ "$output" == *"halting this job"* ]]
}

@test "mode=skip_unless_matches skips when no changed file matches pattern" {
    commit_file "src/app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "src/app.js" "v2"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_MODE="skip_unless_matches"
    export PARAM_PATTERN='^(\.claude/|\.cursor/|aidlc/)'

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"halting this job"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "mode=skip_unless_matches continues when a changed file matches pattern" {
    commit_file "src/app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "src/app.js" "v2"
    commit_file ".claude/skills/foo.md" "skill"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_MODE="skip_unless_matches"
    export PARAM_PATTERN='^(\.claude/|\.cursor/|aidlc/)'

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"do not match the skip condition"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "an invalid pattern does not halt (fail-safe) and logs an error" {
    commit_file "src/app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "src/app.js" "v2"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_MODE="skip_if_only_matches"
    # '[' is not a valid extended regular expression: grep exits >=2.
    export PARAM_PATTERN='['

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Invalid pattern"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "a pattern starting with a dash is treated as a pattern, not a grep option" {
    commit_file "notes-docs.md" "one"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "readme-docs.md" "two"
    HEAD_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION="$HEAD_SHA"
    export CIRCLE_SHA1="$HEAD_SHA"
    export PARAM_MODE="skip_if_only_matches"
    export PARAM_PATTERN='-docs'

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"halting this job"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "an invalid head_revision does not halt (fail-safe)" {
    commit_file "src/app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    # A well-formed but non-existent commit SHA: resolve_head returns it
    # verbatim (it is non-empty), but it must fail the "does this resolve
    # to a commit" check before changed_files ever runs `git diff` on it.
    export PARAM_HEAD_REVISION="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not resolve a head revision; continuing (fail-safe)"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "an empty head_revision with no CIRCLE_SHA1 does not halt (fail-safe)" {
    commit_file "src/app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export PARAM_HEAD_REVISION=""
    unset CIRCLE_SHA1 || true

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not resolve a head revision; continuing (fail-safe)"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "an unknown fallback fails the step" {
    commit_file "src/app.ts" "v1"
    export CIRCLE_SHA1="$(git rev-parse HEAD)"
    export PARAM_FALLBACK="bogus"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown PARAM_FALLBACK: bogus"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "a file moved out of the pattern's paths continues: both ends of a rename count" {
    commit_file "web/specs/app.qnt" "a spec long enough to be detected as a rename"
    BASE_SHA="$(git rev-parse HEAD)"
    mkdir -p archive
    git mv web/specs/app.qnt archive/app.qnt
    git commit --quiet -m "move the spec"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export CIRCLE_SHA1="$(git rev-parse HEAD)"
    export PARAM_MODE="skip_unless_matches"
    export PARAM_PATTERN='^web/specs/'

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"web/specs/app.qnt"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "a non-ASCII path is matched as written, not in git's quoted form" {
    commit_file "app.js" "v1"
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "web/specs/注文.qnt" "spec"

    export PARAM_BASE_REVISION="$BASE_SHA"
    export CIRCLE_SHA1="$(git rev-parse HEAD)"
    export PARAM_MODE="skip_unless_matches"
    export PARAM_PATTERN='^web/specs/'

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"web/specs/注文.qnt"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base on a branch: halts when no commit since the branch point matches" {
    start_main
    FORK_SHA="$(git rev-parse HEAD)"
    git checkout --quiet -b feature
    commit_file "app.js" "v2"
    commit_file "README.md" "docs"

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Base revision: ${FORK_SHA} (source: merge-base with origin/main"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "merge_base on a branch: continues when an earlier commit of the branch matches" {
    start_main
    git checkout --quiet -b feature
    commit_file "web/specs/app.qnt" "spec v2"
    commit_file "README.md" "docs"

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"web/specs/app.qnt"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base on a branch: changes that main made after the branch point do not count" {
    start_main
    git checkout --quiet -b feature
    commit_file "app.js" "v2"
    git checkout --quiet main
    commit_file "web/specs/app.qnt" "spec v2"
    git push --quiet origin main
    git checkout --quiet feature

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "merge_base on a branch: after merging main in, only the branch's own changes count" {
    start_main
    git checkout --quiet -b feature
    commit_file "README.md" "docs"
    git checkout --quiet main
    commit_file "web/specs/app.qnt" "spec v2"
    git push --quiet origin main
    git checkout --quiet feature
    git merge --quiet --no-edit main

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"web/specs/app.qnt"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "merge_base on the default branch: compares a merge commit with the previous main" {
    start_main
    PREVIOUS_MAIN="$(git rev-parse HEAD)"
    git checkout --quiet -b feature
    commit_file "web/specs/app.qnt" "spec v2"
    commit_file "README.md" "docs"
    git checkout --quiet main
    git merge --quiet --no-ff --no-edit feature
    git push --quiet origin main

    use_merge_base_on main
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Base revision: ${PREVIOUS_MAIN} (source: ${CIRCLE_SHA1}^1, the previous commit of main"* ]]
    [[ "$output" == *"web/specs/app.qnt"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base on the default branch: halts when the last merge changed nothing that matches" {
    start_main
    git checkout --quiet -b feature
    commit_file "app.js" "v2"
    git checkout --quiet main
    git merge --quiet --no-ff --no-edit feature
    git push --quiet origin main

    use_merge_base_on main
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "^step halt$" "$HALT_LOG"
}

@test "merge_base on the default branch: compares with the parent of its own commit after main moved on" {
    start_main
    commit_file "web/specs/app.qnt" "spec v2"
    use_merge_base_on main
    commit_file "app.js" "v2"
    git push --quiet origin main
    git checkout --quiet "$CIRCLE_SHA1"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"web/specs/app.qnt"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: a commit that origin's main does not contain is treated as a branch even if named main" {
    # A pull request opened from a fork's main reports the branch as main.
    start_main
    commit_file "web/specs/app.qnt" "spec v2"
    commit_file "README.md" "docs"

    use_merge_base_on main
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"merge-base with origin/main"* ]]
    [[ "$output" == *"web/specs/app.qnt"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: a branch already merged into main continues (its merge-base is itself)" {
    start_main
    git checkout --quiet -b feature
    commit_file "README.md" "docs"
    git push --quiet origin feature:main

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not determine a base revision; continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: a tag pipeline (no branch) on a main commit continues" {
    start_main
    commit_file "README.md" "docs"
    git push --quiet origin main

    use_merge_base_on ""
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not determine a base revision; continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: an unreachable origin continues (fail-safe)" {
    start_main
    git checkout --quiet -b feature
    commit_file "README.md" "docs"
    git remote set-url origin "$TEST_DIR/missing.git"

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"origin's default branch could not be read"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: continues when main cannot be fetched, instead of using the older copy" {
    start_main
    OLD_SHA="$(git rev-parse HEAD)"
    commit_file "web/specs/app.qnt" "spec v2"
    git push --quiet origin main
    # The branch puts the spec back to v1, so against the older main only
    # README.md differs, while against the real branch point the spec does too.
    git checkout --quiet -b feature
    commit_file "web/specs/app.qnt" "spec v1"
    commit_file "README.md" "docs"
    git update-ref refs/remotes/origin/main "$OLD_SHA"
    REAL_GIT="$(command -v git)"
    printf '#!/usr/bin/env bash\n[ "$1" = fetch ] && exit 128\nexec "%s" "$@"\n' "$REAL_GIT" > "$STUB_DIR/git"
    chmod +x "$STUB_DIR/git"

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"origin's default branch could not be fetched"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: a branch with no history in common with main continues (fail-safe)" {
    start_main
    git checkout --quiet --orphan unrelated
    git rm -r --quiet --cached .
    rm -rf app.js web
    commit_file "README.md" "docs"

    use_merge_base_on unrelated
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not determine a base revision; continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base: the first commit of main has no parent and continues (fail-safe)" {
    git --git-dir="$ORIGIN" symbolic-ref HEAD refs/heads/main
    git checkout --quiet -B main
    commit_file "README.md" "docs"
    git push --quiet origin main

    use_merge_base_on main
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Could not determine a base revision; continuing"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base in a shallow clone fetches the missing history" {
    start_main
    git checkout --quiet -b feature
    commit_file "web/specs/app.qnt" "spec v2"
    commit_file "README.md" "docs"
    git push --quiet origin feature
    git clone --quiet --depth 1 --branch feature "file://$ORIGIN" "$TEST_DIR/shallow"
    cd "$TEST_DIR/shallow"

    use_merge_base_on feature
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"web/specs/app.qnt"* ]]
    [[ "$output" == *"do not match the skip condition"* ]]
    [ ! -f "$HALT_LOG" ]
}

@test "merge_base is not used when base_revision is given" {
    start_main
    BASE_SHA="$(git rev-parse HEAD)"
    commit_file "app.js" "v2"

    use_merge_base_on feature
    export PARAM_BASE_REVISION="$BASE_SHA"
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"source: base_revision parameter"* ]]
    grep -q "^step halt$" "$HALT_LOG"
}
