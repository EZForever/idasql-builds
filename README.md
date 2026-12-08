# idasql-builds

> [!NOTE]
> **AI generated content:** This repository is fully created and maintained by an AI agent (DeepSeek-V4.1-Flash-1017 + DeepSeek Harness). Use at your discretion.

Windows x86_64 builds of [IDASQL](https://github.com/allthingsida/idasql) for IDA 9.5,
packaged with the agent prompts and the matching [idasql-skills](https://github.com/allthingsida/idasql-skills)
bundle, published automatically when IDASQL cuts a release.

The one deliberate difference from the official idasql releases: these binaries link the
C runtime **dynamically** (`MultiThreadedDLL`, VCRUNTIME140/MSVCP140/UCRT) instead of the
static CRT used upstream.

## What a build produces

```text
idasql-v<idasql-version>-ida95-windows-x86_64/
├── cli/
│   └── idasql.exe
├── plugin/
│   └── idasql.dll
├── prompts/            # idasql's prompts/ directory (idasql_agent.md, ...)
└── skills/             # idasql-skills' plugins/idasql/skills contents
```

`plugin/` intentionally has no `ida-plugin.json`: the descriptor is only needed for HCLI
packaging, not for the plugin to load.

Every run that builds uploads the three release assets:

| File | Purpose |
|---|---|
| `idasql-v<version>-ida95-windows-x86_64.zip` | the package above, ready to distribute |
| `SHA256SUMS.txt` | SHA-256 of that zip |
| `BUILD_INFO.json` | versions, commits and dependency revisions that produced it |

## When it runs, and when it does not

Triggered daily at 04:17 UTC and by `workflow_dispatch`.

| Situation | Result |
|---|---|
| Scheduled, `idasql` has no release newer than the newest release here | Skip (green, no build) |
| Scheduled, latest `idasql` release has no `idasql-skills` release with the same tag | Skip (green, no build) |
| Scheduled, new `idasql` release + matching skills release | Build, upload artifact, publish release |
| Manual | Build the latest published `idasql` release (or the given tag), upload artifact, **no release** |
| Any validation failure | Red run, nothing published; the next daily run retries |

A release in this repository is the "last build" watermark, so manual builds (which do
not publish) are rebuilt and released by the next scheduled run.

Four-component tags such as `idasql v0.0.18.1` are skipped while `idasql-skills` has no
`v0.0.18.1` release, because tags must match exactly.

## Running it in your repository

No personal access token and no repository secret is required.

- **Upstream reads** (`idasql`, `idasql-skills`, the IDA SDK, and the dependency clones) are
  public and are fetched anonymously: the workflow calls `https://api.github.com` with plain
  `curl` and clones with plain `git`. The job token is scoped to this repository only, and a
  cross-repository API call made with it returns 404 even for public data, so it is not used
  there.
- **This repository's releases** use the automatic `GITHUB_TOKEN` (`GH_TOKEN`/`GH_REPO` are set
  from `github.token` and `github.repository`); the release job requests
  `permissions: contents: write`.

What the repository needs:

1. Actions enabled, and this workflow on the **default branch** — both `schedule` and
   `workflow_dispatch` only run from there.
2. *Settings → Actions → General → Workflow permissions*: the default token may stay
   read-only, because the release job asks for `contents: write` explicitly. If your
   organization enforces a policy that forbids that, the release step fails with 403 and the
   artifact is still uploaded; allow write for this repository's workflows to publish.
3. Nothing else. A private repository works too (Actions minutes apply, Windows runners are
   billed at twice the rate); upstream repositories remain public either way.

Optional: repository variable `IDASQL_IDA_VERSION` (Settings → Secrets and variables →
Actions → Variables) to change the default IDA version. There are no secrets to add.

If you use a fork, enable Actions in the fork and expect scheduled runs to be disabled until
you do; GitHub also disables schedule triggers after 60 days without repository activity.

A release created with `GITHUB_TOKEN` does not trigger `on: release` workflows in this
repository — that is GitHub's standard behavior, not a misconfiguration.

## Manual runs

| Input | Default | Meaning |
|---|---|---|
| `ida_version` | `9.5` | IDA version to build for. Must exist in the release's `.github/release-revisions.json`. |
| `idasql_tag` | empty | Release tag to build, e.g. `v0.0.19`. Empty means the latest published release. |

Scheduled runs use the same `9.5` default; set the repository variable
`IDASQL_IDA_VERSION` to change it without editing the workflow.

Because the watermark is the idasql version, switching to a different IDA version for a
release that was already built needs one manual run (which uploads an artifact without
publishing); the daily run stays idle until the next idasql release.

For the first run, use **Actions → build-idasql-package → Run workflow**: a manual run builds
the current latest idasql release and uploads the artifact without publishing, which is the
safest way to confirm the toolchain before a scheduled release.

## Release naming

Tag and title:

```text
tag:   idasql-v0.0.20-ida95-windows-x86_64
title: IDASQL 0.0.20 for IDA 9.5 (Windows x86_64, dynamic CRT)
```

The release carries the zip, `SHA256SUMS.txt` and `BUILD_INFO.json`, plus notes listing
every revision (idasql, idasql-skills, IDA SDK, ida-cmake, libxsql, fastmcpp).

## How the build works

1. Resolve the newest `idasql` release, apply the two gates above, and check that the
   chosen IDA version is in that tag's reviewed dependency lock.
2. Clone `idasql` and `idasql-skills` at the tag and `HexRaysSA/ida-sdk` at the pinned SDK
   ref, verifying the SDK commit.
3. Configure with Visual Studio 2022 / x64, `IDASQL_BUILD_EXAMPLES=OFF`, and the dependency
   revisions from the lock.
4. Build Release.
5. Stage `cli`, `plugin`, `prompts` and `skills`.
6. Validate, package, upload the package artifact (and publish, on scheduled runs).

No tests, provenance files, or the upstream release packaging script are used.

### The dynamic CRT override

`ida-cmake`'s `cmake/platform.cmake` sets

```cmake
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
```

in the consuming project's directory scope, so passing `-DCMAKE_MSVC_RUNTIME_LIBRARY=...`
on the command line is silently shadowed and every target still gets `/MT`. The build step
therefore inserts a small guarded override immediately after
`find_package(idasdk REQUIRED)` in the checked-out `CMakeLists.txt` and configures with
`-DIDASQL_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL`. The insertion is asserted, and the
configure log must report the requested runtime.

The patch is applied to the throwaway checkout only; nothing is upstreamed.

### Validation

`.github/scripts/validate-artifact.ps1` fails the run unless:

- `cli`, `plugin`, `prompts` and `skills` exist and are non-empty;
- `idasql.exe` and `idasql.dll` are x86_64 PE files;
- both binaries contain the version from `idasql_version.hpp`;
- every Release configuration in the **CMake-generated** `.vcxproj` files requests
  `MultiThreadedDLL` (a statically linked target says plain `MultiThreaded`);
- both binaries import `VCRUNTIME140.dll`, which a static-CRT build never does.

Checked-in Visual Studio projects that ship *inside* fetched sources are not part of the
build and are counted and ignored: zlib's `contrib/vstudio` keeps `zlibstat.vcxproj`,
`zlibvc.vcxproj`, `miniunz`, `minizip`, `testzlib` and `testzlibdll` under
`build/_deps/zlib_httplib-src`, and those files hardcode the static CRT. The real zlib
targets (`zlibstatic`, `zlib` in `build/_deps/zlib_httplib-build`) do inherit the dynamic
runtime and are checked.

The import table is parsed directly, so the check does not depend on `dumpbin` being found.

## Requirements for users

- IDA 9.5 for Windows x86_64.
- The Microsoft Visual C++ 2015-2022 x64 redistributable, because the CRT is linked
  dynamically. For the plugin, `VCRUNTIME140.dll` and `MSVCP140.dll` must be resolvable
  from `IDA.exe`'s directory or from the system.

## Repository layout

```text
.github/workflows/build-idasql.yml     # the workflow
.github/scripts/validate-artifact.ps1  # package validation
```

