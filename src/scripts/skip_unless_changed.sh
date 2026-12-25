#!/usr/bin/env bash
set -euo pipefail

# Decide whether the rest of this job should run, based on which paths
# changed between a base and a head revision, and halt the job when it
# should not. Mirrors two guards that were duplicated across
# circleci-configurations:
#   - deployment/*.yaml: skip a deploy when only agent-skill/docs paths
#     changed (PARAM_MODE=skip_if_only_matches)
#   - validation/aidlc-skip-unrelated.yaml: skip validation unless
#     AI-DLC related paths changed (PARAM_MODE=skip_unless_matches)
#
# Fail-safe: whenever the base revision cannot be resolved, base and head
# are the same commit, or the diff between them is empty, this script lets
# the job continue instead of guessing wrong and skipping work that should
# have run.

# The standalone `circleci` CLI is not guaranteed to be on PATH — cimg/base
# (this orb's own base_pinned executor) does not ship it there, only the
# build-agent CLI CircleCI injects into every job at /usr/bin/circleci. Call
# through this variable instead of a bare `circleci` so a PATH lookup can
# never silently fail with "command not found" under `set -e`, and so BATS
# can point it at a stub instead of requiring a real circleci binary.
# (circleci-agent, used for `step halt` below, is a separate binary that
# CircleCI does put on PATH in every job, so it is called directly.)
CIRCLECI_CLI="${CIRCLECI_CLI:-/usr/bin/circleci}"

# Resolves the head revision to diff to: PARAM_HEAD_REVISION (subst'd, so a
# caller may pass a literal $VAR reference), or $CIRCLE_SHA1 when that
# parameter is empty. Takes no arguments. Prints the resolved revision to
# stdout; has no other side effects.
resolve_head() {
    local head
    head="$("$CIRCLECI_CLI" env subst "${PARAM_HEAD_REVISION}")"
    if [ -z "$head" ]; then
        head="${CIRCLE_SHA1:-}"
    fi
    printf '%s' "$head"
}

# Resolves PARAM_FALLBACK=deploy_tag: finds the most recent tag matching
# PARAM_DEPLOY_TAG_GLOB that is reachable from $HEAD (the commit a previous
# successful deploy tagged), after a best-effort tag fetch. Takes no
# arguments and reads the $HEAD global set by main. Prints nothing; sets
# the BASE and BASE_SOURCE globals as its side effect.
resolve_base_from_deploy_tag() {
    local glob tag
    glob="$("$CIRCLECI_CLI" env subst "${PARAM_DEPLOY_TAG_GLOB}")"
    # Deploy tags land on the default branch after this checkout was made;
    # fetch them before describing. Best-effort: an unreachable/read-only
    # remote should not fail the whole job here, it should just leave no
    # tag to describe.
    git fetch --tags --force --quiet origin || true
    tag="$(git describe --tags --abbrev=0 --match "$glob" "$HEAD" 2>/dev/null || true)"
    if [ -n "$tag" ]; then
        BASE="$(git rev-parse --verify --quiet "${tag}^{commit}" || true)"
        BASE_SOURCE="most recent deploy tag ${tag} (fallback: base_revision parameter was empty)"
    else
        BASE=""
        BASE_SOURCE="undetermined (base_revision parameter was empty and no deploy tag matching '${glob}' was found)"
    fi
}

# Prints the branch origin's HEAD points at, or nothing when it cannot be
# resolved.
remote_default_branch() {
    git ls-remote --symref origin HEAD 2>/dev/null \
        | awk -F'\t' '!found && $2 == "HEAD" && sub(/^ref: refs\/heads\//, "", $1) { print $1; found = 1 }' || true
}

