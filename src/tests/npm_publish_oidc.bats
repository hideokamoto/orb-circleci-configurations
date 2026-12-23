#!/usr/bin/env bats
# Unit tests for src/scripts/npm_publish_oidc.sh.
#
# The script talks to the CircleCI build-agent CLI only, invoked by full path
# (CIRCLECI_CLI_PATH overrides the default /usr/bin/circleci so it can point
# at a stub here) for both `env subst` and `run oidc get`. The stub passes
# `env subst` input through unchanged and records only the `run oidc get`
# argv, so the test needs no real `circleci` binary on PATH.
#
# `publish_command` is exercised via a marker file rather than relying on
# stdout parsing, so assertions about "was publish invoked" and "did the
# token leak" stay independent of each other.

load test_helper

# bats-core hook run before every @test in this file.
#
# Arguments: none. Side effects: creates a per-test temp dir holding a stub
# build-agent CLI (its recorded argv and emitted token are controlled per
# test via STUB_CLI_ARGS_FILE / STUB_OIDC_TOKEN), points CIRCLECI_CLI_PATH
# at that stub, and pre-seeds NODE_AUTH_TOKEN / NPM_TOKEN so tests can assert
# the script clears them.
setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/src/scripts/npm_publish_oidc.sh"

  TEST_TMPDIR="$(mktemp -d)"
  MARKER_FILE="${TEST_TMPDIR}/publish-called"

  # A fake build-agent CLI. Its behavior (token value / exit code) is
  # controlled per-test via env vars read by the stub itself, and the real
  # script is told to use it via CIRCLECI_CLI_PATH instead of /usr/bin/circleci.
  STUB_CLI="${TEST_TMPDIR}/circleci-stub"
  cat > "${STUB_CLI}" <<'STUB'
#!/usr/bin/env bash
# `env subst <value>`: pass the value through unchanged.
if [ "${1-}" = "env" ] && [ "${2-}" = "subst" ]; then
  printf '%s' "${3-}"
  exit 0
fi
# Otherwise emulate `circleci run oidc get --claims '...'`: record argv,
# then print STUB_OIDC_TOKEN (possibly empty).
echo "$*" > "${STUB_CLI_ARGS_FILE}"
printf '%s' "${STUB_OIDC_TOKEN-}"
STUB
  chmod +x "${STUB_CLI}"

  export CIRCLECI_CLI_PATH="${STUB_CLI}"
  export STUB_CLI_ARGS_FILE="${TEST_TMPDIR}/cli-args"

  # Make sure legacy token vars pre-exist so we can assert the script clears
  # them before the publish_command runs (mirrors a repo mid-migration off
  # static npm tokens).
  export NODE_AUTH_TOKEN="stale-node-auth-token"
  export NPM_TOKEN="stale-npm-token"

  unset NPM_ID_TOKEN
}

# bats-core hook run after every @test in this file.
#
# Arguments: none. Side effects: removes the per-test temp dir created by
# setup() and unsets every env var setup()/the tests export, so state never
# leaks between tests.
teardown() {
  rm -rf "${TEST_TMPDIR}"
  unset CIRCLECI_CLI_PATH STUB_CLI_ARGS_FILE STUB_OIDC_TOKEN
  unset NODE_AUTH_TOKEN NPM_TOKEN PARAM_AUDIENCE PARAM_PUBLISH_COMMAND
}

@test "publishes and exports NPM_ID_TOKEN to publish_command without leaking it to the log" {
  export STUB_OIDC_TOKEN="s3cr3t-oidc-token-value"
  export PARAM_AUDIENCE="npm:registry.npmjs.org"
  # Assert the token actually reached the publish command's environment
  # (functional correctness) via a marker file, rather than by echoing the
  # token itself (which is exactly what must not happen).
  export PARAM_PUBLISH_COMMAND="[ \"\${NPM_ID_TOKEN}\" = \"${STUB_OIDC_TOKEN}\" ] && touch '${MARKER_FILE}'"

  run_step "${SCRIPT}"

  [ "$status" -eq 0 ]
  [ -f "${MARKER_FILE}" ]
  # The raw token value must never appear in stdout/stderr.
  [[ "$output" != *"${STUB_OIDC_TOKEN}"* ]]
}

@test "fails fast with exit 1 and does not run publish_command when the OIDC token is empty" {
  export STUB_OIDC_TOKEN=""
  export PARAM_AUDIENCE="npm:registry.npmjs.org"
  export PARAM_PUBLISH_COMMAND="touch '${MARKER_FILE}'"

  run_step "${SCRIPT}"

  [ "$status" -eq 1 ]
  [ ! -f "${MARKER_FILE}" ]
  [[ "$output" == *"Failed to acquire OIDC token"* ]]
  [[ "$output" == *"NPM_ID_TOKEN is empty"* ]]
}

