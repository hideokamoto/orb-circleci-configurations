#!/usr/bin/env bats
# Unit tests for scripts/push_deploy_tag.sh: creates a date-stamped release
# tag ("<date_format>-<short-sha>") through the GitHub API, and skips without
# erroring when an equivalent tag already exists.
#
# The tests use a filesystem-backed `gh` stub. The stub models the parts of
# `gh api` that the script depends on, including the fact that the repository
# tags endpoint returns at most 100 items unless `--paginate` is used. No
# test talks to GitHub or needs git push credentials.

setup() {
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/src/scripts/push_deploy_tag.sh"

  TEST_DIR="$(mktemp -d)"
  FAKE_GH_STATE="${TEST_DIR}/gh-state"
  mkdir -p "${FAKE_GH_STATE}"
  touch "${FAKE_GH_STATE}/refs.tsv" "${FAKE_GH_STATE}/objects.tsv" \
    "${FAKE_GH_STATE}/taglist.tsv" "${FAKE_GH_STATE}/calls.log"
  export FAKE_GH_STATE

  CIRCLE_SHA1="0123456789abcdef0123456789abcdef01234567"
  OTHER_SHA="abcdef0123456789abcdef0123456789abcdef01"
  export CIRCLE_SHA1 OTHER_SHA
  export CIRCLE_PROJECT_USERNAME="owner"
  export CIRCLE_PROJECT_REPONAME="repo"

  GH_CLI="${TEST_DIR}/gh"
  cat > "${GH_CLI}" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

state="${FAKE_GH_STATE:?FAKE_GH_STATE is required}"
printf '%s\n' "$*" >> "${state}/calls.log"

if [ "${1:-}" != "api" ]; then
  echo "gh-stub: unsupported invocation: $*" >&2
  exit 1
fi
shift

endpoint=""
method="GET"
paginate=0
fields=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --paginate)
      paginate=1
      shift
      ;;
    --jq)
      shift 2
      ;;
    -X | --method)
      method="$2"
      shift 2
      ;;
    -f | --field)
      fields+=("$2")
      shift 2
      ;;
    *)
      if [ -z "${endpoint}" ]; then
        endpoint="$1"
      fi
      shift
      ;;
  esac
done

add_lightweight_ref() {
  local name="$1"
  local sha="$2"
  printf '%s\tcommit\t%s\n' "${name}" "${sha}" >> "${state}/refs.tsv"
  printf '%s\t%s\n' "${name}" "${sha}" >> "${state}/taglist.tsv"
}

ref_exists() {
  local name="$1"
  awk -F '\t' -v tag="${name}" '$1 == tag { found=1 } END { exit !found }' "${state}/refs.tsv"
}

urldecode() {
  local input="$1"
  input="${input//%/\\x}"
  printf '%b' "${input}"
}

case "${endpoint}" in
  repos/owner/repo/tags)
    if [ "${paginate}" -eq 1 ]; then
      cat "${state}/taglist.tsv"
    else
      head -n 100 "${state}/taglist.tsv"
    fi
    ;;
  repos/owner/repo/git/ref/tags/*)
    tag="$(urldecode "${endpoint##*/}")"
    if ! awk -F '\t' -v tag="${tag}" '$1 == tag { print $2 "\t" $3; found=1 } END { exit !found }' "${state}/refs.tsv"; then
      echo "gh-stub: ref not found: ${tag}" >&2
      exit 1
    fi
    ;;
  repos/owner/repo/git/tags/*)
    object_sha="${endpoint##*/}"
    if ! awk -F '\t' -v sha="${object_sha}" '$1 == sha { print $2 "\t" $3; found=1 } END { exit !found }' "${state}/objects.tsv"; then
      echo "gh-stub: object not found: ${object_sha}" >&2
      exit 1
    fi
    ;;
  repos/owner/repo/git/refs)
    if [ "${method}" != "POST" ]; then
      echo "gh-stub: git/refs requires POST" >&2
      exit 1
    fi
    ref=""
    sha=""
    for field in "${fields[@]}"; do
      case "${field}" in
        ref=*) ref="${field#ref=}" ;;
        sha=*) sha="${field#sha=}" ;;
      esac
    done
    tag="${ref#refs/tags/}"
    if [ -z "${tag}" ] || [ -z "${sha}" ]; then
      echo "gh-stub: POST git/refs missing ref or sha" >&2
      exit 1
    fi
    if [ "${FAKE_GH_POST_FAIL:-0}" = "1" ]; then
      echo "gh-stub: simulated API failure" >&2
      exit 22
    fi
    if [ "${FAKE_GH_POST_CONFLICT:-0}" = "1" ]; then
      add_lightweight_ref "${tag}" "${sha}"
      echo "gh-stub: simulated concurrent ref creation" >&2
      exit 22
    fi
    if ref_exists "${tag}"; then
      echo "gh-stub: reference already exists" >&2
      exit 22
    fi
    add_lightweight_ref "${tag}" "${sha}"
    printf '{"ref":"refs/tags/%s"}\n' "${tag}"
    ;;
  *)
    echo "gh-stub: unsupported endpoint: ${endpoint}" >&2
    exit 1
    ;;
