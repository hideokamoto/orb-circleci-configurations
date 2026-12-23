#!/usr/bin/env bats
# Unit tests for scripts/wporg_svn_deploy.sh: publishes a built plugin
# directory to a WordPress.org-style SVN repository (trunk/, tags/<version>/,
# assets/) in one commit.
#
# Each test runs against a throwaway local repository made with `svnadmin
# create` and reached over file://, so nothing touches plugins.svn.wordpress.org
# and no network or real credentials are needed. svn and rsync must be on
# PATH (the bats/run job installs them in its setup steps).

load test_helper

# setup
#
# bats-core hook run before each @test. Creates a local SVN repository with
# the trunk/, tags/ and assets/ layout WordPress.org uses, a build directory
# holding a minimal plugin at version 1.2.3, and the PARAM_* and credential
# variables the script reads, then sources the script so its helper functions
# can be called directly without the deploy running.
# Arguments:
#   None.
# Outputs:
#   None of its own.
# Returns:
#   0 on success; a failing setup command errors the test.
# Side effects:
#   Creates TEST_DIR (repository, build and assets directories, an isolated
#   HOME so svn writes no auth cache or config outside it) and exports the
#   variables above.
setup() {
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/src/scripts/wporg_svn_deploy.sh"
  TEST_DIR="$(mktemp -d)"
  export HOME="${TEST_DIR}/home"
  mkdir -p "${HOME}"

  REPO="${TEST_DIR}/repo"
  REPO_URL="file://${REPO}"
  svnadmin create "${REPO}"
  svn mkdir --quiet -m "init" "${REPO_URL}/trunk" "${REPO_URL}/tags" "${REPO_URL}/assets"

  BUILD="${TEST_DIR}/build"
  mkdir -p "${BUILD}/includes"
  write_plugin 1.2.3
  echo "<?php // helper" > "${BUILD}/includes/helper.php"

  export PARAM_SLUG="my-plugin"
  export PARAM_BUILD_DIR="${BUILD}"
  export PARAM_MAIN_FILE=""
  export PARAM_ASSETS_DIR=""
  export PARAM_VERSION_ENV="RELEASE_VERSION"
  export PARAM_USERNAME_ENV="SVN_USERNAME"
  export PARAM_PASSWORD_ENV="SVN_PASSWORD"
  export PARAM_SVN_URL="${REPO_URL}/"
  export PARAM_DRY_RUN="0"
  export RELEASE_VERSION="1.2.3"
  export SVN_USERNAME="deployer"
  export SVN_PASSWORD="s3cret-value"

  # shellcheck source=/dev/null
  source "${SCRIPT}"
}

# teardown
#
# bats-core hook run after each @test. Removes TEST_DIR.
teardown() {
  rm -rf "${TEST_DIR}"
}

# write_plugin
#
# Writes my-plugin.php and readme.txt into BUILD with the given versions.
# Arguments:
#   $1 - the plugin header Version
#   $2 - the readme Stable tag (default: $1)
write_plugin() {
  cat > "${BUILD}/my-plugin.php" <<PHP
<?php
/**
 * Plugin Name: My Plugin
 * Version: $1
 */
PHP
  printf '=== My Plugin ===\nStable tag: %s\nLicense: GPLv2\n' "${2:-$1}" > "${BUILD}/readme.txt"
}

# head_revision
#
# Prints the youngest revision of the test repository.
head_revision() {
  svnlook youngest "${REPO}"
}

# Compare captured svn output, never `svn ... | grep -q`: sourcing the script
# turns on pipefail here, and grep -q exits at its first match, so svn can fail
# on the closed pipe although the text is there.

@test "publishes trunk and tags/<version> in a single commit" {
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(head_revision)" -eq 2 ]
  [[ "$(svn cat "${REPO_URL}/trunk/my-plugin.php")" == *"Version: 1.2.3"* ]]
  [[ "$(svn cat "${REPO_URL}/tags/1.2.3/includes/helper.php")" == *"helper"* ]]
  [ "$(svn log -q -r HEAD "${REPO_URL}" | sed -n 2p | cut -d'|' -f2 | tr -d ' ')" = "deployer" ]
  [[ "$(svn log -r HEAD "${REPO_URL}")" == *"Update to version 1.2.3 from CircleCI"* ]]
}

