#!/usr/bin/env bats
# Covers src/scripts/detect_verification_removal.sh against a throwaway git
# fixture (a bare "origin" with main, and a feature branch checked out): each
# blocking rule fails the job, its look-alikes do not, the allow list and the
# self-config check behave as documented, and the default-branch and
# unresolved-base paths.

load test_helper

setup() {
    SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/src/scripts/detect_verification_removal.sh"

    TEST_DIR="$(mktemp -d)"
    STUB_DIR="$TEST_DIR/stubs"
    mkdir -p "$STUB_DIR"

    CIRCLECI_CLI="$STUB_DIR/circleci-cli"
    cat > "$CIRCLECI_CLI" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "env" ] && [ "$2" = "subst" ]; then
    printf '%s' "$3"
fi
EOF
    chmod +x "$CIRCLECI_CLI"

    ORIGIN="$TEST_DIR/origin.git"
    git init --quiet --bare --initial-branch=main "$ORIGIN"
    REPO="$TEST_DIR/repo"
    git clone --quiet "$ORIGIN" "$REPO" 2>/dev/null
    cd "$REPO"
    git config user.email "test@example.com"
    git config user.name "Test"
    git config commit.gpgsign false
    git config push.negotiate false
    git checkout --quiet -b main

    write_file src/foo.ts 'export const foo = 1;'
    write_file src/foo.test.ts 'it("foo", () => {});'
    write_file package.json '{ "scripts": { "test": "vitest run" } }'
    write_file tsconfig.json '{
  "include": ["src"],
  "exclude": ["node_modules"]
}'
    commit_all "base"
    git push --quiet origin main
    git checkout --quiet -b feature

    export TEST_DIR CIRCLECI_CLI
    export CIRCLE_BRANCH="feature"
    export CIRCLE_PROJECT_REPONAME="my-lib"
    export PARAM_ALLOW=""
    export PARAM_REPORT_PATH="$TEST_DIR/report/report.json"
}

teardown() {
    cd /
    rm -rf "$TEST_DIR"
}

write_file() {
    mkdir -p "$(dirname "$1")"
    printf '%s\n' "$2" > "$1"
}

commit_all() {
    git add -A
    git commit --quiet -m "$1"
}

@test "a change that keeps verification passes and writes a passed report" {
    write_file src/foo.ts 'export const foo = 2;'
    commit_all "change"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"No verification removal found."* ]]
    [ "$(jq -r .status "$PARAM_REPORT_PATH")" = passed ]
}

@test "ignoreBuildErrors: true fails with the file and line" {
    write_file next.config.js 'module.exports = {
  typescript: { ignoreBuildErrors: true },
};'
    commit_all "ignore build errors"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[ignore_build_errors] next.config.js:2"* ]]
    [ "$(jq -r '.blocked[0].rule' "$PARAM_REPORT_PATH")" = ignore_build_errors ]
}

@test "ignoreBuildErrors: false passes" {
    write_file next.config.js 'module.exports = { typescript: { ignoreBuildErrors: false } };'
    commit_all "explicit false"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "--passWithNoTests fails" {
    write_file package.json '{ "scripts": { "test": "vitest run --passWithNoTests" } }'
    commit_all "pass with no tests"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[pass_with_no_tests] package.json:1"* ]]
}

@test "passWithNoTests: true in a vitest config fails with the file and line" {
    write_file vitest.config.ts 'export default defineConfig({
  test: { passWithNoTests: true },
});'
    commit_all "pass with no tests in config"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[pass_with_no_tests_config] vitest.config.ts:2"* ]]
    [ "$(jq -r '.blocked[0].rule' "$PARAM_REPORT_PATH")" = pass_with_no_tests_config ]
}

