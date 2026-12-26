# Releasing AppPackager Suite

A release ships two assets built from fourteen repositories: the signed `SuiteSetup-<version>.exe` installer and the `AppPackagerSuite-<version>.zip` module zip, plus `checksums.txt`. The installer is built and signed by `.github/workflows/release.yml`. Never publish an installer built on a workstation: it is unsigned.

This file is excluded from the module zip and the installer payload is built from the release tag.

## 1. Every component must already be released

The installer carries thirteen component repositories plus this repository. For each component, the latest GitHub release must be the commit you want to ship. The build refuses anything else.

Release a component first (its own procedure, for example `app-packager/RELEASING.md`) when it has commits or changes that belong in the suite.

Local check, from `C:\projects\app-packager-suite`:

```powershell
.\tools\build-suite-installer.ps1 -ValidateOnly
```

| Build error | Meaning | Fix |
|---|---|---|
| `working tree has N uncommitted change(s)` | A component checkout is dirty. | Commit and release the change, or `git stash` it for the local check and `git stash pop` afterwards. The workflow builds from clean clones and is not affected. |
| `HEAD (...) is not the vX commit ...; N commit(s) past the tag would ship unreleased` | A component has commits after its latest tag. | Release that component, or check out its tag locally. The workflow uses the release tag and is not affected, but the commits will not ship. |
| `payload carries version X but the latest release tag is vY` | The version in the component does not match its tag. | Fix the version in that component and release it. |
| `tag vX is not on origin` / `has no GitHub release` | The component tag was never pushed or released. | Push the tag and publish the component release. |

## 2. Set the version

The version is `YYYY.MM.DD.BBBB`: the release date, then a four-digit, zero-padded build number that increases by 1 per release and never resets. The same version is the tag, `ModuleVersion`, the installer version and the zip version. Keep the zero-padded text everywhere; `[version]` drops the leading zeros.

1. `SuiteCommon/SuiteCommon.psd1`: set `ModuleVersion` to the new version.
2. `CHANGELOG.md`: add the entry at the top. Shape used for component refreshes:

```
## [2026.09.18.0029] - 2026-09-18

### Installer

- Carry app-packager 2026.09.18.0090; the other eleven components are unchanged.
```

3. Run the tests with Pester 5.7.1 under Windows PowerShell 5.1 (`powershell.exe`) and under PowerShell 7 (`pwsh.exe`): `Invoke-Pester -Path Tests`. Any failure on either host stops the release. The workflow runs the same tests on both hosts and stops before the build when one fails.

   The repository x guard matrix (`Tests\RepoGuardMatrix.Tests.ps1`) reads the Tests folder of 12 component repositories. Without them the tests of those repositories skip. For a local or lab run, clone the 12 repositories beside the suite clone and set `SUITE_REQUIRE_REPOS=1`, as `.github/workflows/ci.yml` does. Then a missing repository fails its test and does not skip it:

   ```powershell
   $repos = 'client-health', 'collection-and-compliance-manager', 'collection-manager', 'deployment-helper', 'detection-tester', 'device-inspector', 'dp-content-manager', 'installer-analysis', 'maintenance-window-manager', 'pivots-and-scripts', 'site-hygiene', 'update-planner'
   $parent = Split-Path -Parent (Get-Location)   # run from the suite clone; the repositories go in its parent folder
   foreach ($repo in $repos) {
       git clone --quiet --depth 1 "https://github.com/jasonulbright/$repo.git" (Join-Path $parent $repo)
       if ($LASTEXITCODE -ne 0) { throw "clone failed for $repo" }
   }
   $env:SUITE_REQUIRE_REPOS = '1'
   Import-Module Pester -RequiredVersion 5.7.1
   Invoke-Pester -Path Tests
   ```

   To clone the repositories into another folder, set `SUITE_REPOS_ROOT` to that folder. On the lab, `tools\Run-LabProbe.ps1 -WithRepos` does the clone, sets both variables and removes the clones at the end: `.\tools\Run-LabProbe.ps1 -Worktree <suite clone> -WithRepos -ProbeArgs 'Import-Module Pester -RequiredVersion 5.7.1; Invoke-Pester -Path .\Tests -Output Minimal'`.
4. Commit as `Release <version>: <summary>`, then tag and push:

```bash
git tag -a v<version> -m v<version>
git push origin main v<version>
```

## 3. Run the signed build

```bash
gh workflow run release.yml -R jasonulbright/app-packager-suite --ref main \
  -f tag=v<version> -f headline="<N> of 14 components refreshed"
gh run watch -R jasonulbright/app-packager-suite $(gh run list -R jasonulbright/app-packager-suite --workflow release.yml -L 1 --json databaseId --jq '.[0].databaseId')
```