# Resolves PARAM_FALLBACK=merge_base. A commit of origin's default branch, in
# a pipeline for that branch, is compared with its first parent; anything else
# is compared with its merge-base with the default branch. CIRCLE_BRANCH alone
# does not decide it, because a pull request opened from a fork's main also
# reports "main". Takes no arguments and reads the $HEAD global. Prints
# nothing; sets the BASE and BASE_SOURCE globals, leaving BASE empty when the
# base cannot be determined.
resolve_base_from_default_branch() {
    local default_branch remote_ref
    BASE=""
    default_branch="$(remote_default_branch)"
    if [ -z "$default_branch" ]; then
        BASE_SOURCE="undetermined (base_revision parameter was empty and origin's default branch could not be read)"
        return 0
    fi
    remote_ref="refs/remotes/origin/${default_branch}"

    # In a shallow clone git can report a wrong merge-base instead of none.
    if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
        git fetch --quiet --unshallow origin || true
        if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
            BASE_SOURCE="undetermined (base_revision parameter was empty and the shallow clone's history could not be fetched)"
            return 0
        fi
    fi
    # An older copy of the default branch would give an older merge-base, whose
    # diff can miss a path the branch put back to its earlier content.
    if ! git fetch --quiet origin "+refs/heads/${default_branch}:${remote_ref}"; then
        BASE_SOURCE="undetermined (base_revision parameter was empty and origin's default branch could not be fetched)"
        return 0
    fi

    if [ "${CIRCLE_BRANCH:-}" = "$default_branch" ] && git merge-base --is-ancestor "$HEAD" "$remote_ref" 2>/dev/null; then
        BASE="$(git rev-parse --verify --quiet "${HEAD}^1" || true)"
        BASE_SOURCE="${HEAD}^1, the previous commit of ${default_branch} (fallback: base_revision parameter was empty)"
    else
        BASE="$(git merge-base "$HEAD" "$remote_ref" 2>/dev/null || true)"
        BASE_SOURCE="merge-base with origin/${default_branch} (fallback: base_revision parameter was empty)"
    fi
}

# Resolves the base revision to diff from: PARAM_BASE_REVISION (subst'd)
# when non-empty, otherwise the strategy named by PARAM_FALLBACK
# (deploy_tag / parent_commit / merge_base / none). Takes no arguments and
# reads the $HEAD global, which must already be set. Prints nothing; sets the
# BASE and BASE_SOURCE globals. Exits the script with status 1 if
# PARAM_FALLBACK is not one of the four known values.
resolve_base() {
    local base
    base="$("$CIRCLECI_CLI" env subst "${PARAM_BASE_REVISION}")"
    if [ -n "$base" ]; then
        BASE="$base"
        BASE_SOURCE="base_revision parameter"
        return 0
    fi

    case "$PARAM_FALLBACK" in
        deploy_tag)
            resolve_base_from_deploy_tag
            ;;
        parent_commit)
            BASE="$(git rev-parse --verify --quiet HEAD^1 || true)"
            BASE_SOURCE="HEAD^1 (fallback: base_revision parameter was empty)"
            ;;
        merge_base)
            resolve_base_from_default_branch
            ;;
        none)
            BASE=""
            BASE_SOURCE="not resolved (base_revision parameter was empty, fallback=none)"
            ;;
        *)
            echo "Unknown PARAM_FALLBACK: ${PARAM_FALLBACK}" >&2
            exit 1
            ;;
    esac
}

# Lists the paths that differ between $BASE and $HEAD (the globals set by
# resolve_base/resolve_head). Takes no arguments. Prints one changed path
# per line to stdout; has no other side effects. A rename prints both paths
# (git would list only the new one), and non-ASCII paths are printed as they
# are (git would quote them), so PARAM_PATTERN sees every path involved. Can fail (propagate a
# non-zero exit) if `git diff` itself fails, e.g. on a revision that
# stopped resolving between main's validation and this call; callers under
# `set -e` must invoke this inside a conditional rather than a bare
# assignment, so that failure can be treated as fail-safe rather than
# aborting the whole script.
changed_files() {
    git -c core.quotePath=false diff --name-only --no-renames "$BASE" "$HEAD"
}

