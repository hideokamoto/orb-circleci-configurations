#!/usr/bin/env bats
# Tests .circleci/scripts/check-shared-defaults.sh. Fixtures are JSON
# (valid YAML), read with YAML2JSON=cat so the tests need jq but not yq.

setup() {
  CHECK="${BATS_TEST_DIRNAME}/../../.circleci/scripts/check-shared-defaults.sh"
  ROOT="$(mktemp -d)"
  mkdir -p "${ROOT}/src/commands" "${ROOT}/src/jobs" "${ROOT}/src/scripts"
  export YAML2JSON=cat
  printf "%s\n" "    local default_regex='^same$'" > "${ROOT}/src/scripts/push_deploy_tag.sh"
}

teardown() {
  rm -rf "${ROOT}"
}

write_params() {
  local path="$1"
  jq -n --argjson params "$2" '{parameters: $params}' > "${ROOT}/${path}"
}

tag_regex_json='{"tag_regex":{"default":"^same$"}}'
glob_json='{"deploy_tag_glob":{"default":"[0-9]*"}}'
cli_json='{"circleci_cli_version":{"default":"1.2.3"},"circleci_cli_sha256":{"default":"abc"}}'

write_tree() {
  local release_job_params="$1"
  local skip_params="$2"
  local notes_params="$3"
  write_params src/commands/push_deploy_tag.yml "${tag_regex_json}"
  write_params src/commands/resolve_deploy_tag.yml "${tag_regex_json}"
  write_params src/commands/resolve_previous_deploy_tag.yml "${tag_regex_json}"
  write_params src/jobs/tag_release.yml "${release_job_params}"
  write_params src/jobs/github_release_from_deploy_tag.yml "$(jq -cn --argjson a "${tag_regex_json}" --argjson b "${notes_params}" '$a * $b')"
  write_params src/commands/skip_unless_changed.yml "${skip_params}"
  write_params src/commands/generate_release_notes_from_deploy_diff.yml "${notes_params}"
}

@test "fails when both deploy_tag_glob defaults are missing" {
  write_tree "${tag_regex_json}" '{}' "${cli_json}"
  run bash "${CHECK}" "${ROOT}"
  [ "$status" -ne 0 ]
  [[ "$output" != *"shared defaults match"* ]]
}

@test "fails when both CircleCI CLI pin defaults are missing" {
  write_tree "$(jq -cn --argjson a "${tag_regex_json}" --argjson b "${glob_json}" '$a * $b')" "${glob_json}" '{}'
  run bash "${CHECK}" "${ROOT}"
  [ "$status" -ne 0 ]
  [[ "$output" != *"shared defaults match"* ]]
}

@test "passes when the copied defaults match" {
  write_tree "$(jq -cn --argjson a "${tag_regex_json}" --argjson b "${glob_json}" '$a * $b')" "${glob_json}" "${cli_json}"
  run bash "${CHECK}" "${ROOT}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"shared defaults match"* ]]
}

@test "fails when copies of a function differ between scripts" {
  write_tree "$(jq -cn --argjson a "${tag_regex_json}" --argjson b "${glob_json}" '$a * $b')" "${glob_json}" "${cli_json}"
  printf 'is_true() {\n    [ "$1" = 1 ]\n}\n' > "${ROOT}/src/scripts/a.sh"
  # Indentation and comments may differ.
  printf 'is_true() {\n  # comment\n  [ "$1" = 1 ]\n}\n' > "${ROOT}/src/scripts/b.sh"
  run bash "${CHECK}" "${ROOT}"
  [ "$status" -eq 0 ]

  printf 'is_true() {\n  [ "$1" = true ]\n}\n' > "${ROOT}/src/scripts/b.sh"
  run bash "${CHECK}" "${ROOT}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"function is_true"* ]]
}