esac
STUB
  chmod +x "${GH_CLI}"
  export GH_CLI

  # Stub for the `circleci` CLI: push_deploy_tag.sh only calls
  # `"$CIRCLECI_CLI" env subst <string>`, so the stub only needs to
  # support that, echoing the string back verbatim.
  CIRCLECI_CLI="${TEST_DIR}/circleci-stub"
  cat > "${CIRCLECI_CLI}" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "env" ] && [ "$2" = "subst" ]; then
  printf '%s' "$3"
  exit 0
fi
echo "circleci-stub: unsupported invocation: $*" >&2
exit 1
STUB
  chmod +x "${CIRCLECI_CLI}"
  export CIRCLECI_CLI

  source "${SCRIPT}"
}

teardown() {
  cd /
  rm -rf "${TEST_DIR}"
}

add_lightweight_tag() {
  local name="$1"
  local sha="$2"
  printf '%s\tcommit\t%s\n' "${name}" "${sha}" >> "${FAKE_GH_STATE}/refs.tsv"
  printf '%s\t%s\n' "${name}" "${sha}" >> "${FAKE_GH_STATE}/taglist.tsv"
}

add_annotated_tag() {
  local name="$1"
  local target_sha="$2"
  local object_sha="$3"
  printf '%s\ttag\t%s\n' "${name}" "${object_sha}" >> "${FAKE_GH_STATE}/refs.tsv"
  printf '%s\tcommit\t%s\n' "${object_sha}" "${target_sha}" >> "${FAKE_GH_STATE}/objects.tsv"
  printf '%s\t%s\n' "${name}" "${target_sha}" >> "${FAKE_GH_STATE}/taglist.tsv"
}

post_count() {
  grep -c 'repos/owner/repo/git/refs' "${FAKE_GH_STATE}/calls.log" || true
}

assert_no_post() {
  if grep -q 'repos/owner/repo/git/refs' "${FAKE_GH_STATE}/calls.log"; then
    echo "expected no POST to git/refs, but calls were:" >&2
    cat "${FAKE_GH_STATE}/calls.log" >&2
    return 1
  fi
}

assert_remote_lightweight_tag() {
  local name="$1"
  local sha="$2"
  awk -F '\t' -v tag="${name}" -v sha="${sha}" \
    '$1 == tag && $2 == "commit" && $3 == sha { found=1 } END { exit !found }' \
    "${FAKE_GH_STATE}/refs.tsv"
}

@test "creates a tag through the GitHub API when none exists yet" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="1"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"Created deploy tag 2099.01.02-${CIRCLE_SHA1:0:7}"* ]]

  assert_remote_lightweight_tag "2099.01.02-${CIRCLE_SHA1:0:7}" "${CIRCLE_SHA1}"
  [ "$(post_count)" -eq 1 ]
}

@test "skips without error when the exact tag already exists" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="1"
  expected_tag="2099.01.02-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "${expected_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists on remote, skipping"* ]]
  assert_no_post
}

@test "does not treat a similarly-named tag as already existing" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="1"
  expected_tag="2099.01.02-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "decoy/${expected_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]

  assert_remote_lightweight_tag "${expected_tag}" "${CIRCLE_SHA1}"
  assert_remote_lightweight_tag "decoy/${expected_tag}" "${CIRCLE_SHA1}"
}

@test "honors a custom date_format and sha_length" {
  export PARAM_DATE_FORMAT="%Y-%m-%d"
  export PARAM_SHA_LENGTH="10"
  export PARAM_REUSE_EXISTING_TAG="1"

  run push_deploy_tag
  [ "$status" -eq 0 ]

  expected_tag="$(date -u +%Y-%m-%d)-${CIRCLE_SHA1:0:10}"
  assert_remote_lightweight_tag "${expected_tag}" "${CIRCLE_SHA1}"
}

@test "running twice in a row is idempotent" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="1"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists on remote, skipping"* ]]
  [ "$(post_count)" -eq 1 ]
}

@test "rejects a sha_length of 0" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="0"

  run push_deploy_tag
  [ "$status" -eq 1 ]
  [[ "$output" == *"sha_length must be an integer between 1 and"* ]]
  assert_no_post
}

@test "rejects a negative sha_length" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="-1"

  run push_deploy_tag
  [ "$status" -eq 1 ]
  [[ "$output" == *"sha_length must be an integer between 1 and"* ]]
  assert_no_post
}

