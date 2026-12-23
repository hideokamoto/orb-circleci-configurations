#!/usr/bin/env bats
# dependency_audit のスクリプト層テスト。
# audit_deps.sh: lockfile から pm を判定して <pm> audit を呼ぶ。
# chunk_audit_fix.sh: 監査が失敗したときだけ、重複を避けて Chunk を起動する。
# circleci / GitHub の API には出ない（stub_chunk_api が curl を置き換える）。

load test_helper

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
  WORK="$(mktemp -d)"
  STUBBIN="${WORK}/bin"
  mkdir -p "$STUBBIN"
  # Each stub records its own invocation (name + args) to STUB_LOG, so tests
  # can assert the audit command actually ran instead of grepping stdout —
  # which also contains the script's own pre-announcement of that command.
  export STUB_LOG="${WORK}/stub-calls.log"
  : >"$STUB_LOG"
  for pm in pnpm npm; do
    printf '#!/usr/bin/env bash\necho "%s $*" >>"%s"\nexit 0\n' "$pm" "$STUB_LOG" \
      >"${STUBBIN}/${pm}"
    chmod +x "${STUBBIN}/${pm}"
  done
  export PATH="${STUBBIN}:${PATH}"
  export BASH_ENV="${WORK}/bash_env"
  : >"$BASH_ENV"
  export DEP_AUDIT_LEVEL=high
  unset CIRCLE_TOKEN GITHUB_TOKEN DEP_AUDIT_PM_OVERRIDE
  cd "$WORK"
}

teardown() {
  rm -rf "$WORK"
}

