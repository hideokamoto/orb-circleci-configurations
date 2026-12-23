#!/usr/bin/env bash
set -euo pipefail

# Fails the job when the diff between the remote's default branch and HEAD
# removes a verification step: a build that ignores errors, a test run that passes with
# no tests or never fails, test files dropped from tsconfig, focused tests
# (.only), or test files deleted while their source stays. Exception paths
# come from PARAM_ALLOW; any change to this guard's own invocation in a
# .circleci YAML file fails the job too, so an exception cannot be added in
# the same pull request it excuses.
#
# The default branch is read from origin, never from a parameter: the config
# that passes parameters is under review itself, so it could point the guard
# at its own branch and skip the check.
#
# Fail-closed: when the default branch or the base revision cannot be
# resolved the job fails, since a guard that silently passes is itself a
# removed verification step.

CIRCLECI_CLI="${CIRCLECI_CLI:-/usr/bin/circleci}"

DOC_FILE_ERE='\.(md|mdx|markdown|rst|txt)$'
TSCONFIG_ERE='(^|/)tsconfig[^/]*\.json$'
# test/spec at a path-element or filename-part boundary, so "src/latest" and
# "src/attestation" are not test paths.
TEST_ENTRY_ERE='(^|[/._*-])(tests?|specs?)([/._*-]|$)'
SELF_CONFIG_ERE='^\.circleci/.*\.ya?ml$'
SELF_BLOCK_ERE='verification_guard|detect_verification_removal'
# Test files whose deletion is checked: a test/spec suffix, Go and pytest
# names, and any JS/TS file under __tests__ (Jest's default testMatch).
DELETED_TEST_ERE='[._](test|spec)\.[cm]?[jt]sx?$|(^|/)__tests__/.*\.[cm]?[jt]sx?$|_test\.go$|(^|/)test_[^/]*\.py$'