The workflow:

1. Runs `Invoke-Pester -Path Tests` from the tag with Pester 5.7.1 in two separate jobs, one under Windows PowerShell 5.1 and one under PowerShell 7. A failed job stops the run before the build.
2. Checks the tag is `vYYYY.MM.DD.BBBB` and equals `ModuleVersion`.
3. Clones each component at its latest GitHub release beside this repository. The run stops when the clone is not on the commit that the release tag names. The job summary lists each tag and commit.
4. Installs NSIS and runs `tools/build-suite-installer.ps1 -SuiteVersion <version> -AllowUnpublished app-packager-suite`. The build stages the payload in a new folder under the runner's temp path, so the checkout stays clean for the release guard.
5. Builds `AppPackagerSuite-<version>.zip` with `git archive`, excluding `Tests`, `*.Tests.ps1`, `.github` and this file.
6. Signs the installer with Azure Artifact Signing (`signalridgelabs` / `SRL-Public`) through the `release` environment's federated credential, then verifies the signature is valid, from `CN=Jason Ulbright`, timestamped, and issued by a pinned authority. The pins are also in `SuiteCommon.psm1`.
7. Writes `checksums.txt` (`<sha256>  <name>`, two spaces) and creates a **draft** release titled with the tag, notes = changelog entry + `Full changelog: CHANGELOG.md`. The `headline` input is used only when the changelog entry has no `##` headline.

The `release` environment holds `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID`. The Entra app's federated credential must trust the subject GitHub sends for this repository:

```
repo:jasonulbright@263023789/app-packager-suite@1334079327:environment:release
```

This repository sends GitHub's ID-based subject (`use_immutable_subject: true`). The subject carries the repository name, so a rename changes it; the repository ID does not change. A credential holding any other subject fails the Azure login with `AADSTS700213: No matching federated identity record found`. Read the subject GitHub sends with:

```bash
gh api repos/jasonulbright/app-packager-suite/actions/oidc/customization/sub
```

The credential subject is `<sub_claim_prefix>:environment:release`.

After the credential is fixed, re-run only the failed jobs; the build artifact is kept for 7 days:

```bash
gh run rerun <run id> -R jasonulbright/app-packager-suite --failed
```

## 4. Verify, then publish

```bash
mkdir -p verify && cd verify
gh release download v<version> -R jasonulbright/app-packager-suite --clobber
sha256sum -c checksums.txt
powershell -NoProfile -Command "Get-AuthenticodeSignature .\SuiteSetup-<version>.exe | Format-List Status, SignerCertificate, TimeStamperCertificate"
gh release edit v<version> -R jasonulbright/app-packager-suite --draft=false --latest
```

Publish only when both checksums report OK and the signature status is `Valid`.

## 5. If a release is wrong

Delete the release and the tag, fix the cause, and run the procedure again with the same version:

```bash
gh release delete v<version> -R jasonulbright/app-packager-suite --yes
git push origin :refs/tags/v<version>
git tag -d v<version>
```

## 6. Drift guard: a component release without a suite release

A component release that no suite release follows ships an old tool in the installer. `tools/Test-SuiteDrift.ps1` finds it. It is read only: it uses `gh` and the GitHub API and changes nothing.

```powershell
.\tools\Test-SuiteDrift.ps1
```

Run it before a suite release (the BEHIND rows are what the release must carry) and after it (every row must be OK). It lists each component, its latest release tag, the version the latest published suite release carries, where that version was read, and the status.

| Status | Meaning | Result |
|---|---|---|
| OK | The suite carries the latest component release. | none |
| BEHIND | The latest component release is newer than the carried version. | Warning. Failure when the component release is more than 72 hours old (`-GraceHours`). |
| AHEAD | The suite carries a newer version than the latest release. A release was retracted or replaced. | Warning. Check by hand. |
| UNKNOWN | No carried version could be read. | Warning. |

The carried version comes from the `suite-manifest.json` asset of the suite release (published since the release after 2026.11.22.0110), or, for an earlier release, from the `Carry <component> <version>` lines in the release notes. Write those lines for every component a suite release refreshes, as the changelog shape in section 2 requires.

Exit codes: 0 no failure, 1 a component is BEHIND past the grace period, 2 GitHub could not be read.

The workflow `.github/workflows/suite-drift.yml` runs the same script every day at 06:17 UTC and on demand (`gh workflow run suite-drift.yml -R jasonulbright/app-packager-suite`). A failed run is the signal that a component release waited more than 72 hours for its suite release. Fix it by running sections 1 to 4.