@test "passWithNoTests: false in a vitest config passes" {
    write_file vitest.config.ts 'export default defineConfig({
  test: { passWithNoTests: false },
});'
    commit_all "explicit false"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "passWithNoTests: true in a Markdown file passes" {
    write_file docs/testing.md 'Set `passWithNoTests: true` only for empty packages.'
    commit_all "docs"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "|| true on the test script fails" {
    write_file package.json '{ "scripts": { "test": "vitest run || true" } }'
    commit_all "ignore test failure"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[test_failure_ignored] package.json:1"* ]]
}

@test "|| true on a CI test step fails" {
    write_file .circleci/config.yml 'jobs:
  test:
    steps:
      - run: pnpm test || true'
    commit_all "ci"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[test_failure_ignored] .circleci/config.yml:4"* ]]
}

@test "|| true on a non-test command passes without a warning" {
    write_file .circleci/config.yml 'jobs:
  build:
    steps:
      - run: git fetch origin main || true'
    commit_all "ci"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq '.warnings | length' "$PARAM_REPORT_PATH")" -eq 0 ]
}

@test "|| exit 0 only warns" {
    write_file .circleci/config.yml 'jobs:
  test:
    steps:
      - run: ./scripts/check.sh || exit 0'
    commit_all "ci"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN [failure_ignored] .circleci/config.yml:4"* ]]
    [ "$(jq '.warnings | length' "$PARAM_REPORT_PATH")" -eq 1 ]
}

@test "adding tests to tsconfig exclude fails" {
    write_file tsconfig.json '{
  "include": ["src"],
  "exclude": [
    "node_modules",
    "**/*.test.ts"
  ]
}'
    commit_all "exclude tests"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:5: exclude: **/*.test.ts"* ]]
}

@test "a tsconfig exclude entry with brackets is still read" {
    write_file tsconfig.json '{
  "include": ["src"],
  "exclude": [
    "node_modules",
    "src/app/[id]/**/*.test.ts"
  ]
}'
    commit_all "exclude route tests"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:5: exclude: src/app/[id]/**/*.test.ts"* ]]
}

@test "a commented-out tsconfig exclude entry passes" {
    write_file tsconfig.json '{
  "include": ["src"],
  "exclude": [
    // "**/*.test.ts",
    "node_modules"
  ]
}'
    commit_all "comment"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "a tsconfig exclude entry that only contains test as a substring passes" {
    write_file tsconfig.json '{
  "include": ["src"],
  "exclude": [
    "node_modules",
    "src/latest",
    "src/attestation/**",
    "dist"
  ]
}'
    commit_all "exclude non-test paths"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "a block comment that fakes an exclude array is ignored" {
    write_file tsconfig.json '{
  "include": ["src"],
  /* "exclude": [] */
  "exclude": [
    "node_modules",
    "**/*.test.ts"
  ]
}'
    commit_all "exclude tests behind a block comment"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:6: exclude: **/*.test.ts"* ]]
}

@test "a trailing comment that fakes an exclude array is ignored" {
    write_file tsconfig.json '{
  "include": ["src"], // "exclude": []
  "exclude": [
    "node_modules",
    "**/*.test.ts"
  ]
}'
    commit_all "exclude tests behind a trailing comment"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:5: exclude: **/*.test.ts"* ]]
}

@test "a tsconfig exclude used as a string value is not read as the key" {
    write_file tsconfig.json '{
  "include": ["src"],
  "vendor": { "mode": "exclude", "paths": ["**/*.test.ts"] },
  "exclude": ["node_modules"]
}'
    commit_all "exclude as a value"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "a nested exclude before the top-level one is not read as the top-level array" {
    write_file tsconfig.json '{
  "typeAcquisition": { "exclude": ["jquery"] },
  "include": ["src"],
  "exclude": [
    "node_modules",
    "**/*.test.ts"
  ]
}'
    commit_all "exclude tests after typeAcquisition"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:6: exclude: **/*.test.ts"* ]]
}

@test "a large tsconfig is read to the end after the exclude array" {
    local files
    files="$(for i in $(seq 1 20000); do printf '    "src/generated/module_%05d.ts",\n' "$i"; done)"
    write_file tsconfig.json "{
  \"exclude\": [\"**/*.test.ts\"],
  \"files\": [
