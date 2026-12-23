#!/usr/bin/env bash
# Fails when copied parameter defaults or copied shell functions diverge.
#
# Each script in src/scripts/ is inlined into its run step with <<include>>,
# so scripts cannot share a file and carry their own copy of common functions.
#
# Usage: check-shared-defaults.sh [repository-root]   (default: .)
# Requires yq v4 (mikefarah) and jq, both present in the orb-tools/default
# executor. YAML2JSON overrides the YAML-to-JSON command.
set -euo pipefail

root="${1:-.}"
read -ra yaml2json <<< "${YAML2JSON:-yq -o=json .}"

param_default() {
  local file="$1"
  local key="$2"
  "${yaml2json[@]}" "${root}/${file}" | jq -er --arg key "${key}" '
    .parameters[$key].default // error("missing \($key)")
  '
}

expect_equal() {
  local label="$1"
  shift
  local expected="$1"
  shift
  local actual
  for actual in "$@"; do
    if [ "${actual}" != "${expected}" ]; then
      echo "shared default mismatch (${label}):" >&2
      echo "  expected: ${expected}" >&2
      echo "  actual:   ${actual}" >&2
      exit 1
    fi
  done
}

tag_regex_files=(
  src/commands/push_deploy_tag.yml
  src/commands/resolve_deploy_tag.yml
  src/commands/resolve_previous_deploy_tag.yml
  src/jobs/tag_release.yml
  src/jobs/github_release_from_deploy_tag.yml
)
tag_regex_values=()
for file in "${tag_regex_files[@]}"; do
  tag_regex_values+=("$(param_default "${file}" tag_regex)")
done
shell_tag_regex="$(sed -n "s/^    local default_regex='\\(.*\\)'$/\\1/p" \
  "${root}/src/scripts/push_deploy_tag.sh")"
if [ -z "${shell_tag_regex}" ]; then
  echo "push_deploy_tag.sh has no local default_regex fallback" >&2
  exit 1
fi
expect_equal tag_regex "${tag_regex_values[@]}" "${shell_tag_regex}"

command_glob="$(param_default src/commands/skip_unless_changed.yml deploy_tag_glob)"
job_glob="$(param_default src/jobs/tag_release.yml deploy_tag_glob)"
expect_equal deploy_tag_glob "${command_glob}" "${job_glob}"

for key in circleci_cli_version circleci_cli_sha256; do
  command_pin="$(param_default src/commands/generate_release_notes_from_deploy_diff.yml "${key}")"
  job_pin="$(param_default src/jobs/github_release_from_deploy_tag.yml "${key}")"
  expect_equal "${key}" "${command_pin}" "${job_pin}"
done

# Prints function $2 of script $1 without comments and indentation.
function_body() {
  sed -n "/^$2() {\$/,/^}\$/p" "$1" | sed -e 's/^[[:space:]]*//' -e '/^#/d'
}

# Every function name defined in more than one script must have one body.
# `main` and `resolve_base` are different functions that share a name.
while IFS= read -r name; do
  bodies=()
  while IFS= read -r script; do
    bodies+=("$(function_body "${script}" "${name}")")
  done < <(grep -l "^${name}() {\$" "${root}"/src/scripts/*.sh)
  expect_equal "function ${name}" "${bodies[@]}"
done < <(sed -n 's/^\([a-z_]*\)() {$/\1/p' "${root}"/src/scripts/*.sh | sort | uniq -d | grep -vx -e main -e resolve_base)

echo "shared defaults match"