@test "never prints the password" {
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$output" != *"s3cret-value"* ]]
}

@test "drops a leading v from the version" {
  export RELEASE_VERSION="v1.2.3"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn ls "${REPO_URL}/tags/1.2.3/" >/dev/null
}

@test "removes files from trunk that are no longer in the build" {
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  rm "${BUILD}/includes/helper.php"
  write_plugin 1.2.4
  export RELEASE_VERSION="1.2.4"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  run svn ls "${REPO_URL}/trunk/includes/"
  [ -z "$output" ]
  svn ls "${REPO_URL}/tags/1.2.3/includes/helper.php" >/dev/null
}

@test "handles file names with spaces and @" {
  echo "x" > "${BUILD}/includes/with space@2x.txt"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ $'\n'"$(svn ls "${REPO_URL}/trunk/includes/")"$'\n' == *$'\n'"with space@2x.txt"$'\n'* ]]
  rm "${BUILD}/includes/with space@2x.txt"
  write_plugin 1.2.4
  export RELEASE_VERSION="1.2.4"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$(svn ls "${REPO_URL}/trunk/includes/")" != *"with space"* ]]
}

@test "publishes files that svn's default global-ignores would skip" {
  echo "x" > "${BUILD}/.DS_Store"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ $'\n'"$(svn ls "${REPO_URL}/trunk/")"$'\n' == *$'\n'".DS_Store"$'\n'* ]]
}

@test "syncs assets_dir into assets/ and sets image mime types" {
  mkdir -p "${TEST_DIR}/assets"
  printf 'png' > "${TEST_DIR}/assets/banner-772x250.png"
  printf '<svg/>' > "${TEST_DIR}/assets/icon.svg"
  export PARAM_ASSETS_DIR="${TEST_DIR}/assets"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(svn propget svn:mime-type "${REPO_URL}/assets/banner-772x250.png")" = "image/png" ]
  [ "$(svn propget svn:mime-type "${REPO_URL}/assets/icon.svg")" = "image/svg+xml" ]
  [[ "$(svn ls "${REPO_URL}/tags/1.2.3/")" != *"banner"* ]]
}

@test "leaves assets/ alone when assets_dir does not exist" {
  export PARAM_ASSETS_DIR="${TEST_DIR}/no-such-dir"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"leaving assets/ unchanged"* ]]
  svn ls "${REPO_URL}/tags/1.2.3/" >/dev/null
}

@test "uses main_file when the main file is not <slug>.php" {
  mv "${BUILD}/my-plugin.php" "${BUILD}/plugin.php"
  export PARAM_MAIN_FILE="plugin.php"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn ls "${REPO_URL}/tags/1.2.3/plugin.php" >/dev/null
}

@test "succeeds without committing when tags/<version> already exists" {
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  local before
  before="$(head_revision)"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists"* ]]
  [ "$(head_revision)" -eq "${before}" ]
}

@test "dry_run \"1\" stops before the commit and needs no credentials" {
  export PARAM_DRY_RUN="1"
  unset SVN_USERNAME SVN_PASSWORD
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing was committed"* ]]
  [[ "$output" == *"tags/1.2.3"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "dry_run \"true\" also stops before the commit" {
  export PARAM_DRY_RUN="true"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(head_revision)" -eq 1 ]
}

@test "fails when the plugin header Version differs from the release version" {
  write_plugin 1.2.2 1.2.3
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Version: '1.2.2'"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "fails when the readme Stable tag differs from the release version" {
  write_plugin 1.2.3 1.2.2
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Stable tag: '1.2.2'"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "fails without credentials when dry_run is off" {
  unset SVN_PASSWORD
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must both be set"* ]]
}

@test "reads credentials from the env vars named by username_env and password_env" {
  export PARAM_USERNAME_ENV="WPORG_USER" PARAM_PASSWORD_ENV="WPORG_PASS"
  export WPORG_USER="other-user" WPORG_PASS="pw"
  unset SVN_USERNAME SVN_PASSWORD
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(svn log -q -r HEAD "${REPO_URL}" | sed -n 2p | cut -d'|' -f2 | tr -d ' ')" = "other-user" ]
}

@test "fails when the version is empty" {
  unset RELEASE_VERSION
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"empty or not a plain version"* ]]
}

@test "rejects a version_env that is not a variable name" {
  export PARAM_VERSION_ENV='X;rm'
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a valid environment variable name"* ]]
}

@test "rejects a slug with characters WordPress.org does not use" {
  export PARAM_SLUG="My_Plugin"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"lowercase letters"* ]]
}