${files}
    \"src/index.ts\"
  ]
}"
    commit_all "exclude tests in a large tsconfig"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:2: exclude: **/*.test.ts"* ]]
}

@test "a new exclude entry repeated many times later in the file still reports its first line" {
    local notes
    notes="$(for i in $(seq 1 20000); do printf '  // note %05d: "**/*.test.ts"\n' "$i"; done)"
    write_file tsconfig.json "{
  \"exclude\": [\"**/*.test.ts\"],
${notes}
  \"include\": [\"src\"]
}"
    commit_all "exclude tests with many repeated mentions"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.json:2: exclude: **/*.test.ts"* ]]
}

@test "adding tests to tsconfig include passes" {
    write_file tsconfig.json '{
  "include": ["src", "test"],
  "exclude": ["node_modules"]
}'
    commit_all "include tests"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "a new tsconfig that excludes tests fails" {
    write_file tsconfig.build.json '{ "exclude": ["src/**/*.spec.ts"] }'
    commit_all "build tsconfig"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[tsconfig_test_exclude] tsconfig.build.json:1"* ]]
}

@test ".only in a test file fails" {
    write_file src/foo.test.ts 'it.only("foo", () => {});'
    commit_all "focus"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[focused_test] src/foo.test.ts:1"* ]]
}

@test ".only.each in a test file fails" {
    write_file src/foo.test.ts 'test.only.each([[1], [2]])("foo %i", (n) => {});'
    commit_all "focus each"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[focused_test] src/foo.test.ts:1"* ]]
}

