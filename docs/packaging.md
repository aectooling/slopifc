# Build and verify the packages

## Local release from Windows

Use PowerShell in the repository root. Install Python 3.12+, uv, Git for
Windows, Zig 0.17.1, .NET 8 SDK, Node 22.22.2+ with npm 12.0.1, Bun, Gitleaks and Rhino 8
with Yak on PATH. The script also recognises a local Zig installation at
`.work/zig-x86_64-windows-0.17.1`. The Grasshopper host test uses a licensed
Rhino installation. The first build sets up Python tools and Wrangler under
`.work`. Keep credentials outside this directory and out of the checkout.

1. Run `python scripts/release status` to compare the current versions with
   the four registries and the live site. This command does not publish.
   For the next release, substitute unused versions in the example below,
   then edit `CHANGELOG.md`.
   Omit `--yak` when leaving the Grasshopper version unchanged.

   ```powershell
   python scripts/bump-version 0.2.4 --yak 0.1.0-beta.4
   python scripts/release status
   ```

2. Build and test locally. A build uploads nothing. For a partial release,
   pass just the target names, for example `python scripts/release build nuget yak`.

   ```powershell
   python scripts/release build
   ```

3. Review the files under `out/release/<version>` and the static site under
   `examples/.site`. A successful check writes a SHA-256 manifest for each
   target. To recheck an existing build, run `python scripts/release verify nuget`
   or substitute any other target. The local runtime checks cover Windows.
   Test on the other platforms when available before publishing.

4. Publish one target at a time from a trusted terminal. Each command below
   makes a **public change** and checks its manifest first. Run only the
   commands you intend to publish. If interrupted, check the registry before
   retrying. Skip targets already published. Indexing can take several minutes
   after an upload succeeds. An unknown status means the check failed.

   ```powershell
   python scripts/release publish nuget
   python scripts/release publish python
   python scripts/release publish npm --web-login
   yak login
   python scripts/release publish yak
   python scripts/release publish site
   python scripts/release status
   ```

### Reuse PyPI and NuGet keys on this PC

Run these commands once in a trusted checkout. Enter each key at the hidden
prompt. Saving a key does not publish a package.

```powershell
python scripts/release save-key python
python scripts/release save-key nuget
python scripts/release key-status
```

