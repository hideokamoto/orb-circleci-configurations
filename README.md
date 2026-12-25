# configurations

[![CircleCI Build Status](https://circleci.com/gh/hideokamoto/orb-circleci-configurations.svg?style=shield "CircleCI Build Status")](https://circleci.com/gh/hideokamoto/orb-circleci-configurations) [![CircleCI Orb Version](https://badges.circleci.com/orbs/hideokamoto/configurations.svg)](https://circleci.com/developer/orbs/orb/hideokamoto/configurations) [![GitHub License](https://img.shields.io/badge/license-MIT-lightgrey.svg)](https://raw.githubusercontent.com/hideokamoto/orb-circleci-configurations/master/LICENSE) [![CircleCI Community](https://img.shields.io/badge/community-CircleCI%20Discuss-343434.svg)](https://discuss.circleci.com/c/ecosystem/orbs)

`hideokamoto/configurations` collects CI/CD building blocks that were previously
duplicated across several projects' CircleCI Config Source YAML files, and
packages them as reusable orb commands, jobs, and executors. It covers:

- **Deploy markers** — wrapping a deployment's steps with `circleci run
  release` plan / start / success / failure updates, so CircleCI Deploys
  history stays accurate even when a deploy is canceled or fails partway
  through.
- **Path-based skip logic** — skipping a job when the changed files don't
  match a given pattern, with a deterministic base-revision / tag fallback
  chain.
- **npm publish over OIDC** — publishing packages without a long-lived npm
  token, using CircleCI's OIDC identity federation.
- **AWS CDK and Cloudflare Workers deploy jobs** — parameterized deploy /
  cancel jobs for both targets (planned; see below).
- **GitHub Release automation** — resolving the deploy tag for a commit,
  generating release notes from CircleCI Deploy Diff Summaries (with a
  `gh --generate-notes` fallback), and creating the GitHub Release
  idempotently.

Migration status (tracked in the [epic, #1](https://github.com/hideokamoto/orb-circleci-configurations/issues/1)):

- **Released:** the digest-pinned executors, the Phase 1 commands, and the
  jobs listed under [Current components](#current-components).
- **Approach:** a job is added only where the same logic is repeated in two
  or more Config Source templates of hideokamoto/circleci-configurations
  (one template already serves many projects, so moving single-template
  logic here removes no duplication). Steps that only one template has stay
  in that template, composed from this orb's commands.
- **Planned:** `v1.0.0` (#31).
- **Not planned:** whole deploy jobs for AWS CDK, cdkd and Cloudflare Workers
  (#21, #22, #23; the remaining steps exist in one template each), a
  `node_test` job (#19; use `circleci/node`'s `node/test`), Changesets and
  release-please release jobs (#27, #28), a tag-triggered publish job (#26),
  an AI-DLC validation job (#29; no pipeline uses those templates), the
  arm64 Docker Buildx support for CDK (#7; the arm64 templates are being
  retired), SBOM generation and sending it to Port (#17, #30), a bun install
  command (#12), and a skip-on-release-commit command (#16).

Each component's own `description` (visible via `circleci orb info` and the
orb registry) is the source of truth for its exact contract; this README is
the map, not the spec.

---

## Current components

| Type | Name | Purpose |
| --- | --- | --- |
| executor | `base_pinned` | Digest-pinned `cimg/base` image for lightweight, non-language-specific steps. |
| executor | `trivy` | Digest-pinned `aquasec/trivy` image for SBOM generation and vulnerability scanning. |
| command | `audit_deps` | Detects the checkout's package manager (pnpm/npm) and runs its security audit. |
| command | `chunk_audit_fix` | Asks CircleCI's Chunk agent to open a `fix(deps):` PR after a failed dependency audit. |
| command | `install_cdkd` | Installs a version-pinned cdkd CLI. |
| command | `create_github_release` | Idempotently creates a GitHub Release for the deploy tag resolved by `resolve_deploy_tag`. |
| command | `resolve_previous_deploy_tag` | Resolves the release tag before the current one from the commit graph. |
| command | `generate_release_notes_from_deploy_diff` | Installs the standalone CircleCI CLI (sha256-pinned), then generates release notes from CircleCI Deploy Diff Summaries, falling back to `gh release create --generate-notes`. |
| command | `npm_publish_oidc` | Publishes an npm package via npm Trusted Publishing (OIDC), without a long-lived npm token. |
| command | `deploy_marker_update` | Updates a CircleCI Deploys release marker's status (used by `with_deploy_marker`, or standalone). |
| command | `with_deploy_marker` | Wraps deployment steps in a CircleCI Deploys release marker (plan, RUNNING, then SUCCESS or FAILED). |
| command | `skip_unless_changed` | Halts the job based on the paths changed between the base and head revisions, per `mode` and `pattern`: by default (`skip_if_only_matches`) it halts when every changed path matches `pattern` (e.g. docs-only changes); `skip_unless_matches` halts when no changed path matches. When `base_revision` is empty, `fallback` picks the base: the last deploy tag (default), the parent commit, or `merge_base` (the branch point on a branch, the previous commit on the default branch) for checks that run on every branch. |
| command | `resolve_deploy_tag` | Reads back the deploy tag pushed to a commit and exports it to `$BASH_ENV`. |
| command | `push_deploy_tag` | Pushes a date-stamped release tag for the deployed commit (default UTC `YYYY.MM.DD-<sha7>`), skipping if it already exists. If you override `date_format` / `sha_length`, keep `skip_unless_changed`'s `deploy_tag_glob` and the `tag_regex` of `resolve_deploy_tag` / `resolve_previous_deploy_tag` in sync. |
| command | `wporg_svn_deploy` | Publishes a built plugin directory to its WordPress.org plugin SVN repository (trunk, `tags/<version>`, optional assets) in one commit, after checking the plugin header `Version:` and the readme `Stable tag:` against the release version; accepts only plain versions such as 1.2.3, refuses symbolic links in the build, skips when the tag already exists or trunk already serves a newer version, passes the password on stdin only, and expands `$NAME` / `${NAME}` in its slug and path parameters so a shared job can pass values known only at run time. Invoke its job with a `serial-group` (a workflow key the command cannot set). Its behavior under concurrent and rerun pipelines is modeled in `specs/wporg_svn_deploy.qnt`. |
| command | `detect_verification_removal` | Fails the job when the diff from the default branch adds `ignoreBuildErrors: true`, `--passWithNoTests` or `passWithNoTests: true`, `\|\| true` on a test run, a test glob in tsconfig `exclude`, `.only` or `.only.each`, or deletes a test file (including any JS/TS file under `__tests__`) whose source stays; reports suppressions and skips as warnings only. The default branch is read from origin's HEAD, not from a parameter. Exceptions go in `allow`, and changing the guard's own invocation in any `.circleci` YAML file fails it too. Fails closed when the default branch or the base cannot be resolved. |
| command | `cdk_synth` | Runs `cdk synth` against a placeholder AWS account/region, so a validate job can synth without real AWS credentials. |
| job | `cdk_validate` | Builds an AWS CDK app and runs `cdk_synth` (placeholder account/region), optionally followed by the test script and `store_test_results`. |
| job | `verification_guard` | Runs `detect_verification_removal` on `base_pinned` and stores its JSON report as an artifact. Make it a required status check so deleting the job blocks the merge. |
| job | `deploy_cancel` | Marks the workflow's Deploys marker CANCELED after the deploy job was canceled or failed, tolerating a marker the deploy job already resolved. |
| job | `dependency_audit` | Runs `audit_deps` (lockfile detection, or `package_manager` set to `pnpm` or `npm`), then on failure the `chunk_audit_fix` command and a Slack notification. |
| job | `github_release_from_deploy_tag` | Creates a GitHub Release for the deploy tag on the current commit (`resolve_deploy_tag` → `gh/setup` → existing-release check → `resolve_previous_deploy_tag` → `generate_release_notes_from_deploy_diff` → `create_github_release`). Run it after the job that pushes the tag. |
| job | `npm_semantic_release` | Releases an npm package (pnpm / bun / npm, or a pnpm workspace via multi-semantic-release) with a pinned semantic-release and publishes it over OIDC through `npm_publish_oidc`. |
| job | `tag_release` | Pushes the date-stamped deploy tag after a deploy (`skip_unless_changed` → `gh/setup` → `push_deploy_tag`), reusing a deploy tag the commit already has instead of adding a second one. `deploy_tag_glob` is a parameter of this job. Keep it in sync with `date_format` and `tag_regex` when those are overridden. |

Both executors pin their Docker image by digest rather than by a mutable tag
(such as `:current`), so a given commit's CI behavior stays reproducible over
time. See each executor's `description` in `src/executors/` for the full
update procedure (monthly tag check for `base_pinned`, Aqua Security advisory
review for `trivy`); in short:

1. Pull the new tag and resolve its current digest:
   ```bash
   docker pull cimg/base:<new-tag>
   docker inspect --format='{{index .RepoDigests 0}}' cimg/base:<new-tag>

   # Trivy: same idea, review Aqua Security's advisories for the new tag first
   docker pull aquasec/trivy:<new-tag>
   docker inspect --format='{{index .RepoDigests 0}}' aquasec/trivy:<new-tag>
   ```
2. Update the executor's `digest` parameter default (not the tag reference
   in an `image:` field — both executors only hold the digest there, pinned
   via the `digest` parameter) together with the corresponding tag mentioned
   in that parameter's own `description` — never the digest alone, since that
   would silently decouple the human-readable tag from what actually runs.

## `src/` layout and development flow

```
src/
  @orb.yml        # description / display / imported orbs (node, gh, slack)
  commands/       # reusable step sequences (added from Phase 1)
  jobs/           # ready-to-call jobs (added from Phase 2)
  executors/      # base_pinned, trivy
  scripts/        # shell backing commands, included via <<include(...)>> (added from Phase 1)
  tests/          # BATS unit tests for scripts, run by circleci/bats in CI
  examples/       # usage examples shown on the orb registry page
```

Design rationale for each component — why a parameter exists, why a piece of
logic behaves the way it does — lives in that component's `description` field
(orb registry pages don't preserve YAML comments) and, where broader context
is useful, in this README.

Before opening a PR, run the same checks CI runs, from the repository root:

```bash
# Pack the orb source into a single orb.yml and validate it
circleci orb pack src > /tmp/orb.yml
circleci orb validate /tmp/orb.yml --skip-update-check

# Lint shell scripts backing commands (skips cleanly when none exist yet)
if compgen -G 'src/scripts/*.sh' > /dev/null; then shellcheck src/scripts/*.sh; fi

# Run BATS unit tests
bats src/tests

# Lint YAML style
yamllint -c .yamllint src .circleci

# Check that boolean parameters passed to scripts are tested with "1"
bash .circleci/scripts/check-bool-env-tests.sh

# Check that copied parameter defaults and shell functions still match
bash .circleci/scripts/check-shared-defaults.sh
```

`.circleci/config.yml` runs the equivalent checks (`orb-tools/lint`,
`orb-tools/pack`, `orb-tools/review`, `shellcheck/check`, `bats/run`,
`check-bool-env-tests`, `check-shared-defaults`) on every push.

A boolean parameter placed in a run step's `environment:` reaches the script
as `"1"` / `"0"`, not `"true"` / `"false"`, so scripts accept both forms
(`is_true`). `check-bool-env-tests` fails when such a parameter
has no BATS test in `src/tests/<script>.bats` that sets it to `"1"`.

Each script is inlined into its run step on its own, so scripts cannot share a
file. A function that several scripts need, such as `is_true`, is copied into
each of them, and `check-shared-defaults` fails when the copies differ.

`.circleci/test-deploy.yml` is injected with the packed orb and runs
integration-style jobs against real orb components (see
`test_base_pinned_executor` / `test_trivy_executor`) before any dev or
production publish.

---

## Resources

[CircleCI Orb Registry Page](https://circleci.com/developer/orbs/orb/hideokamoto/configurations) - The official registry page of this orb for all versions, executors, commands, and jobs described.

[CircleCI Orb Docs](https://circleci.com/docs/orb-intro/#section=configuration) - Docs for using, creating, and publishing CircleCI Orbs.

### How to Contribute

We welcome [issues](https://github.com/hideokamoto/orb-circleci-configurations/issues) to and [pull requests](https://github.com/hideokamoto/orb-circleci-configurations/pulls) against this repository!

### How to Publish An Update

CI and release run as two separate CircleCI pipelines, each with its own
config file (managed in hideokamoto/circleci-infra):

| Pipeline | Triggered by | Config | Publishes |
| --- | --- | --- | --- |
| `ci` | pull request opened (non-draft), marked ready for review, or pushed to while not a draft | `.circleci/config.yml` → `.circleci/test-deploy.yml` | `hideokamoto/configurations@dev:<commit-SHA1>` |
| `release` | push to `main` (a merged pull request) | `.circleci/release.yml` → test-deploy's tests + `.circleci/release-workflow.yml` | `hideokamoto/configurations@<version>` |

The integration tests are defined once, in `.circleci/test-deploy.yml`.
`.circleci/scripts/build-release-config.sh` builds the release pipeline's
config from it: the same test jobs and `orb-tools/pack`, with the dev orb
publish replaced by the `release` job, which requires all of them. A test
job added to `test-deploy.yml` therefore gates both the dev orb and the
release. The `check-release-config` job in `.circleci/config.yml` builds
that config on every pull request.

Production versions are released automatically when a pull request is
merged to `main`; nobody pushes a tag or drafts a GitHub Release by hand, so
a merge made by an AI coding agent releases exactly like one made by a
person. The `release` job runs
[semantic-release](https://semantic-release.gitbook.io/) (configured in
`.releaserc.json`):

1. The next version is derived from the
   [Conventional Commits](https://conventionalcommits.org/) since the last
   `v*` tag: `feat` → minor, `fix` / `perf` → patch. A merge containing only
   `docs`, `chore`, `ci`, `test`, `refactor`, ... commits releases nothing.
   Use squash-and-merge with a Conventional Commit title so each merge is
   one commit.
2. The packed orb is published to the registry as
   `hideokamoto/configurations@<version>` **before** any tag exists, so a
   failed publish leaves no tag and re-running the job retries the same
   version.
3. The `v<version>` tag and a GitHub Release (with generated notes) are then
   created as a record of what was published.

The orb is pre-GA, so versions stay at `0.x`:

- **First release.** semantic-release would start at `1.0.0`. When no `v*`
  tag exists yet, the release job tags the commit before the merge as
  `v0.0.0`, so the first release is `0.1.0`. semantic-release pushes that
  `v0.0.0` tag along with `v0.1.0`.
- **Breaking changes** (`!` or a `BREAKING CHANGE:` footer) bump the minor
  version while in `0.x` (`releaseRules` in `.releaserc.json`). To go GA,
  remove that rule; the next breaking change then releases `1.0.0`.

Prerequisites: the `circleci` context provides `CIRCLE_TOKEN` (orb
publishing) and the `github` context provides `GITHUB_TOKEN`
(`contents:write` on this repository).

If the tag push fails after the orb was published (re-running then stops
at "version already exists"), check that the registry has
`hideokamoto/configurations@<version>` built from the commit the release
job ran on, then push the missing tag at that commit
(`git tag v<version> <sha> && git push origin v<version>`); the next merge
continues from it.

### Development Orbs

The `ci` pipeline publishes a [Development orb](https://circleci.com/docs/orb-concepts/#development-orbs)
for every pull request build (`pub_type: dev`, requiring `orb-tools/pack`
and all test jobs, using the `circleci` context) — no changes are needed to
try an in-progress change before a release:

- **Every non-draft pull request** publishes
  `hideokamoto/configurations@dev:<commit-SHA1>` for its head commit (draft
  pull requests run nothing until they are marked ready for review). Use
  this to try a specific commit from another repository.
- There is no moving dev label (such as `dev:alpha`); use a released
  version, or a specific `dev:<commit-SHA1>`.

Dev orbs expire 90 days after their last publish, so long-lived pipelines
should not depend on a dev label. The job output contains a link to the
Development orb Registry page. See
[orb-tools/publish](https://circleci.com/developer/orbs/orb/circleci/orb-tools#jobs-publish)
for the full set of parameters (e.g. `enable_pr_comment`, `github_token`) if
you want to adapt this for a different repository.