# Leaves npm, node, sudo and jq but no pnpm on PATH, as in a job image without
# pnpm. The node stub answers the script's one `node -p` query, the pnpm
# version in packageManager, so the tests need no Node.js. `npm install -g`
# creates the pnpm it installed.
remove_pnpm_from_path() {
  local bin="${WORK}/npm-only-bin"
  mkdir -p "$bin"
  printf '#!/usr/bin/env bash\njq -r %s package.json\n' \
    "'.packageManager // \"\" | split(\"@\")[1:2] | join(\"\")'" >"${bin}/node"
  printf '#!/usr/bin/env bash\nexec "$@"\n' >"${bin}/sudo"
  cat >"${bin}/npm" <<EOF
#!/usr/bin/env bash
echo "npm \$*" >>"$STUB_LOG"
if [ "\$1" = install ]; then cp "${STUBBIN}/pnpm" "${bin}/pnpm"; fi
EOF
  chmod +x "${bin}"/*
  ln -s "$(command -v jq)" "${bin}/jq"
  export PATH="${bin}:/usr/bin:/bin"
}

# Sets up a failed npm audit and a curl that answers every API call
# chunk_audit_fix.sh makes. Each response is "<body>\n<HTTP status>" in
# $API_DIR/<name>, so a test overrides one by rewriting its file, and
# API_UNREACHABLE=<name> makes that call fail in curl itself. Requests are
# logged to $API_LOG as "<method> <url>", the headers sent to
# $API_DIR/<name>.headers and the trigger's body to $API_DIR/trigger.body.
stub_chunk_api() {
  export CIRCLE_TOKEN=circle-secret GITHUB_TOKEN=github-secret
  export DEP_AUDIT_PM=npm DEP_AUDIT_RESULT=failed
  export CIRCLE_BRANCH=main CIRCLE_PROJECT_USERNAME=hideokamoto CIRCLE_PROJECT_REPONAME=fixture
  export API_DIR="${WORK}/api" API_LOG="${WORK}/api.log" API_UNREACHABLE=""
  mkdir -p "$API_DIR"
  : >"$API_LOG"
  printf '[]\n200' >"${API_DIR}/pulls-1"
  printf '{"id":"p1","organization_id":"o1"}\n200' >"${API_DIR}/project"
  printf '{"items":[{"id":"d0","name":"build"},{"id":"d1","name":"chunk-task-pipeline"}]}\n200' >"${API_DIR}/definitions"
  printf '{"runId":"run-1"}\n202' >"${API_DIR}/trigger"
  cat >"${STUBBIN}/curl" <<'EOF'
#!/usr/bin/env bash
url="${@: -1}" method="" body="" headers=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    -H) headers+="$2"$'\n'; shift ;;
    -d) body="$2"; shift ;;
  esac
  shift
done
echo "$method $url" >>"$API_LOG"
case "$url" in
  https://api.github.com/repos/hideokamoto/fixture/pulls\?state=open\&base=main\&per_page=100\&page=*) name="pulls-${url##*=}" ;;
  https://circleci.com/api/v2/project/gh/hideokamoto/fixture) name=project ;;
  https://circleci.com/api/v2/projects/p1/pipeline-definitions) name=definitions ;;
  https://circleci.com/api/v2/agents/org/o1/project/p1/runs) name=trigger ;;
  *) exit 99 ;;
esac
[ "$name" != "$API_UNREACHABLE" ] || exit 7
printf '%s' "$headers" >"${API_DIR}/${name}.headers"
[ -z "$body" ] || printf '%s' "$body" >"${API_DIR}/${name}.body"
cat "${API_DIR}/${name}"
EOF
  chmod +x "${STUBBIN}/curl"
}

# Prints the summary exported for a later Slack step.
chunk_summary() {
  bash -c 'printf %s "$CHUNK_AUDIT_FIX_SUMMARY"'
}

# Asserts the step succeeded without triggering Chunk, and that the summary
# mentions $1.
assert_chunk_skipped() {
  [ "$status" -eq 0 ]
  ! grep -q '^POST' "$API_LOG" || false
  [[ "$(chunk_summary)" == *"$1"* ]]
}

@test "audit_deps.sh detects pnpm from pnpm-lock.yaml and runs pnpm audit" {
  printf '{"name":"fixture"}\n' >package.json
  touch pnpm-lock.yaml
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'package manager: pnpm'
  grep -q "DEP_AUDIT_PM='pnpm'" "$BASH_ENV"
  grep -q "DEP_AUDIT_RESULT='success'" "$BASH_ENV"
  grep -qx 'pnpm audit --audit-level=high' "$STUB_LOG"
}

@test "audit_deps.sh detects npm from package-lock.json and runs npm audit" {
  printf '{"name":"fixture"}\n' >package.json
  touch package-lock.json
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'package manager: npm'
  grep -q "DEP_AUDIT_PM='npm'" "$BASH_ENV"
  grep -q "DEP_AUDIT_RESULT='success'" "$BASH_ENV"
  grep -qx 'npm audit --audit-level=high' "$STUB_LOG"
}

@test "audit_deps.sh exports DEP_AUDIT_RESULT='failed' under bash -eo pipefail (CircleCI run semantics)" {
  # Regression: CircleCI `run` steps use `bash -eo pipefail`, where a failing
  # audit must not kill the script before DEP_AUDIT_RESULT reaches BASH_ENV.
  printf '{"name":"fixture"}\n' >package.json
  touch package-lock.json
  printf '#!/usr/bin/env bash\necho "npm $*" >>"%s"\nexit 1\n' "$STUB_LOG" >"${STUBBIN}/npm"
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 1 ]
  grep -q "DEP_AUDIT_RESULT='failed'" "$BASH_ENV"
}

@test "audit_deps.sh fails when nothing identifies a package manager" {
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -q 'cannot pick a package manager'
  [ ! -s "$STUB_LOG" ]
}

@test "audit_deps.sh fails explicitly when package.json has no lockfile, without exporting DEP_AUDIT_PM" {
  printf '{"name":"fixture"}\n' >package.json
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -q 'requires a lockfile'
  [ ! -s "$STUB_LOG" ]
  # Not exporting DEP_AUDIT_PM here is what makes chunk_audit_fix.sh's own
  # "skip when DEP_AUDIT_PM is unset" guard apply to this failure too,
  # instead of a later on_fail step asking Chunk to fix an npm audit that
  # never actually ran.
  ! grep -q 'DEP_AUDIT_PM' "$BASH_ENV" || false
}

@test "audit_deps.sh fails explicitly when DEP_AUDIT_PM_OVERRIDE=npm has no lockfile, without exporting DEP_AUDIT_PM" {
  export DEP_AUDIT_PM_OVERRIDE=npm
  printf '{"name":"fixture"}\n' >package.json
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -q 'requires a lockfile'
  [ ! -s "$STUB_LOG" ]
  ! grep -q 'DEP_AUDIT_PM' "$BASH_ENV" || false
}

@test "audit_deps.sh detects yarn from yarn.lock even with a package.json present, and refuses to audit it" {
  printf '{"name":"fixture"}\n' >package.json
  touch yarn.lock
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -q 'package manager: yarn'
  echo "$output" | grep -q 'is not supported'
  [ ! -s "$STUB_LOG" ]
}

@test "audit_deps.sh detects bun from bun.lock even with a package.json present, and refuses to audit it" {
  printf '{"name":"fixture"}\n' >package.json
  touch bun.lock
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -q 'package manager: bun'
  echo "$output" | grep -q 'is not supported'
  [ ! -s "$STUB_LOG" ]
}

@test "audit_deps.sh prefers npm's own lockfile over a coexisting yarn.lock" {
  printf '{"name":"fixture"}\n' >package.json
  touch package-lock.json yarn.lock
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'package manager: npm'
  grep -qx 'npm audit --audit-level=high' "$STUB_LOG"
}

@test "chunk_audit_fix.sh triggers a Chunk run for the failed audit" {
  stub_chunk_api
  export DEP_AUDIT_LEVEL=critical
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://app.circleci.com/agents/gh/hideokamoto/chat/run-1"* ]]
  [[ "$(chunk_summary)" == *"/chat/run-1" ]]

  body="${API_DIR}/trigger.body"
  jq -e '.definition_id == "d1" and .checkout_branch == "main" and .agent_type == "prompt"
    and .parameters["create-new-branch"] and .parameters["custom-prompt"] == .stats.prompt' "$body"
  prompt="$(jq -r '.parameters["custom-prompt"]' "$body")"
  [[ "$prompt" == *"(npm audit --audit-level=critical) failed on branch main"* ]]
  [[ "$prompt" == *'`npm audit fix --package-lock-only`'* ]]
  [[ "$prompt" == *'starting `fix(deps):`'* ]]
  [[ "$prompt" == *'the final `npm audit` output'* ]]
  [[ "$prompt" != *pnpm* ]]
}

@test "chunk_audit_fix.sh gives pnpm-specific instructions for a pnpm audit" {
  stub_chunk_api
  export DEP_AUDIT_PM=pnpm
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  prompt="$(jq -r '.parameters["custom-prompt"]' "${API_DIR}/trigger.body")"
  [[ "$prompt" == *"(pnpm audit --audit-level=high) failed on branch main"* ]]
  [[ "$prompt" == *'`pnpm audit --fix`'* ]]
  [[ "$prompt" == *'the final `pnpm audit` output'* ]]
  [[ "$prompt" != *package-lock* ]]
}

@test "chunk_audit_fix.sh sends each token only to its own API" {
  stub_chunk_api
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  grep -qx 'Authorization: Bearer github-secret' "${API_DIR}/pulls-1.headers"
  ! grep -q circle-secret "${API_DIR}/pulls-1.headers" || false
  for name in project definitions trigger; do
    grep -qx 'Circle-Token: circle-secret' "${API_DIR}/${name}.headers"
    ! grep -q github-secret "${API_DIR}/${name}.headers" || false
  done
  [[ "$output" != *-secret* ]]
}

@test "chunk_audit_fix.sh skips when Chunk's fix PR is already open" {
  stub_chunk_api
  printf '[{"user":{"login":"circleci-app[bot]"},"title":"fix(deps): bump a","html_url":"https://example.test/pr/1"}]\n200' >"${API_DIR}/pulls-1"
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  assert_chunk_skipped 'https://example.test/pr/1'
}

@test "chunk_audit_fix.sh finds a fix PR on the second page" {
  stub_chunk_api
  { jq -nc '[range(100) | {user: {login: "someone"}, title: "feat: \(.)", html_url: "u"}]'; printf 200; } >"${API_DIR}/pulls-1"
  printf '[{"user":{"login":"circleci-app[bot]"},"title":"fix(deps): bump a","html_url":"https://example.test/pr/101"}]\n200' >"${API_DIR}/pulls-2"
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  assert_chunk_skipped 'https://example.test/pr/101'
}

@test "chunk_audit_fix.sh ignores PRs by other authors or with other titles" {
  stub_chunk_api
  printf '[{"user":{"login":"someone"},"title":"fix(deps): bump a","html_url":"u"},{"user":{"login":"circleci-app[bot]"},"title":"feat: b","html_url":"u"}]\n200' >"${API_DIR}/pulls-1"
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  grep -q '^POST' "$API_LOG"
}

@test "chunk_audit_fix.sh skips when an API it needs answers with an error" {
  for name in pulls-1 project definitions; do
    stub_chunk_api
    printf '{}\n503' >"${API_DIR}/${name}"
    run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
    assert_chunk_skipped 'HTTP 503'
  done
}

@test "chunk_audit_fix.sh skips when an API it needs cannot be reached" {
  for name in pulls-1 project definitions; do
    stub_chunk_api
    API_UNREACHABLE="$name"
    run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
    assert_chunk_skipped 'HTTP 0'
  done
}

@test "chunk_audit_fix.sh skips when the project has no Chunk definition" {
  stub_chunk_api
  printf '{"items":[{"id":"d0","name":"build"}]}\n200' >"${API_DIR}/definitions"
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  assert_chunk_skipped 'chunk-task-pipeline'
}

@test "chunk_audit_fix.sh skips a package manager it has no instructions for" {
  stub_chunk_api
  export DEP_AUDIT_PM=yarn
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  assert_chunk_skipped "'yarn'"
}

@test "chunk_audit_fix.sh fails when the trigger is rejected or cannot be reached" {
  stub_chunk_api
  printf '{"message":"no credits"}\n402' >"${API_DIR}/trigger"
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *'trigger failed (HTTP 402): {"message":"no credits"}'* ]]
  [[ "$(chunk_summary)" == *"HTTP 402"* ]]

  API_UNREACHABLE=trigger
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *'trigger failed (HTTP 0)'* ]]
}

@test "chunk_audit_fix.sh skips cleanly when CIRCLE_TOKEN is unset" {
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'CIRCLE_TOKEN'
  grep -q 'CHUNK_AUDIT_FIX_SUMMARY' "$BASH_ENV"
}

@test "chunk_audit_fix.sh skips cleanly when DEP_AUDIT_PM is unset" {
  export CIRCLE_TOKEN=dummy GITHUB_TOKEN=dummy
  unset DEP_AUDIT_PM
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'DEP_AUDIT_PM'
  grep -q 'CHUNK_AUDIT_FIX_SUMMARY' "$BASH_ENV"
}

@test "audit_deps.sh refuses to npm install -g pnpm when packageManager is not an exact version" {
  remove_pnpm_from_path
  printf '{"packageManager":"pnpm@npm:evil-pkg@1.0.0"}\n' >package.json
  touch pnpm-lock.yaml
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -qF "must pin an exact pnpm version (got 'npm:evil-pkg')"
  [ ! -s "$STUB_LOG" ]
}

@test "audit_deps.sh refuses pnpm global install when packageManager is missing a pin" {
  remove_pnpm_from_path
  printf '{}\n' >package.json
  touch pnpm-lock.yaml
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 2 ]
  echo "$output" | grep -qF "must pin an exact pnpm version (got '')"
  [ ! -s "$STUB_LOG" ]
}

@test "audit_deps.sh installs the pnpm version pinned in packageManager when pnpm is missing" {
  remove_pnpm_from_path
  printf '{"packageManager":"pnpm@10.12.1+sha512.abc123"}\n' >package.json
  touch pnpm-lock.yaml
  run_step "${REPO_ROOT}/src/scripts/audit_deps.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_LOG")" = "npm install -g pnpm@10.12.1
pnpm audit --audit-level=high" ]
}

@test "chunk_audit_fix.sh skips cleanly when DEP_AUDIT_RESULT is not 'failed'" {
  # Simulates a caller-defined job where some unrelated step fails after a
  # *successful* audit: on_fail still runs this script, but DEP_AUDIT_PM
  # alone (left over from the successful audit) must not be enough to
  # trigger Chunk.
  export CIRCLE_TOKEN=dummy GITHUB_TOKEN=dummy DEP_AUDIT_PM=npm DEP_AUDIT_RESULT=success
  run_step "${REPO_ROOT}/src/scripts/chunk_audit_fix.sh"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'DEP_AUDIT_RESULT'
  grep -q 'CHUNK_AUDIT_FIX_SUMMARY' "$BASH_ENV"
}