@test "recovers when a concurrent job already created the same tag for the same commit" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="1"
  export FAKE_GH_POST_CONFLICT="1"

  run push_deploy_tag
  unset FAKE_GH_POST_CONFLICT

  [ "$status" -eq 0 ]
  [[ "$output" == *"created concurrently"* ]]
  assert_remote_lightweight_tag "2099.01.02-${CIRCLE_SHA1:0:7}" "${CIRCLE_SHA1}"
}

@test "still fails when ref creation is rejected and the tag is not found on recheck" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="1"
  export FAKE_GH_POST_FAIL="1"

  run push_deploy_tag
  unset FAKE_GH_POST_FAIL

  [ "$status" -eq 22 ]
  [[ "$output" != *"created concurrently"* ]]
  ! assert_remote_lightweight_tag "2099.01.02-${CIRCLE_SHA1:0:7}" "${CIRCLE_SHA1}"
}

@test "skips when the commit already has a deploy tag from an earlier day (#94)" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
  export PARAM_REUSE_EXISTING_TAG="1"
  old_tag="2020.01.01-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "${old_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already has deploy tag ${old_tag}"* ]]
  assert_no_post
}

@test "an annotated deploy tag on the commit also counts as existing (#94)" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
  export PARAM_REUSE_EXISTING_TAG="1"
  old_tag="2020.01.02-${CIRCLE_SHA1:0:7}"
  add_annotated_tag "${old_tag}" "${CIRCLE_SHA1}" "1111111111111111111111111111111111111111"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already has deploy tag ${old_tag}"* ]]
  assert_no_post
}

@test "a non-deploy tag on the commit does not stop a new deploy tag (#94)" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
  export PARAM_REUSE_EXISTING_TAG="1"
  add_lightweight_tag "v1.0.0" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  assert_remote_lightweight_tag "2099.01.02-${CIRCLE_SHA1:0:7}" "${CIRCLE_SHA1}"
}

@test "a deploy tag on a different commit does not stop a new deploy tag (#94)" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
  export PARAM_REUSE_EXISTING_TAG="1"
  add_lightweight_tag "2020.01.01-${OTHER_SHA:0:7}" "${OTHER_SHA}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  assert_remote_lightweight_tag "2099.01.02-${CIRCLE_SHA1:0:7}" "${CIRCLE_SHA1}"
}

@test "reuse_existing_tag false keeps the old behavior: a second dated tag is created" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
  export PARAM_REUSE_EXISTING_TAG="0"
  old_tag="2020.01.01-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "${old_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  assert_remote_lightweight_tag "${old_tag}" "${CIRCLE_SHA1}"
  assert_remote_lightweight_tag "2099.01.02-${CIRCLE_SHA1:0:7}" "${CIRCLE_SHA1}"
}

@test "with PARAM_TAG_REGEX unset, the built-in deploy tag shape is used (#94)" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  unset PARAM_TAG_REGEX
  export PARAM_REUSE_EXISTING_TAG="1"
  old_tag="2020.01.03-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "${old_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already has deploy tag ${old_tag}"* ]]
  assert_no_post
}

@test "paginates the repository tags API beyond the first 100 tags" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  export PARAM_TAG_REGEX='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
  export PARAM_REUSE_EXISTING_TAG="1"

  for index in $(seq 1 100); do
    add_lightweight_tag "2000.01.$(printf '%02d' $((index % 28 + 1)))-abcdef0" "${OTHER_SHA}"
  done
  old_tag="2020.01.04-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "${old_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already has deploy tag ${old_tag}"* ]]
  assert_no_post
  grep -q -- '--paginate repos/owner/repo/tags' "${FAKE_GH_STATE}/calls.log"
}

@test "looks up an existing UTF-8 tag with byte-wise URL encoding" {
  export PARAM_DATE_FORMAT="deploy-日本"
  export PARAM_SHA_LENGTH="7"
  export PARAM_REUSE_EXISTING_TAG="0"
  expected_tag="deploy-日本-${CIRCLE_SHA1:0:7}"
  add_lightweight_tag "${expected_tag}" "${CIRCLE_SHA1}"

  run push_deploy_tag
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists on remote, skipping"* ]]
  assert_no_post
}

@test "fails when CircleCI repository coordinates are missing" {
  export PARAM_DATE_FORMAT="2099.01.02"
  export PARAM_SHA_LENGTH="7"
  unset CIRCLE_PROJECT_USERNAME

  run push_deploy_tag
  [ "$status" -eq 1 ]
  [[ "$output" == *"CIRCLE_PROJECT_USERNAME and CIRCLE_PROJECT_REPONAME are required"* ]]
  assert_no_post
}