# Line rules, checked against every line added outside doc files. Rows are
# scanned in order and the first matching row wins. Columns are separated by
# one tab each (a trailing empty column may be left off):
#   level    BLOCK fails the job; WARN only reports. A BLOCK row on a path in
#            PARAM_ALLOW is reported as WARN with rule id <rule_id>_allowed.
#   rule_id  name shown in the output and the report.
#   path     ERE the file path must match; empty matches any path.
#   line     ERE the added line must match.
#   require  second ERE the added line must also match; empty means none.
RULE_LEVEL=()
RULE_ID=()
RULE_PATH=()
RULE_LINE=()
RULE_REQUIRE=()
load_line_rules() {
    local level rule_id path_ere line_ere require_ere
    while IFS=$'\x1f' read -r level rule_id path_ere line_ere require_ere; do
        case "$level" in
            BLOCK|WARN) ;;
            *) echo "Line rule ${rule_id}: level must be BLOCK or WARN, not '${level}'." >&2; exit 2 ;;
        esac
        RULE_LEVEL+=("$level")
        RULE_ID+=("$rule_id")
        RULE_PATH+=("$path_ere")
        RULE_LINE+=("$line_ere")
        RULE_REQUIRE+=("$require_ere")
    done < <(tr '\t' '\037' <<'EOF'
BLOCK	ignore_build_errors		ignoreBuildErrors["']?[[:space:]]*:[[:space:]]*true
BLOCK	pass_with_no_tests		--passWithNoTests|--pass-with-no-tests
BLOCK	pass_with_no_tests_config		passWithNoTests["']?[[:space:]]*:[[:space:]]*true
BLOCK	test_failure_ignored		\|\|[[:space:]]*(true|:)([^[:alnum:]_]|$)	(vitest|jest|mocha|ava|pytest|bats|tsc|playwright|cypress|go[[:space:]]+test|cargo[[:space:]]+test|(npm|pnpm|yarn|bun)([[:space:]]+run)?[[:space:]]+test|"test[^"]*"[[:space:]]*:)
BLOCK	focused_test	\.[cm]?[jt]sx?$	(^|[^[:alnum:]_.])(describe|it|test|context|suite)\.only([[:space:]]*\(|\.each[[:space:]]*[(`])
WARN	suppression		eslint-disable|@ts-ignore|@ts-nocheck|@ts-expect-error
WARN	skipped_test	\.[cm]?[jt]sx?$	(^|[^[:alnum:]_])((describe|it|test|context|suite)\.skip|xit|xdescribe|xtest)[[:space:]]*\(
WARN	failure_ignored		\|\|[[:space:]]*exit[[:space:]]+0|continue-on-error:[[:space:]]*true
WARN	check_disabled		ignoreDuringBuilds|skipLibCheck["']?[[:space:]]*:[[:space:]]*true|--no-verify
EOF
)
}
load_line_rules

BLOCKS=()
WARNINGS=()

subst() {
    "$CIRCLECI_CLI" env subst "$1"
}

# Records one finding. $1 = BLOCK|WARN, $2 = rule id, $3 = path, $4 = line
# number (may be empty), $5 = text.
record() {
    local entry
    entry="$(printf '%s\x1f%s\x1f%s\x1f%s' "$2" "$3" "$4" "$5")"
    if [ "$1" = BLOCK ]; then
        BLOCKS+=("$entry")
    else
        WARNINGS+=("$entry")
    fi
}

# Records a BLOCK finding, or a WARN with rule id <rule id>_allowed when the
# path is in PARAM_ALLOW. $1 = rule id, $2 = path, $3 = line number (may be
# empty), $4 = text.
record_block() {
    if is_allowed "$2"; then
        record WARN "$1_allowed" "$2" "$3" "$4"
    else
        record BLOCK "$1" "$2" "$3" "$4"
    fi
}

# Prints the branch origin's HEAD points at, or nothing when it cannot be
# resolved.
remote_default_branch() {
    git ls-remote --symref origin HEAD 2>/dev/null \
        | awk -F'\t' '!found && $2 == "HEAD" && sub(/^ref: refs\/heads\//, "", $1) { print $1; found = 1 }' || true
}

# Prints the merge-base of HEAD and origin/<branch $1>, or nothing when it
# cannot be resolved.
resolve_base() {
    local branch="$1" base
    git fetch --quiet origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" 2>/dev/null || true
    base="$(git merge-base HEAD "origin/${branch}" 2>/dev/null || true)"
    if [ -z "$base" ] && [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
        git fetch --quiet --unshallow origin 2>/dev/null || true
        base="$(git merge-base HEAD "origin/${branch}" 2>/dev/null || true)"
    fi
    printf '%s' "$base"
}

# Returns 0 when path $1 matches an entry of PARAM_ALLOW. Entries are
# whitespace-separated globs (`*` also matches `/`); an entry of the form
# `<repo>:<glob>` applies only when CIRCLE_PROJECT_REPONAME is <repo>.
is_allowed() {
    local path="$1" entry glob
    local -a entries
    read -r -a entries <<< "$(subst "${PARAM_ALLOW}" | tr '\n' ' ')"
    for entry in "${entries[@]}"; do
        glob="$entry"
        if [[ "$entry" == *:* ]]; then
            [ "${entry%%:*}" = "${CIRCLE_PROJECT_REPONAME:-}" ] || continue
            glob="${entry#*:}"
        fi
        # shellcheck disable=SC2053
        [[ "$path" == $glob ]] && return 0
    done
    return 1
}

# Prints "<path>\x1f<line number>\x1f<text>" for every line added between $BASE
# and $HEAD.
added_lines() {
    git -c core.quotePath=false diff -U0 --no-color --no-ext-diff -M "$BASE" "$HEAD" | awk '
        /^\+\+\+ / { f = substr($0, 5); sub(/^b\//, "", f); next }
        /^--- / { next }
        /^@@ / {
            split($3, a, ","); n = substr(a[1], 2) + 0; next
        }
        /^\+/ { if (f != "/dev/null") printf "%s\x1f%d\x1f%s\n", f, n, substr($0, 2); n++ }
    '
}

check_added_lines() {
    local path lineno text i
    while IFS=$'\x1f' read -r path lineno text; do
        [[ "$path" =~ $DOC_FILE_ERE ]] && continue
        for i in "${!RULE_ID[@]}"; do
            [ -z "${RULE_PATH[i]}" ] || [[ "$path" =~ ${RULE_PATH[i]} ]] || continue
            [[ "$text" =~ ${RULE_LINE[i]} ]] || continue
            [ -z "${RULE_REQUIRE[i]}" ] || [[ "$text" =~ ${RULE_REQUIRE[i]} ]] || continue
            if [ "${RULE_LEVEL[i]}" = BLOCK ]; then
                record_block "${RULE_ID[i]}" "$path" "$lineno" "$text"
            else
                record WARN "${RULE_ID[i]}" "$path" "$lineno" "$text"
            fi
            break
        done
    done < <(added_lines)
}

# Prints the quoted entries of the top-level "exclude" array in the JSONC text
# on stdin, one per line (without quotes, escapes kept as written).
#
# A character scanner tokenizes the text, so no comment or string content can
# be read as structure. It tracks three states: inside a string (backslash
# escapes included), inside a // line comment, inside a /* */ block comment.
# Only outside comments and strings does it recognise the key, a string token
# whose content is exactly "exclude" at object depth 1, followed by ":" then
# "[", skipping whitespace and comments between them. So a commented-out
# array, a string value of "exclude" and a nested key such as
# typeAcquisition.exclude are not the key. Inside the array every string token
# is an entry, so // /* ] and [ within one are plain text. After the array the
# rest of stdin is still read, so the writer upstream never gets SIGPIPE.
exclude_entries() {
    awk '
        finished { next }
        {
            n = length($0)
            for (i = 1; i <= n; i++) {
                c = substr($0, i, 1)
                if (inblk) {
                    if (c == "*" && substr($0, i + 1, 1) == "/") { inblk = 0; i++ }
                    continue
                }
                if (instr) {
                    if (c == "\\") { cur = cur c substr($0, ++i, 1) }
                    else if (c == "\"") {
                        instr = 0
                        if (inarr) print cur
                        else want = (cur == "exclude" && obj == 1) ? 1 : 0
                    }
                    else { cur = cur c }
                    continue
                }
                if (c == "/") {
                    d = substr($0, i + 1, 1)
                    if (d == "/") next
                    if (d == "*") { inblk = 1; i++ }
                    continue
                }
                if (c == "\"") { instr = 1; cur = ""; continue }
                if (inarr) {
                    if (c == "[") depth++
                    else if (c == "]" && --depth == 0) { finished = 1; break }
                    continue
                }
                if (c == " " || c == "\t" || c == "\r") continue
                if (c == "{") obj++
                else if (c == "}") obj--
                if (want == 1 && c == ":") want = 2
                else if (want == 2 && c == "[") { inarr = 1; depth = 1 }
                else want = 0
            }
        }'
}

check_tsconfig_excludes() {
    local path entry lineno
    while IFS= read -r path; do
        [[ "$path" =~ $TSCONFIG_ERE ]] || continue
        local before after
        before="$({ git show "${BASE}:${path}" 2>/dev/null || true; } | exclude_entries)"
        after="$(git show "${HEAD}:${path}" | exclude_entries)"
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            [[ "$entry" =~ $TEST_ENTRY_ERE ]] || continue
            grep -qxF -- "$entry" <<< "$before" && continue
            # Reads to the end of input: under pipefail an early-exiting
            # reader such as head would SIGPIPE git show and abort the job.
            lineno="$(git show "${HEAD}:${path}" | awk -v pat="\"${entry}\"" 'n == 0 && index($0, pat) { n = NR } END { if (n) print n }')"
            record_block tsconfig_test_exclude "$path" "$lineno" "exclude: ${entry}"
        done <<< "$after"
    done < <(git -c core.quotePath=false diff --name-only --diff-filter=AMR -M "$BASE" "$HEAD")
}

# Prints the source files a deleted test file $1 most likely covers.
source_candidates() {
    local path="$1" dir base stem ext parent mirrored stripped
    dir="$(dirname "$path")"
    base="$(basename "$path")"
    case "$base" in
        *_test.go) printf '%s/%s\n' "$dir" "${base%_test.go}.go"; return 0 ;;
        test_*.py) printf '%s/%s\n' "$dir" "${base#test_}"; return 0 ;;
    esac
    stem="$(sed -E 's/\.[cm]?[jt]sx?$//; s/[._](test|spec)$//' <<< "$base")"
    parent="$dir"
    case "$(basename "$dir")" in
        __tests__|test|tests) parent="$(dirname "$dir")" ;;
    esac
    # The test directory mirrored onto src (tests/utils -> src/utils), and the
    # same directory with the test element dropped (src/__tests__/utils ->
    # src/utils, __tests__ -> the repo root).
    mirrored="$(sed -E 's#(^|/)(__tests__|tests?)(/|$)#\1src\3#' <<< "$dir")"
    stripped="$(sed -E 's#(^|/)(__tests__|tests?)(/|$)#\1#; s#/$##' <<< "$dir")"
    for ext in ts tsx js jsx mjs cjs mts cts; do
        printf '%s/%s.%s\n' "$dir" "$stem" "$ext"
        printf '%s/%s.%s\n' "$parent" "$stem" "$ext"
        printf '%s/%s.%s\n' "$mirrored" "$stem" "$ext"
        printf '%s/%s.%s\n' "${stripped:-.}" "$stem" "$ext"
    done | sed 's#^\./##' | sort -u
}

check_deleted_tests() {
    local path candidate
    while IFS= read -r path; do
        [[ "$path" =~ $DELETED_TEST_ERE ]] || continue
        while IFS= read -r candidate; do
            if git cat-file -e "${HEAD}:${candidate}" 2>/dev/null; then
                record_block deleted_test "$path" "" "source kept: ${candidate}"
                break
            fi
        done < <(source_candidates "$path")
    done < <(git -c core.quotePath=false diff --name-only --diff-filter=D -M "$BASE" "$HEAD")
}

# Prints the lines of the YAML text on stdin that belong to every block whose
# first line matches $1: that line plus the following lines indented deeper.
guard_block() {
    awk -v pat="$1" '
        function indent(s) { match(s, /^[ -]*/); return RLENGTH }
        inblk && NF && indent($0) <= start { inblk = 0 }
        !inblk && $0 ~ pat { inblk = 1; start = indent($0); print; next }
        inblk { print }
    '
}

# Compares the guard's blocks in every .circleci YAML file the diff touches.
# Renames are listed as a deletion plus an addition, so moving the guard out
# of a file counts as removing it there.
check_self_config() {
    local file before after
    while IFS= read -r file; do
        [[ "$file" =~ $SELF_CONFIG_ERE ]] || continue
        before="$({ git show "${BASE}:${file}" 2>/dev/null || true; } | guard_block "$SELF_BLOCK_ERE")"
        after="$({ git show "${HEAD}:${file}" 2>/dev/null || true; } | guard_block "$SELF_BLOCK_ERE")"
        [ "$before" = "$after" ] && continue
        # allow as a YAML key in block or flow style, quoted or not, so
        # `{allow: ...}` on the job's own line counts too.
        if [ -z "$before" ] && ! grep -qE '(^|[[:space:]{,])["'"'"']?allow["'"'"']?[[:space:]]*:' <<< "$after"; then
            continue
        fi
        # Not record_block: allow must not excuse a change to allow itself.
        record BLOCK guard_config_changed "$file" "" "the verification guard invocation changed or was removed"
    done < <(git -c core.quotePath=false diff --name-only --no-renames "$BASE" "$HEAD")
}

write_report() {
    local report="$1" status="$2"
    mkdir -p "$(dirname "$report")"
    {
        printf '%s\n' "${BLOCKS[@]+"${BLOCKS[@]}"}" | sed '/^$/d' | sed $'s/^/BLOCK\x1f/'
        printf '%s\n' "${WARNINGS[@]+"${WARNINGS[@]}"}" | sed '/^$/d' | sed $'s/^/WARN\x1f/'
    } | jq -R -s --arg status "$status" --arg base "$BASE" --arg head "$HEAD" \
        --arg repo "${CIRCLE_PROJECT_REPONAME:-}" --arg branch "${CIRCLE_BRANCH:-}" '
        [split("\n")[] | select(length > 0) | split("\u001f")
            | {level: .[0], rule: .[1], path: .[2], line: .[3], text: (.[4:] | join("\u001f"))}] as $f
        | {status: $status, repo: $repo, branch: $branch, base: $base, head: $head,
           blocked: [$f[] | select(.level == "BLOCK")],
           warnings: [$f[] | select(.level == "WARN")]}' > "$report"
    echo "Report: ${report}"
}

print_findings() {
    local level="$1" entry rule path line text
    shift
    for entry in "$@"; do
        IFS=$'\x1f' read -r rule path line text <<< "$entry"
        printf '%s [%s] %s%s: %s\n' "$level" "$rule" "$path" "${line:+:$line}" "$text"
    done
}

main() {
    local report branch
    report="$(subst "${PARAM_REPORT_PATH}")"
    HEAD="$(git rev-parse HEAD)"
    BASE=""

    branch="$(remote_default_branch)"
    if [ -z "$branch" ]; then
        echo "Could not resolve origin's default branch. Failing closed." >&2
        write_report "$report" base_unresolved
        return 1
    fi

    if [ "${CIRCLE_BRANCH:-}" = "$branch" ]; then
        echo "On the default branch (${branch}); changes were checked on their pull request branch."
        write_report "$report" skipped_default_branch
        return 0
    fi

    BASE="$(resolve_base "$branch")"
    if [ -z "$BASE" ]; then
        echo "Could not resolve the base revision (default branch: ${branch}). Failing closed." >&2
        write_report "$report" base_unresolved
        return 1
    fi
    echo "Base: ${BASE} / Head: ${HEAD}"

    if [ "$BASE" != "$HEAD" ]; then
        check_added_lines
        check_tsconfig_excludes
        check_deleted_tests
        check_self_config
    fi

    if [ "${#WARNINGS[@]}" -gt 0 ]; then
        echo "Warnings (not failing the job):"
        print_findings WARN "${WARNINGS[@]}"
    fi

    if [ "${#BLOCKS[@]}" -gt 0 ]; then
        write_report "$report" blocked
        echo "This change removes verification:" >&2
        print_findings BLOCK "${BLOCKS[@]}" >&2
        cat >&2 <<'EOF'

Revert these lines. Do not rewrite them in another form to get past this check.
この変更を取り消すこと。書き方を変えてこの検査を通さないこと。
An exception is a human decision: it goes in the job's `allow` parameter, and
changing that parameter fails this job until a maintainer merges it.
EOF
        return 1
    fi

    write_report "$report" passed
    echo "No verification removal found."
}

# Will not run if sourced for bats-core tests.
ORB_TEST_ENV="bats-core"
if [ "${0#*"$ORB_TEST_ENV"}" = "$0" ]; then
    main
fi
