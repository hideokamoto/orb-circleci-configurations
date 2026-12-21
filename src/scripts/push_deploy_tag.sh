#!/usr/bin/env bash
set -euo pipefail

# The cimg/base image (this command's default executor) does not put
# `circleci` on PATH; the CircleCI job runtime only provides it at
# /usr/bin/circleci. Call the CLI through this variable everywhere instead
# of a bare `circleci`, so the script works unmodified on that image and
# so BATS tests can redirect it to a stub.
CIRCLECI_CLI="${CIRCLECI_CLI:-/usr/bin/circleci}"
GH_CLI="${GH_CLI:-gh}"

# is_true
#
# Args: $1 - a boolean parameter value as CircleCI renders it into a run
#   step's environment ("1"/"0"), or "true"/"false".
# Returns: 0 when the value is 1 or true, 1 otherwise.
is_true() {
    case "${1:-}" in
        1 | true) return 0 ;;
        *) return 1 ;;
    esac
}

# urlencode
#
# Percent-encodes one path segment for use in a GitHub API URL. Git ref
# names disallow whitespace and several punctuation characters, but a custom
# date_format can still produce characters such as '+' or '%' that must not
# be interpreted as URL syntax.
# Args: $1 - the string to encode.
# Outputs: the encoded string on stdout.
urlencode() {
    # Iterate bytes, not UTF-8 characters: each byte of a multibyte character
    # needs its own percent escape.
    local LC_ALL=C
    local input="${1}"
    local output=""
    local char
    local encoded
    local index

    for ((index = 0; index < ${#input}; index += 1)); do
        char="${input:index:1}"
        case "${char}" in
            [a-zA-Z0-9._~-])
                output+="${char}"
                ;;
            *)
                printf -v encoded '%%%02X' "'${char}"
                output+="${encoded}"
                ;;
        esac
    done
    printf '%s' "${output}"
}

# github_repo
#
# Prints the owner/name of the repository this CircleCI pipeline belongs to.
# Returns: 0 on success; 1 when CircleCI's project environment variables are
#   absent or empty.
github_repo() {
    if [ -z "${CIRCLE_PROJECT_USERNAME:-}" ] || [ -z "${CIRCLE_PROJECT_REPONAME:-}" ]; then
        echo "CIRCLE_PROJECT_USERNAME and CIRCLE_PROJECT_REPONAME are required to create a deploy tag through the GitHub API." >&2
        return 1
    fi
    printf '%s/%s' "${CIRCLE_PROJECT_USERNAME}" "${CIRCLE_PROJECT_REPONAME}"
}

# tag_ref_exists
#
# Args: $1 - repository owner/name; $2 - tag name.
# Returns: 0 when refs/tags/<tag> exists, 1 otherwise. API transport/auth
#   failures are deliberately indistinguishable here: the create call below
#   is the authoritative write attempt and will fail closed if the API is
#   unreachable.
tag_ref_exists() {
    local repo="${1}"
    local tag="${2}"
    local encoded_tag
    encoded_tag="$(urlencode "${tag}")"
    "${GH_CLI}" api "repos/${repo}/git/ref/tags/${encoded_tag}" >/dev/null 2>&1
}

# ref_points_at_revision
#
# Resolves refs/tags/<tag> through zero or more annotated-tag objects and
# reports whether it ultimately points at CIRCLE_SHA1.
# Args: $1 - repository owner/name; $2 - tag name.
# Returns: 0 when the peeled object is exactly CIRCLE_SHA1, 1 otherwise.
ref_points_at_revision() {
    local repo="${1}"
    local tag="${2}"
    local encoded_tag
    local line
    local object_type
    local object_sha
    local depth=0

    encoded_tag="$(urlencode "${tag}")"
    if ! line="$("${GH_CLI}" api "repos/${repo}/git/ref/tags/${encoded_tag}" --jq '[.object.type,.object.sha] | @tsv' 2>/dev/null)"; then
        return 1
    fi

    while true; do
        object_type="${line%%$'\t'*}"
        object_sha="${line#*$'\t'}"
        if [ "${object_type}" = "commit" ]; then
            [ "${object_sha}" = "${CIRCLE_SHA1}" ]
            return
        fi
        if [ "${object_type}" != "tag" ] || [ "${depth}" -ge 10 ]; then
            return 1
        fi
        depth=$((depth + 1))
        if ! line="$("${GH_CLI}" api "repos/${repo}/git/tags/${object_sha}" --jq '[.object.type,.object.sha] | @tsv' 2>/dev/null)"; then
            return 1
        fi
    done
}

# existing_deploy_tag
#
# Prints the first remote tag (by name) that points at CIRCLE_SHA1 and fully
# matches PARAM_TAG_REGEX (default: the YYYY.MM.DD-<sha7> deploy tag shape,
# the same default as resolve_deploy_tag), or nothing. The repository tags
# endpoint is paginated with `gh api --paginate`; unlike the Git data API's
# matching-refs endpoint, it does not stop at an unpaginated first page.
# Returns: 0 on success (with or without a match); 1 when the remote cannot
#   be listed or tag_regex is not a valid extended regular expression.
existing_deploy_tag() {
    local repo="${1}"
    local tag_regex listing rc
    # The default lives in its own variable: a "}" inside ${VAR:-...} (from
    # the {4} quantifier) would end the parameter expansion early.
    local default_regex='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{7}$'
    tag_regex="$("$CIRCLECI_CLI" env subst "${PARAM_TAG_REGEX:-${default_regex}}")"
    rc=0
    printf '' | grep -Eq -- "${tag_regex}" || rc=$?
    if [ "${rc}" -gt 1 ]; then
        echo "tag_regex '${tag_regex}' is not a valid extended regular expression." >&2
        return 1
    fi
    if ! listing="$("${GH_CLI}" api --paginate "repos/${repo}/tags" --jq '.[] | [.name, .commit.sha] | @tsv')"; then
        echo "Could not list remote tags to check for an existing deploy tag." >&2
        return 1
    fi
    printf '%s\n' "${listing}" |
        awk -v sha="${CIRCLE_SHA1}" '$2 == sha { print $1 }' |
        { grep -Ex -- "${tag_regex}" || true; } |
        sort -u | head -n1
}

# push_deploy_tag
#
# Computes a date-stamped release tag for the current commit and creates its
# lightweight git ref through the GitHub API, skipping (without erroring) if
# a tag with that exact name already exists there. This intentionally avoids
# pushing through git: CircleCI GitHub App pipelines use HTTPS checkout and
# do not require SSH keys or deploy keys.
#
# UTC note: the pre-orb source computed the date with plain `date +<format>`
# (local-timezone dependent). This command pins to `date -u` so the tag's
# calendar date is deterministic regardless of the runner's timezone.
#
# Globals read:
#   PARAM_DATE_FORMAT - `date -u` format string for the tag's date portion,
#                        substituted via `"$CIRCLECI_CLI" env subst` so
#                        callers may pass pipeline-value placeholders.
#   PARAM_SHA_LENGTH  - number of leading characters of CIRCLE_SHA1 to
#                        append after the date. Validated before use: must
#                        be an integer from 1 through the length of
#                        CIRCLE_SHA1 (typically 40), since 0 would leave a
#                        trailing "-" on the tag and a negative value would
#                        silently drop characters off the *end* of the SHA
#                        rather than take a leading substring.
#   PARAM_TAG_REGEX   - extended regular expression for deploy tag reuse.
#   PARAM_REUSE_EXISTING_TAG - when true/1, reuse any deploy-shaped tag that
#                        already points at this commit instead of creating a
#                        second dated tag after a later-day rerun.
#   CIRCLE_SHA1       - the commit SHA to build the tag's short-sha suffix
#                        from and to tag.
#   CIRCLE_PROJECT_USERNAME / CIRCLE_PROJECT_REPONAME - GitHub repository
#                        owner and name used in API paths.
#   CIRCLECI_CLI      - path to the `circleci` CLI binary (default
#                        /usr/bin/circleci, since cimg/base does not put
#                        it on PATH); overridable so BATS can stub it.
#   GH_CLI            - path to the GitHub CLI binary (default gh);
#                        overridable so BATS can stub it.
# Arguments:
#   None.
# Outputs:
#   Writes validation and API errors to stderr. Writes the idempotent skip
#   and concurrent-creation messages to stdout.
# Returns:
#   0 on success: the ref was created, already existed, an equivalent deploy
#   tag already existed, or a concurrent creation was verified. Non-zero
#   when validation or the GitHub API call fails without that verification.
# Side effects:
#   Creates refs/tags/<tag> through the GitHub API when absent.
push_deploy_tag() {
    local date_format
    local sha_length
    local tag
    local repo
    local create_status
    local create_output

    date_format="$("$CIRCLECI_CLI" env subst "${PARAM_DATE_FORMAT}")"
    sha_length="${PARAM_SHA_LENGTH}"

    if ! [[ "${sha_length}" =~ ^-?[0-9]+$ ]] \
        || [ "${sha_length}" -lt 1 ] \
        || [ "${sha_length}" -gt "${#CIRCLE_SHA1}" ]; then
        echo "sha_length must be an integer between 1 and ${#CIRCLE_SHA1} (the length of CIRCLE_SHA1); got: '${sha_length}'" >&2
        return 1
    fi

    if ! repo="$(github_repo)"; then
        return 1
    fi

    tag="$(date -u "+${date_format}")-${CIRCLE_SHA1:0:sha_length}"

    if tag_ref_exists "${repo}" "${tag}"; then
        echo "Tag ${tag} already exists on remote, skipping."
        return 0
    fi

    # hideokamoto/circleci-configurations#94: a "Rerun workflow from start" on
    # a later day computes a new date, so without this check the same commit
    # would get a second deploy tag. Reuse a deploy tag the commit already has.
    if is_true "${PARAM_REUSE_EXISTING_TAG:-1}"; then
        local existing
        if ! existing="$(existing_deploy_tag "${repo}")"; then
            return 1
        fi
        if [ -n "${existing}" ]; then
            echo "Commit ${CIRCLE_SHA1} already has deploy tag ${existing} on remote; not creating ${tag}."
            return 0
        fi
    fi

    create_status=0
    create_output="$("${GH_CLI}" api "repos/${repo}/git/refs" \
        -X POST \
        -f "ref=refs/tags/${tag}" \
        -f "sha=${CIRCLE_SHA1}" 2>&1)" || create_status=$?
    if [ "${create_status}" -eq 0 ]; then
        echo "Created deploy tag ${tag} for ${CIRCLE_SHA1}."
        return 0
    fi

    # Creation can fail with a duplicate-ref error when two jobs target the
    # same commit concurrently: both can pass the existence check before
    # either write becomes visible. Treat that as success only after reading
    # back the exact ref and verifying that it peels to this same commit.
    if ref_points_at_revision "${repo}" "${tag}"; then
        echo "Tag ${tag} was created concurrently by another job targeting the same commit; treating as success."
        return 0
    fi

    printf '%s\n' "${create_output}" >&2
    return "${create_status}"
}

# main
#
# Entry point run when this script is executed directly (as opposed to
# being sourced by the bats-core test suite). Delegates to
# push_deploy_tag().
# Arguments:
#   None.
# Outputs:
#   None of its own; see push_deploy_tag().
# Returns:
#   The exit status of push_deploy_tag().
main() {
    push_deploy_tag
}

# Will not run if sourced for bats-core tests.
ORB_TEST_ENV="bats-core"
if [ "${0#*"$ORB_TEST_ENV"}" = "$0" ]; then
    main
fi