@test ".only.each with a template table fails" {
    write_file src/foo.test.ts 'describe.only.each`
  n
  ${1}
`("foo $n", ({ n }) => {});'
    commit_all "focus each table"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[focused_test] src/foo.test.ts:1"* ]]
}

@test "test.each without .only passes" {
    write_file src/foo.test.ts 'test.each([[1], [2]])("foo %i", (n) => {});'
    commit_all "each"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test ".skip only warns" {
    write_file src/foo.test.ts 'it.skip("foo", () => {});'
    commit_all "skip"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN [skipped_test] src/foo.test.ts:1"* ]]
}

@test "eslint-disable only warns" {
    write_file src/foo.ts '// eslint-disable-next-line
export const foo = 1;'
    commit_all "suppress"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN [suppression] src/foo.ts:1"* ]]
}

@test "deleting a test file while its source stays fails" {
    git rm --quiet src/foo.test.ts
    commit_all "delete test"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[deleted_test] src/foo.test.ts: source kept: src/foo.ts"* ]]
}

@test "deleting a test under __tests__ while its source stays fails" {
    write_file src/__tests__/bar.spec.ts 'it("bar", () => {});'
    write_file src/bar.ts 'export const bar = 1;'
    commit_all "add bar"
    git push --quiet origin feature:main
    git rm --quiet src/__tests__/bar.spec.ts
    commit_all "delete bar test"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[deleted_test] src/__tests__/bar.spec.ts: source kept: src/bar.ts"* ]]
}

@test "deleting a test under a nested __tests__ while its source stays fails" {
    write_file src/__tests__/utils/foo.js 'it("foo", () => {});'
    write_file src/utils/foo.js 'module.exports = 1;'
    commit_all "add nested utils test"
    git push --quiet origin feature:main
    git rm --quiet src/__tests__/utils/foo.js
    commit_all "delete nested utils test"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[deleted_test] src/__tests__/utils/foo.js: source kept: src/utils/foo.js"* ]]
}

@test "deleting a top-level __tests__ file while its source stays fails" {
    write_file __tests__/bar.test.js 'it("bar", () => {});'
    write_file bar.js 'module.exports = 1;'
    commit_all "add top-level test"
    git push --quiet origin feature:main
    git rm --quiet __tests__/bar.test.js
    commit_all "delete top-level test"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[deleted_test] __tests__/bar.test.js: source kept: bar.js"* ]]
}

@test "deleting a suffix-less test under __tests__ while its source stays fails" {
    write_file src/__tests__/baz.js 'it("baz", () => {});'
    write_file src/baz.js 'module.exports = 1;'
    commit_all "add baz"
    git push --quiet origin feature:main
    git rm --quiet src/__tests__/baz.js
    commit_all "delete baz test"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[deleted_test] src/__tests__/baz.js: source kept: src/baz.js"* ]]
}

@test "deleting a suffix-less test under __tests__ with its source passes" {
    write_file src/__tests__/baz.js 'it("baz", () => {});'
    write_file src/baz.js 'module.exports = 1;'
    commit_all "add baz"
    git push --quiet origin feature:main
    git rm --quiet src/__tests__/baz.js src/baz.js
    commit_all "delete baz"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "deleting a test together with its source passes" {
    git rm --quiet src/foo.test.ts src/foo.ts
    commit_all "delete feature"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "renaming a test file passes" {
    git mv src/foo.test.ts src/foo.spec.ts
    commit_all "rename test"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "patterns in Markdown are ignored" {
    write_file docs/testing.md 'Never use `--passWithNoTests` or `ignoreBuildErrors: true`.'
    commit_all "docs"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "an allow entry turns a block into a warning" {
    write_file next.config.js 'module.exports = { typescript: { ignoreBuildErrors: true } };'
    commit_all "ignore build errors"
    export PARAM_ALLOW="next.config.js"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN [ignore_build_errors_allowed] next.config.js:1"* ]]
}

@test "a repo-scoped allow entry applies only to that repo" {
    git rm --quiet src/foo.test.ts
    commit_all "delete test"
    export PARAM_ALLOW="other-lib:src/*.test.ts"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]

    export PARAM_ALLOW="my-lib:src/*.test.ts"
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "changing the guard's allow list fails" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"
    git push --quiet origin feature:main
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard:
          allow: next.config.js
      - test'
    commit_all "allow"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/config.yml"* ]]
}

@test "removing the guard from the config fails" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"
    git push --quiet origin feature:main
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - test'
    commit_all "remove guard"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/config.yml"* ]]
}

@test "changing the guard in another .circleci file fails" {
    write_file .circleci/other.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"
    git push --quiet origin feature:main
    write_file .circleci/other.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard:
          allow: next.config.js
      - test'
    commit_all "allow"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/other.yml"* ]]
}

@test "moving the guard's config file away fails" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"
    git push --quiet origin feature:main
    git mv .circleci/config.yml .circleci/unused.yml
    commit_all "move config"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/config.yml"* ]]
}

@test "introducing the guard without an allow list passes" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "introducing the guard with an allow list fails" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard:
          allow: next.config.js
      - test'
    commit_all "add guard with exception"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed]"* ]]
}

@test "introducing the guard with a flow-style allow list fails" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard: {allow: next.config.js}
      - test'
    write_file next.config.js 'module.exports = { typescript: { ignoreBuildErrors: true } };'
    commit_all "add guard with a flow-style exception"
    export PARAM_ALLOW="next.config.js"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/config.yml"* ]]
}

@test "editing other jobs in the config passes" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"
    git push --quiet origin feature:main
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test
      - lint'
    commit_all "add lint"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "the default branch is skipped" {
    export CIRCLE_BRANCH="main"
    git checkout --quiet main

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -r .status "$PARAM_REPORT_PATH")" = skipped_default_branch ]
}

@test "the default branch comes from origin's HEAD, not from main" {
    git push --quiet origin main:trunk
    git -C "$ORIGIN" symbolic-ref HEAD refs/heads/trunk
    write_file next.config.js 'module.exports = { typescript: { ignoreBuildErrors: true } };'
    commit_all "ignore build errors"

    export CIRCLE_BRANCH="main"
    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[ignore_build_errors] next.config.js:1"* ]]

    export CIRCLE_BRANCH="trunk"
    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -r .status "$PARAM_REPORT_PATH")" = skipped_default_branch ]
}

@test "an origin HEAD that names no branch fails closed" {
    git -C "$ORIGIN" symbolic-ref HEAD refs/heads/does-not-exist

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failing closed"* ]]
    [ "$(jq -r .status "$PARAM_REPORT_PATH")" = base_unresolved ]
}

@test "a missing origin fails closed" {
    git remote remove origin

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(jq -r .status "$PARAM_REPORT_PATH")" = base_unresolved ]
}

@test "adding a key to the guard invocation fails alongside the removal it hides" {
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard
      - test'
    commit_all "add guard"
    git push --quiet origin feature:main
    write_file .circleci/config.yml 'workflows:
  ci:
    jobs:
      - configurations/verification_guard:
          default_branch: feature
      - test'
    write_file next.config.js 'module.exports = { typescript: { ignoreBuildErrors: true } };'
    commit_all "point the guard at this branch"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/config.yml"* ]]
    [[ "$output" == *"[ignore_build_errors] next.config.js:1"* ]]
}

@test "an allow entry turns a tsconfig exclude and a deleted test into warnings" {
    export PARAM_ALLOW="tsconfig.json src/foo.test.ts"
    write_file tsconfig.json '{ "exclude": ["node_modules", "**/*.test.ts"] }'
    git rm --quiet src/foo.test.ts
    commit_all "allowed exceptions"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -c '[.warnings[] | [.rule, .path]]' "$PARAM_REPORT_PATH")" = \
        '[["tsconfig_test_exclude_allowed","tsconfig.json"],["deleted_test_allowed","src/foo.test.ts"]]' ]
    [ "$(jq '.blocked | length' "$PARAM_REPORT_PATH")" -eq 0 ]
}

@test "allow does not excuse a change to the guard's own config" {
    write_file .circleci/config.yml 'jobs:
  - verification_guard'
    commit_all "guard"
    git push --quiet origin feature:main
    export PARAM_ALLOW=".circleci/*"
    write_file .circleci/config.yml 'jobs: []'
    commit_all "remove guard"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[guard_config_changed] .circleci/config.yml"* ]]
}

@test "deleting a Go or pytest test while its source stays fails" {
    write_file pkg/calc.go 'package pkg'
    write_file pkg/calc_test.go 'package pkg'
    write_file app/calc.py 'x = 1'
    write_file app/test_calc.py 'def test_x(): pass'
    commit_all "go and python"
    git push --quiet origin feature:main
    git rm --quiet pkg/calc_test.go app/test_calc.py
    commit_all "delete tests"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[deleted_test] pkg/calc_test.go: source kept: pkg/calc.go"* ]]
    [[ "$output" == *"[deleted_test] app/test_calc.py: source kept: app/calc.py"* ]]
}

@test "a shallow checkout is deepened to find the base" {
    write_file src/bar.ts 'export const bar = 1;'
    commit_all "one"
    write_file src/bar.ts 'export const bar = 2; // eslint-disable-line'
    commit_all "two"
    git push --quiet origin feature
    git clone --quiet --depth 1 --branch feature "file://$ORIGIN" "$TEST_DIR/shallow"
    cd "$TEST_DIR/shallow"

    run_step "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(jq -r .base "$PARAM_REPORT_PATH")" = "$(git rev-parse origin/main)" ]
    [ "$(jq -r '.warnings[0].rule' "$PARAM_REPORT_PATH")" = suppression ]
}

@test "a branch with no history in common with the default branch fails closed" {
    git checkout --quiet --orphan unrelated
    commit_all "unrelated"

    run_step "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not resolve the base revision (default branch: main)"* ]]
    [ "$(jq -r .status "$PARAM_REPORT_PATH")" = base_unresolved ]
}