@test "fails when the repository has no trunk/" {
  svn rm --quiet -m "drop trunk" "${REPO_URL}/trunk"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no trunk/ or tags/"* ]]
}

@test "returns to the caller's directory" {
  cd "${TEST_DIR}"
  wporg_svn_deploy >/dev/null
  [ "$PWD" = "${TEST_DIR}" ]
}

@test "does not move trunk back when an older version's job runs after a newer one" {
  write_plugin 1.2.4
  export RELEASE_VERSION="1.2.4"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  local before
  before="$(head_revision)"
  write_plugin 1.2.3
  export RELEASE_VERSION="1.2.3"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not moving trunk back"* ]]
  [ "$(head_revision)" -eq "${before}" ]
  [[ "$(svn cat "${REPO_URL}/trunk/readme.txt")" == *"Stable tag: 1.2.4"* ]]
}

@test "fails when tags/<version> exists but trunk serves an older version" {
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn cp --quiet -m "tag by hand" "${REPO_URL}/trunk" "${REPO_URL}/tags/1.2.4"
  write_plugin 1.2.4
  export RELEASE_VERSION="1.2.4"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"trunk's Stable tag is '1.2.3'"* ]]
}

@test "deploys over a trunk whose Stable tag is the legacy value trunk" {
  local wc="${TEST_DIR}/legacy"
  svn checkout --quiet "${REPO_URL}/trunk" "${wc}"
  printf '=== My Plugin ===\nStable tag: trunk\n' > "${wc}/readme.txt"
  svn add --quiet "${wc}/readme.txt"
  svn commit --quiet -m "legacy" "${wc}"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn ls "${REPO_URL}/tags/1.2.3/" >/dev/null
}

@test "version_lt compares numerically, not as text" {
  version_lt 1.9.0 1.10.0
  ! version_lt 1.10.0 1.9.0
  ! version_lt 1.2.3 1.2.3
}

@test "is_plain_version accepts only dot-separated whole numbers without leading zeros" {
  is_plain_version 1
  is_plain_version 1.2.3
  is_plain_version 10.0.11
  is_plain_version 0.1
  ! is_plain_version ""
  ! is_plain_version 1.2.3-rc1
  ! is_plain_version 1.01
  ! is_plain_version 1..2
  ! is_plain_version 1.2.
  ! is_plain_version trunk
}

@test "refuses a pre-release release version" {
  write_plugin 1.2.4-rc1
  export RELEASE_VERSION="1.2.4-rc1"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a plain version"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "refuses a release version with a leading zero" {
  write_plugin 1.02
  export RELEASE_VERSION="1.02"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a plain version"* ]]
}

@test "fails without committing when trunk's Stable tag is not a plain version" {
  local wc="${TEST_DIR}/rc"
  svn checkout --quiet "${REPO_URL}/trunk" "${wc}"
  printf '=== My Plugin ===\nStable tag: 1.2.4-rc1\n' > "${wc}/readme.txt"
  svn add --quiet "${wc}/readme.txt"
  svn commit --quiet -m "rc" "${wc}"
  local before
  before="$(head_revision)"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Stable tag is '1.2.4-rc1', which is not a plain version"* ]]
  [ "$(head_revision)" -eq "${before}" ]
}