# Decides, from the changed paths on stdin (one per line) and
# PARAM_MODE/PARAM_PATTERN, whether the job should be halted.
# skip_if_only_matches halts only when every changed path matches pattern
# (grep -v, inverted match: exits 0 when it found a path that does NOT
# match -> continue, 1 when every path matched -> halt); skip_unless_matches
# halts only when no changed path matches pattern (grep exits 0 when it
# found a matching path -> continue, 1 when none matched -> halt). Either
# way, grep exiting 2 or higher means grep itself failed — most likely
# PARAM_PATTERN is not a valid extended regular expression — and that
# case, like every other "cannot decide" case in this script, must fail
# safe toward continuing, not toward halting. `--` guards the grep call so
# a pattern starting with `-` is never parsed as an option. Prints an
# error to stderr when the pattern is invalid. Returns (exits the function
# with) status 0 when the job should halt, 1 when it should continue
# (including on an invalid pattern); exits the whole script with status 1
# if PARAM_MODE is not one of the two known values.
should_halt() {
    local pattern rc
    local -a grep_flags
    pattern="$("$CIRCLECI_CLI" env subst "${PARAM_PATTERN}")"
    case "$PARAM_MODE" in
        skip_if_only_matches) grep_flags=(-qvE) ;;
        skip_unless_matches) grep_flags=(-qE) ;;
        *)
            echo "Unknown PARAM_MODE: ${PARAM_MODE}" >&2
            exit 1
            ;;
    esac

    grep "${grep_flags[@]}" -- "$pattern" && rc=0 || rc=$?
    case "$rc" in
        0) return 1 ;;
        1) return 0 ;;
        *)
            echo "Invalid pattern (grep exited ${rc}); continuing (fail-safe): ${pattern}" >&2
            return 1
            ;;
    esac
}

# Entry point: resolves head and base, validates both actually resolve to
# commits before diffing them, logs the decision inputs, and either halts
# the job (circleci-agent step halt) or lets it continue, per the
# fail-safe rules described at the top of this file. Takes no arguments and
# reads the PARAM_* environment variables the orb command sets. Side
# effects: writes progress/decision output to stdout, and calls
# `circleci-agent step halt` when the skip condition is met.
main() {
    HEAD="$(resolve_head)"

    # Validated before resolve_base runs: an invalid/empty head (e.g.
    # head_revision pointed at a bad ref, or CIRCLE_SHA1 unset with no
    # head_revision override) must not reach `git diff` in changed_files
    # below, which would fail and — unguarded — abort the whole script
    # under `set -e` instead of falling through to fail-safe continue.
    if [ -z "$HEAD" ] || ! git cat-file -e "${HEAD}^{commit}" 2>/dev/null; then
        echo "Could not resolve a head revision; continuing (fail-safe). head: [${HEAD}]"
        return 0
    fi

    resolve_base

    if [ -z "$BASE" ] || [ "$BASE" = "$HEAD" ] || ! git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
        echo "Could not determine a base revision; continuing (fail-safe). base source: [${BASE_SOURCE}] base: [${BASE}] head: [${HEAD}]"
        return 0
    fi

    echo "Base revision: ${BASE} (source: ${BASE_SOURCE}) / Head revision: ${HEAD}"

    local changed
    # Second line of defense: even though HEAD and BASE were just
    # validated above, run the diff itself inside a conditional rather
    # than a bare assignment, so that if `git diff` still fails for any
    # reason, that failure is treated as fail-safe continue rather than
    # aborting the script under `set -e`.
    if ! changed="$(changed_files)"; then
        echo "git diff between base and head failed; continuing (fail-safe)."
        return 0
    fi
    echo "Changed files:"
    printf '%s\n' "$changed"

    if [ -z "$changed" ]; then
        echo "No changed files between base and head; continuing (fail-safe)."
        return 0
    fi

    if printf '%s\n' "$changed" | should_halt; then
        echo "Changed files match the skip condition (mode=${PARAM_MODE}, pattern=${PARAM_PATTERN}); halting this job."
        circleci-agent step halt
    else
        echo "Changed files do not match the skip condition (mode=${PARAM_MODE}); continuing."
    fi
}

# Will not run if sourced for bats-core tests.
ORB_TEST_ENV="bats-core"
if [ "${0#*"$ORB_TEST_ENV"}" = "$0" ]; then
    main
fi
