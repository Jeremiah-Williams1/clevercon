# Package releases (`@clevercon/agent-sdk`, `@clevercon/mcp`)

How the two public npm packages are checked, pre-released and released. Publishing is **manual**:
a person runs a workflow. A pull request or a merge never publishes.

Files: `.github/workflows/release-packages.yml` (the release), `.github/workflows/release-rehearsal.yml`
(a practice run on a throwaway registry), `ops/ci/check-versions.mjs`, `ops/ci/release-plan.mjs`,
`ops/ci/release-publish.sh`, `ops/ci/registry-up.sh`, `ops/ci/release-rehearsal.sh`.

## The flow

| Step | Branch | What runs | Who starts it |
|---|---|---|---|
| 1. Change the package, bump the version in `package.json` | PR into `infra/main` | `dev-checks` (build, tests, pack check, version consistency), `release-rehearsal` (practice release on a local registry) | the PR |
| 2. Promote | PR from `infra/main` into `infra/staging` | `release-packages` **verify**: build, tests, version check, **release plan** against the real npm. The run summary lists what would be published and ends with a reminder to release. | the PR |
| 3. Pre-release | `infra/staging` | Run workflow `release-packages` on `infra/staging`: publishes `<version>-next.<run number>` under dist-tag **`next`**. | a person |
| 4. Testers try it | | `npm install @clevercon/mcp@next` | testers |
| 5. Promote | PR from `infra/staging` into `infra/prod` | verify again. The plan refuses a stable version that was never pre-released. | the PR |
| 6. Release | `infra/prod` | Run workflow `release-packages` on `infra/prod`: publishes `<version>` under **`latest`**, then creates the git tag. | a person (a reviewer approves) |

`package.json` always holds the **target stable version** (for example `0.5.1`). CI adds the `-next.N`
suffix on the runner only and never commits a version change.

## Versions, dist-tags, pre-releases

- A published version can never be changed or republished. A fix is a new version.
- A version with a suffix (`0.5.1-next.12`) is a **pre-release**. Version ranges such as `^0.5.0` skip
  pre-releases, so nobody receives one by accident.
- A **dist-tag** is a movable label. `latest` is what a plain install gets. `next` is for testers.
- The stable release is a rebuild of the same source with the plain version. The pre-release and the
  stable version are different files on npm.
- The SDK is published first, then the MCP. The MCP bundles the SDK at build time (`build.mjs`), so
  users do not install the SDK separately.

## What the release plan enforces

`release-plan.mjs` runs in verify and again right before publishing. It only reads (npm, git tags).

| Situation | Result |
|---|---|
| `package.json` holds a pre-release version | error: put the stable target there; CI adds the suffix |
| target version is not on npm yet, staging | publish `<target>-next.<run number>` under `next` |
| target version is not on npm yet, prod | publish `<target>` under `latest`, only if a `<target>-next.*` exists on npm; tag `<name>-v<target>` |
| target is lower than the highest stable on npm | error |
| target is already on npm and the package's published files changed since its tag | error: bump the version |
| target is already on npm and unchanged since its tag | skip |
| target is already on npm and its tag does not exist | warning, skip (the check cannot tell) |
| MCP unchanged but `packages/agent-sdk/src` changed since the MCP's tag | warning: the MCP bundles it, so MCP users do not get the change until the MCP is released |

"Published files" are `src`, `README.md`, `package.json`, the tsconfig files and (MCP) `build.mjs`.
Tests and examples do not count. A dependency update in the root lockfile is **not** detected.

Git tags are per package: `agent-sdk-v0.5.1`, `mcp-v0.6.1`. A stable release is tagged right after its
package is published, so a re-run after a half-finished release sees the first package as done.
Pre-releases get no git tag.

The workflow's `paths:` filter only decides whether verify runs at all (a PR or push that touches none
of the listed paths does not start it). It does not decide what is published: the plan does. A manual run
ignores the filter.

## The rehearsal

`release-rehearsal.yml` runs two practice releases on throwaway npm registries (Verdaccio) on the runner,
with no secrets:

1. `release-rehearsal.sh` publishes a pre-release and a stable version of both packages, installs the MCP
   like a user, starts it, and checks that a repeated version, a lower version and a wrong SDK range are blocked.
2. `release-flow-rehearsal.sh` runs the real `release-plan.mjs` and `release-publish.sh` in both modes: a first
   release (staging, then prod with git tags), an unchanged release is skipped, changes to examples and tests are
   ignored, a README change without a bump is blocked, a bump publishes as a pre-release and the MCP warns about
   the bundled SDK source, and blocked cases (prod without a pre-release, a lower version, a pre-release
   version in `package.json`).

It does **not** prove npm trusted publishing or provenance (they need the real npm).

## Reading a failure

| Message | Meaning |
|---|---|
| `changed since <tag> but the version was not bumped` | a published file changed; bump `version` in that package's `package.json` |
| `no <target>-next.* on the registry` | prod run for a version that was never pre-released; run staging first |
| `lower than the highest stable version on the registry` | the version in `package.json` went backwards |
| `range ... excludes this tree's ...` (check-versions) | the MCP's SDK range does not accept the SDK in the tree; npm would bundle a registry copy |
| `no baseline tag` (warning) | create the tag, see below |
| `unexpected branch` | the manual run was started on a branch other than `infra/staging` or `infra/prod` |

## Setting it up in the maintainer's repo

1. **Branches.** The workflow names `infra/staging` and `infra/prod` in three places: the `on:` block,
   the two `case` statements that pick the mode, and the Environment expression. Either create branches
   with those names or rename them. The publish job only runs when the repository is
   `clevercon-protocol/clevercon` (a condition in the `publish` job); change it if the repo moves.
2. **`repository` field (F31).** Add `repository` (`url` of the GitHub repo and `directory` of the
   package) to both `package.json` files. npm checks it against the repository that publishes.
3. **GitHub Environments.** Create `npm-staging` and `npm-prod` in Settings > Environments **before the
   first run**: a workflow that names a missing Environment creates it with no protection. Limit each to
   its own branch (deployment branches) and add a required reviewer to `npm-prod`. They hold no secrets.
   These are separate from the `staging` Environment used by the deploy and monitoring workflows.
4. **npm trusted publishers**, for each package, two entries: repository, workflow file name
   `release-packages.yml`, Environment `npm-staging`; and the same with `npm-prod`. Allow `npm publish`.
   Fields are case-sensitive and npm does not validate them when saved; a new entry must have its first
   successful publish within 2 days. Requirements: npm 11.5.1 or newer, Node 22.14 or newer, GitHub-hosted
   runners; the workflow already installs a new enough npm. No npm token is stored anywhere.
5. **Baseline tags.** Tag the commit each package was last published from:
   `git tag -a agent-sdk-v<version> <commit> -m "..."`, same for `mcp-v<version>`, then
   `git push origin <tag>`. Without them the plan cannot tell an edited package from a released one.
6. **Branch protection** on `infra/staging` and `infra/prod` (required review, the checks above). The
   `promotion-guard` workflow blocks PRs that go down the chain.

## Not verified yet

- npm trusted publishing and provenance end to end (needs the real npm).
- `npm publish -w <name>` together with trusted publishing; the docs do not say. If it fails, publish
  from inside each package folder instead (one line in `release-publish.sh`).
- `npm install -g npm@11` in the publish job is not pinned to an exact version.
- The prod mode cannot run until a prod branch exists, and `release-plan.mjs` and `release-publish.sh`
  have not been rehearsed against the local registry.
- Where the baseline tags belong depends on which commit each version was actually published from.