@test "fails when tags/<version> exists but trunk has no readme" {
  svn cp --quiet -m "tag by hand" "${REPO_URL}/trunk" "${REPO_URL}/tags/1.2.3"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"names no version in Stable tag"* ]]
}

@test "fails when tags/<version> exists but trunk's Stable tag is the legacy value trunk" {
  local wc="${TEST_DIR}/legacy"
  svn checkout --quiet "${REPO_URL}/trunk" "${wc}"
  printf '=== My Plugin ===\nStable tag: trunk\n' > "${wc}/readme.txt"
  svn add --quiet "${wc}/readme.txt"
  svn commit --quiet -m "legacy" "${wc}"
  svn cp --quiet -m "tag by hand" "${REPO_URL}/trunk" "${REPO_URL}/tags/1.2.3"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"names no version in Stable tag"* ]]
}

@test "fails without checking out when build_dir contains a symbolic link" {
  ln -s my-plugin.php "${BUILD}/alias.php"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"contains symbolic links"* ]]
  [[ "$output" == *"alias.php"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "fails when assets_dir contains a symbolic link" {
  mkdir -p "${TEST_DIR}/assets"
  printf 'png' > "${TEST_DIR}/assets/banner-772x250.png"
  ln -s banner-772x250.png "${TEST_DIR}/assets/icon-128x128.png"
  export PARAM_ASSETS_DIR="${TEST_DIR}/assets"
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"contains symbolic links"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "replaces a file that became a directory and a directory that became a file" {
  echo "old" > "${BUILD}/extra"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn ls "${REPO_URL}/trunk/includes/helper.php" >/dev/null

  mv "${BUILD}/extra" "${TEST_DIR}/extra.old"
  mkdir "${BUILD}/extra"
  echo "<?php // new" > "${BUILD}/extra/new.php"
  mv "${BUILD}/includes" "${TEST_DIR}/includes.old"
  echo "now a file" > "${BUILD}/includes"
  write_plugin 1.2.4
  export RELEASE_VERSION="1.2.4"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(svn cat "${REPO_URL}/trunk/includes")" = "now a file" ]
  svn ls "${REPO_URL}/trunk/extra/new.php" >/dev/null
  [ "$(svn cat "${REPO_URL}/tags/1.2.4/includes")" = "now a file" ]
  svn ls "${REPO_URL}/tags/1.2.4/extra/new.php" >/dev/null
  # The earlier tag keeps the old layout.
  svn ls "${REPO_URL}/tags/1.2.3/includes/helper.php" >/dev/null
  [ "$(svn cat "${REPO_URL}/tags/1.2.3/extra")" = "old" ]
}

@test "expands environment variable references in slug, build_dir, main_file, assets_dir and svn_url" {
  mv "${BUILD}/my-plugin.php" "${BUILD}/plugin.php"
  mkdir -p "${TEST_DIR}/assets"
  printf 'png' > "${TEST_DIR}/assets/icon.png"
  export WPORG_SLUG="my-plugin" WPORG_ROOT="${TEST_DIR}" WPORG_MAIN="plugin.php" WPORG_URL="${REPO_URL}"
  export PARAM_SLUG='${WPORG_SLUG}'
  export PARAM_BUILD_DIR='$WPORG_ROOT/build'
  export PARAM_MAIN_FILE='${WPORG_MAIN}'
  export PARAM_ASSETS_DIR='${WPORG_ROOT}/assets'
  export PARAM_SVN_URL='${WPORG_URL}/'
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn ls "${REPO_URL}/tags/1.2.3/plugin.php" >/dev/null
  svn ls "${REPO_URL}/assets/icon.png" >/dev/null
}

@test "fails on a slug whose variable is unset instead of using the text" {
  unset WPORG_SLUG
  export PARAM_SLUG='${WPORG_SLUG}'
  run_step "${SCRIPT}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"slug '' must be"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "expand_env_refs expands only variable references and evaluates nothing" {
  export A="x" B="y z"
  unset C
  [ "$(expand_env_refs 'p/${A}/$B-q')" = "p/x/y z-q" ]
  [ "$(expand_env_refs 'plain/path')" = "plain/path" ]
  [ "$(expand_env_refs '${C}e')" = "e" ]
  [ "$(expand_env_refs '$1 $A')" = '$1 x' ]
  [ "$(expand_env_refs '$(touch '"${TEST_DIR}"'/ran)')" = '$(touch '"${TEST_DIR}"'/ran)' ]
  [ ! -e "${TEST_DIR}/ran" ]
  [ "$(expand_env_refs '`id` ${A')" = '`id` ${A' ]
  [ "$(expand_env_refs 'a$')" = 'a$' ]
}

@test "fails when build_dir is not a directory" {
  export PARAM_BUILD_DIR="${TEST_DIR}/missing"
  run_step "${SCRIPT}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"build_dir '${TEST_DIR}/missing' is not a directory."* ]]
}

@test "fails when the main plugin file is missing" {
  export PARAM_MAIN_FILE="other.php"
  run_step "${SCRIPT}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Main plugin file 'other.php' was not found"* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "reads the Stable tag from readme.md when there is no readme.txt" {
  mv "${BUILD}/readme.txt" "${BUILD}/readme.md"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  svn ls "${REPO_URL}/tags/1.2.3/readme.md" >/dev/null

  # An older version is then refused from trunk's readme.md too.
  write_plugin 1.2.2
  mv "${BUILD}/readme.txt" "${BUILD}/readme.md"
  export RELEASE_VERSION="1.2.2"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"trunk already serves 1.2.3"* ]]
  [ "$(head_revision)" -eq 2 ]
}

@test "readme.txt wins over readme.md" {
  printf 'Stable tag: 9.9.9\n' > "${BUILD}/readme.md"
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  [ "$(head_revision)" -eq 2 ]
}

@test "fails when the build has no readme" {
  mv "${BUILD}/readme.txt" "${BUILD}/notes.txt"
  run_step "${SCRIPT}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No readme.txt or readme.md in ${BUILD}."* ]]
  [ "$(head_revision)" -eq 1 ]
}