@test "clears NODE_AUTH_TOKEN and NPM_TOKEN before invoking publish_command" {
  export STUB_OIDC_TOKEN="token-for-unset-check"
  export PARAM_AUDIENCE="npm:registry.npmjs.org"
  export PARAM_PUBLISH_COMMAND="[ -z \"\${NODE_AUTH_TOKEN-}\" ] && [ -z \"\${NPM_TOKEN-}\" ] && touch '${MARKER_FILE}'"

  run_step "${SCRIPT}"

  [ "$status" -eq 0 ]
  [ -f "${MARKER_FILE}" ]
}

@test "legacy tokens re-exported via BASH_ENV do not reach publish_command" {
  # CircleCI persists step-to-step env through $BASH_ENV, and the child bash
  # that runs publish_command re-sources it. An earlier step's legacy token
  # export must not come back for the publish command, while other BASH_ENV
  # exports and NPM_ID_TOKEN must still be visible.
  export BASH_ENV="${TEST_TMPDIR}/bash_env"
  {
    echo 'export NPM_TOKEN="legacy-npm-token-from-bash-env"'
    echo 'export NODE_AUTH_TOKEN="legacy-node-auth-token-from-bash-env"'
    echo 'export EARLIER_STEP_VALUE="kept"'
  } > "${BASH_ENV}"
  export STUB_OIDC_TOKEN="token-for-bash-env-check"
  export PARAM_AUDIENCE="npm:registry.npmjs.org"
  export PARAM_PUBLISH_COMMAND="[ -z \"\${NODE_AUTH_TOKEN-}\" ] && [ -z \"\${NPM_TOKEN-}\" ] && [ \"\${EARLIER_STEP_VALUE-}\" = kept ] && [ \"\${NPM_ID_TOKEN-}\" = token-for-bash-env-check ] && touch '${MARKER_FILE}'"

  run_step "${SCRIPT}"
  unset BASH_ENV

  [ "$status" -eq 0 ]
  [ -f "${MARKER_FILE}" ]
}

@test "legacy tokens from BASH_ENV stay out of a bash started by publish_command" {
  # publish_command may itself start bash (`bash -c ...`, a bash-shebang
  # publish script); that bash must not re-read BASH_ENV and get the legacy
  # tokens back either.
  export BASH_ENV="${TEST_TMPDIR}/bash_env"
  {
    echo 'export NPM_TOKEN="legacy-npm-token-from-bash-env"'
    echo 'export NODE_AUTH_TOKEN="legacy-node-auth-token-from-bash-env"'
    echo 'export EARLIER_STEP_VALUE="kept"'
  } > "${BASH_ENV}"
  cat > "${TEST_TMPDIR}/publish.sh" <<SCRIPT
#!/usr/bin/env bash
[ -z "\${NODE_AUTH_TOKEN-}" ] && [ -z "\${NPM_TOKEN-}" ] && [ "\${EARLIER_STEP_VALUE-}" = kept ] && [ "\${NPM_ID_TOKEN-}" = token-for-nested-bash-check ] && touch '${MARKER_FILE}'
SCRIPT
  chmod +x "${TEST_TMPDIR}/publish.sh"
  export STUB_OIDC_TOKEN="token-for-nested-bash-check"
  export PARAM_AUDIENCE="npm:registry.npmjs.org"
  export PARAM_PUBLISH_COMMAND="bash -c '${TEST_TMPDIR}/publish.sh'"

  run_step "${SCRIPT}"
  unset BASH_ENV

  [ "$status" -eq 0 ]
  [ -f "${MARKER_FILE}" ]
}

@test "publish_command is fully overridable (e.g. Changesets monorepo publish)" {
  export STUB_OIDC_TOKEN="token-for-command-override"
  export PARAM_AUDIENCE="npm:registry.npmjs.org"
  export PARAM_PUBLISH_COMMAND="echo changeset-publish-ran > '${MARKER_FILE}'"

  run_step "${SCRIPT}"

  [ "$status" -eq 0 ]
  [ -f "${MARKER_FILE}" ]
  [ "$(cat "${MARKER_FILE}")" = "changeset-publish-ran" ]
}

@test "requests the OIDC token with the audience parameter as the aud claim" {
  export STUB_OIDC_TOKEN="token-for-audience-check"
  export PARAM_AUDIENCE="npm:custom-registry.example.com"
  export PARAM_PUBLISH_COMMAND="true"

  run_step "${SCRIPT}"

  [ "$status" -eq 0 ]
  run cat "${STUB_CLI_ARGS_FILE}"
  [[ "$output" == *'run oidc get --claims {"aud":"npm:custom-registry.example.com"}'* ]]
}

@test "OIDC claims JSON is not extended when audience contains a double quote" {
  export STUB_OIDC_TOKEN="token-for-jq-claims"
  export PARAM_AUDIENCE='npm:evil","extra":"injected'
  export PARAM_PUBLISH_COMMAND="true"

  run_step "${SCRIPT}"

  [ "$status" -eq 0 ]
  run cat "${STUB_CLI_ARGS_FILE}"
  [[ "$output" == *'run oidc get --claims {"aud":"npm:evil\",\"extra\":\"injected"}'* ]]
}

