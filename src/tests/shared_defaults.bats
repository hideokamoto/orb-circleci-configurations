#!/usr/bin/env bats
# The deploy-tag pattern and the standalone CircleCI CLI pin are each one
# fact copied into several parameter defaults. Orb source files cannot share
# a YAML anchor. These tests fail when the copies diverge.

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
}

# Prints the scalar default of one key under `parameters:`.
# Keys in this orb are indented two spaces. The default line is the next
# `default:` before the following parameter key.
yaml_param_default() {
  local file="$1"
  local key="$2"
  awk -v key="${key}" '
    $0 == "  " key ":" { inkey = 1; next }
    inkey && $0 ~ /^  [A-Za-z0-9_]+:$/ { exit 1 }
    inkey && $0 ~ /^    default:/ {
      value = $0
      sub(/^    default:[[:space:]]*/, "", value)
      q = substr(value, 1, 1)
      if ((q == "\"" || q == "'\''") && substr(value, length(value), 1) == q) {
        value = substr(value, 2, length(value) - 2)
      }
      print value
      found = 1
      exit
    }
    END { if (!found) exit 1 }
  ' "${file}"
}

@test "tag_regex defaults are one pattern, including the push script fallback" {
  local files=(
    "${REPO_ROOT}/src/commands/push_deploy_tag.yml"
    "${REPO_ROOT}/src/commands/resolve_deploy_tag.yml"
    "${REPO_ROOT}/src/commands/resolve_previous_deploy_tag.yml"
    "${REPO_ROOT}/src/jobs/tag_release.yml"
    "${REPO_ROOT}/src/jobs/github_release_from_deploy_tag.yml"
  )
  local expected actual file
  expected="$(yaml_param_default "${files[0]}" tag_regex)"
  [ -n "${expected}" ]
  for file in "${files[@]:1}"; do
    actual="$(yaml_param_default "${file}" tag_regex)"
    [ "${actual}" = "${expected}" ]
  done

  actual="$(sed -n "s/^    local default_regex='\\(.*\\)'$/\\1/p" \
    "${REPO_ROOT}/src/scripts/push_deploy_tag.sh")"
  [ "${actual}" = "${expected}" ]
}

@test "deploy_tag_glob defaults match on skip_unless_changed and tag_release" {
  local command_file="${REPO_ROOT}/src/commands/skip_unless_changed.yml"
  local job_file="${REPO_ROOT}/src/jobs/tag_release.yml"
  [ "$(yaml_param_default "${command_file}" deploy_tag_glob)" = \
    "$(yaml_param_default "${job_file}" deploy_tag_glob)" ]
}

@test "circleci CLI version and sha256 defaults match on the command and the job" {
  local command_file="${REPO_ROOT}/src/commands/generate_release_notes_from_deploy_diff.yml"
  local job_file="${REPO_ROOT}/src/jobs/github_release_from_deploy_tag.yml"
  local key
  for key in circleci_cli_version circleci_cli_sha256; do
    [ "$(yaml_param_default "${command_file}" "${key}")" = \
      "$(yaml_param_default "${job_file}" "${key}")" ]
  done
}