Use a [PyPI token](https://pypi.org/manage/account/token/) scoped to `slopifc`
and a [NuGet key](https://www.nuget.org/account/apikeys) restricted to new
versions of `SlopIfc` after the first upload. Windows Credential Manager
stores these generic credentials for [your account on this PC](https://learn.microsoft.com/en-us/windows/win32/api/wincred/ns-wincred-credentialw).
Software running as your Windows user can read them. Review release code
before running it. Keep keys out of Git and shell arguments.

The normal `publish python` and `publish nuget` commands use the saved keys
after checking the release files. If no key is saved, the interactive prompt
uses the key once. A private pipe with `--token-stdin` overrides the saved
value for one upload. npm continues to use browser sign-in.

Repeat `save-key` to replace an expired key. To remove a local copy, use
`python scripts/release forget-key python` or
`python scripts/release forget-key nuget`. Revoke old keys separately on
the registry's website.

### First NuGet package

1. Sign in at [nuget.org](https://www.nuget.org/) with the intended publisher
   account. Verify your email and choose the individual or organisation that
   should own the package.
2. Open [API Keys](https://www.nuget.org/account/apikeys) and choose **Create**.
   Use a short expiry, **Push new packages and package versions** and the
   exact glob pattern `SlopIfc`. Leave unlisting disabled. For subsequent
   releases a key restricted to new versions of `SlopIfc` is sufficient.
3. Copy the key once. Run `python scripts/release publish nuget` and paste
   it into the hidden prompt. The uploader uses the
   [NuGet publish endpoint](https://learn.microsoft.com/en-us/nuget/api/package-publish-resource)
   directly, keeping the key out of command arguments.
4. Wait for validation and indexing, then check the version and owner on
   [the package page](https://www.nuget.org/packages/SlopIfc).
   Alternatively, sign in and [upload the verified .nupkg](https://www.nuget.org/packages/manage/upload)
   through the web form. Use one upload method per version.
5. To test the published package in a .NET 8 project, run
   `dotnet add package SlopIfc --version 0.3.0` with the published version.
   [Validation and indexing](https://learn.microsoft.com/en-us/nuget/nuget-org/publish-a-package#package-validation-and-indexing)
   usually finish within 15 minutes. Check the publisher account for a
   validation error before retrying a delayed upload.

For Python, create a [PyPI project token](https://pypi.org/manage/account/token/)
scoped to `slopifc`. For npm, run the command above in an interactive terminal.
Press Enter to open npm's sign-in page. The script uses a temporary npm
configuration outside the checkout and removes it when the command exits.
Watch the terminal for a separate upload approval. If npm asks for
[two-factor authentication](https://docs.npmjs.com/requiring-2fa-for-package-publishing-and-settings-modification/),
press Enter to open its verification page and approve the package and version.
Alternatively, omit `--web-login` for a hidden prompt for a short-lived granular
write token limited to `@aectooling/slopifc-wasm`.
After publishing, `status` compares the public npm and PyPI hashes with
the locally verified archives. It checks version listings for NuGet and Yak.
Use [Yak login](https://developer.rhino3d.com/en/guides/yak/pushing-a-package-to-the-server/)
with the account that owns the existing package. Never paste tokens into chat,
source code, shell arguments or GitHub issues.

### Update the Cloudflare demo independently

```powershell
python scripts/release build site
# If Wrangler needs authentication, run this once
.work/cf/node_modules/.bin/wrangler.cmd login
python scripts/release publish site
```

The build checks the three app paths and runs a Wrangler dry run. Publishing
updates the existing `slopifcdemo` Worker. Check the [version](https://slopifcdemo.aecdoc.com/version.json),
[viewer](https://slopifcdemo.aecdoc.com/viewer/), [converter](https://slopifcdemo.aecdoc.com/converter/)
and [benchmark](https://slopifcdemo.aecdoc.com/bench/). The version file records
the Git base commit and whether the checkout had local changes.

## Local pre-commit checks

Run this once in a trusted clone. Git does not enable repository hooks on clone.

```sh
git config --local core.hooksPath .githooks
git hook run pre-commit
```

Git runs the hook on commit. It checks the staged diff with Gitleaks and
`git diff --check`, checks package versions and runs offline release tests.
Staged paths select additional tests. Builds and tests use files in the
working tree, so review unstaged edits before committing.

- Core changes run schema checks, Zig and CLI tests, and binding checks.
- Python changes rebuild the native library and run pytest against source.
- WASM and demo app changes run the frozen Bun install, typecheck and tests.
- .NET and Grasshopper changes rebuild the host runtime and plugin and run
  managed tests. Windows also runs the example checks if Rhino is installed.

Use Python with pytest and NumPy. The hook prefers the release environment
under `.work/wheel-env` when present. Install Bun, Node and the relevant SDKs
for the packages you change. The first dependency install may use the network.
The hook never uploads packages or deploys the demo. Run the release build
separately to test archives and cross-compile the other platforms.

## Reproduce locally

From the repository root use Zig 0.17.1, Python 3.11+ in a fresh virtual
environment, .NET 8 SDK, Node 22.23.5 with npm 12.0.1, Bun 1.3.14 and the
[Yak CLI](https://developer.rhino3d.com/en/guides/yak/yak-cli-reference/).
Commands below use Bash, including Git Bash on Windows.

### 1. Check the source and version

```sh
python scripts/check-release-version
python scripts/check-generated-schemas
zig build test native-test cli-process-test --summary all
```

Python, npm, NuGet and the native library share a version. For a new version
use `python scripts/bump-version X.Y.Z` and review the changes. Grasshopper
has its own beta version in `yak/manifest.yml` and `SlopIfc.Grasshopper.csproj`.

### 2. Build the Python wheel for this machine

Use an empty `out/python` directory. The smoke test installs the sole wheel
into the active environment. Build directly from this checkout so Hatch can
compile the Zig sources and include both C headers.

```sh
python -m pip install build pytest
python -m build --wheel packages/python --outdir out/python
python scripts/check-wheel-contents out/python
python scripts/check-python-abi-symbols out/python
python scripts/install-and-smoke-wheel out/python
wheels=(out/python/*.whl)
SLOPIFC_TEST_MODE=wheel SLOPIFC_TEST_WHEEL="${wheels[0]}" python -I -m pytest -o pythonpath= packages/python/tests
```

Install `trimesh ifcopenshell ifctester` in the virtual environment for the
optional geometry and IDS comparisons.

### 3. Build and exercise the npm archive

```sh
mkdir -p out/npm
(
  cd packages/wasm
  python -m pip install lxml ezdxf
  export BCF_XSD_PYTHON="$(python -c 'import sys; print(sys.executable)')"
  export PLAN_DXF_PYTHON="$BCF_XSD_PYTHON"
  bun install --frozen-lockfile
  bun run typecheck
  bun run test
  npm pack --ignore-scripts --pack-destination ../../out/npm
  node scripts/check-pack-contents.mjs --tarball ../../out/npm/*.tgz
  node scripts/check-consumers.mjs --tarball ../../out/npm/*.tgz
)
```

The test command builds a clean `dist` tree. Packing with lifecycle scripts
disabled here keeps the exact build that passed tests. A standalone `npm pack`
runs the build automatically.

### 4. Build NuGet and Grasshopper

```sh
python scripts/build-dotnet-package --check-consumer
python scripts/release-yak --platform any --skip-native
```

The first command stages all five runtimes and writes `out/dotnet/packages`.
The second reuses those assets and writes `out/grasshopper/yak`. For Windows
only, run `python scripts/release-yak --platform win` on Windows. To verify
the cross-platform archive in a licensed Windows Rhino installation, run

```sh
dotnet run --project packages/dotnet/SlopIfc.Grasshopper.Tests -c Release -- --package out/grasshopper/yak/*-any.yak
```

## Public repository safeguards

Review the checkout, including changes to scripts and dependencies, before
running a release from a machine with registry or Cloudflare access. Local
manifests check for file changes after verification. Anyone able to modify the
checkout could also replace the manifests.

Keep credentials outside the checkout. Treat logs and artifacts as public.
Run `gitleaks git --redact=100 --log-opts="--all -m" .` to scan history.
If a credential appears in history, revoke or rotate it with its issuer.

Publishing to PyPI, npm, NuGet or Yak is a separate operation. Keep any
future publishing credentials isolated from pull requests and build scripts.