@test "creates assets/ when the repository has none, with a mime type per image kind" {
  svn delete --quiet -m "no assets" "${REPO_URL}/assets"
  export PARAM_ASSETS_DIR="${TEST_DIR}/assets"
  mkdir -p "${PARAM_ASSETS_DIR}"
  touch "${PARAM_ASSETS_DIR}"/{a.PNG,b.jpg,c.jpeg,d.gif,e.svg,notes.txt}
  run_step "${SCRIPT}"
  [ "$status" -eq 0 ]
  run svn propget -R svn:mime-type "${REPO_URL}/assets"
  [ "$(printf '%s\n' "$output" | sed "s#^${REPO_URL}/assets/##" | sort)" = "a.PNG - image/png
b.jpg - image/jpeg
c.jpeg - image/jpeg
d.gif - image/gif
e.svg - image/svg+xml" ]
  svn ls "${REPO_URL}/assets/notes.txt" >/dev/null
}

@test "fails on a username_env that is not a variable name, even in a dry run" {
  export PARAM_DRY_RUN="1" PARAM_USERNAME_ENV="not a name"
  run_step "${SCRIPT}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"username_env 'not a name' is not a valid environment variable name."* ]]
  [[ "$output" != *"Checking out"* ]]
}

@test "ensure_tools installs only the tools that are missing" {
  local bin="${TEST_DIR}/bin"
  mkdir -p "${bin}"
  ln -s "$(command -v env)" "$(command -v id)" "${bin}/"
  printf '#!/bin/sh\necho "$*" >> "%s/apt.log"\n' "${TEST_DIR}" > "${bin}/apt-get"
  printf '#!/bin/sh\nexec "$@"\n' > "${bin}/sudo"
  printf '#!/bin/sh\n' > "${bin}/rsync"
  chmod +x "${bin}"/{apt-get,sudo,rsync}
  PATH="${bin}" ensure_tools
  [ "$(cat "${TEST_DIR}/apt.log")" = "update -qq
install -y -qq subversion" ]
}
