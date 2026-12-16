#!/usr/bin/env pwsh
#Requires -Version 7.0

<#
.SYNOPSIS
    Plan a CI run: map changed paths to the areas that gate the workflow's
    jobs, and decide on how many platforms those jobs run.

.DESCRIPTION
    One rule governs every entry in $Rules below: a job runs if and only if the
    diff could change that job's verdict. A rule therefore asks what KIND of
    input a file is (Rust source, manifest, lockfile, YAML, TOML, disc bytes,
    icon, prose) before it asks which directory holds it — classifying by
    directory alone treats a README beside a source file as if it were source.

    Every rule carries a Why: the mechanism by which the file reaches the jobs
    its areas gate. A rule whose Why cannot be stated as a mechanism does not
    belong here.

    Areas and the jobs they gate:

      core       build + test, lint, coverage, mutants, install + scan, musl scan
      gui        the gui workflow's build + test and checks jobs, and its mutation job
      gui-full   the gui workflow's drive, packaging and mosaic jobs
      wasm       the wasm reusable workflow and its mutation job
      fuzz       corpus replay
      deps       cargo deny, cargo vet, and all three workspaces' msrv jobs
      yaml       action-validator + ryl
      workflows  zizmor
      canary     build + test on one leg per shell family
      dist       dist generate --check
      pkg        .deb/.rpm build + install
      toml       taplo
      links      lychee
      typos      typos
      release-tools  the release-tools workflow: komac's winget prepare and the
                 other release-only tools, run at their pins without secrets

    gui-full always rides with gui: it marks the diffs whose verdict the gui
    workflow's drive and packaging jobs could change — a gui-path, toolchain
    or pin change — while a bdinfo-rs-core edit reaching gui through the
    path-dependency edge fires gui alone, which runs the gui build + test and
    checks jobs only.

    A rule with an empty Areas list is a deliberate declaration that no job
    this classifier gates reads the file. -SelfTest requires every tracked path
    to match at least one Structural rule, so a file added without a rule fails
    the gate rather than silently gating nothing.

    TIERS. The area decides which jobs run; the tier decides on how many
    platforms the multi-platform ones run. Every job whose area fired runs in
    both tiers. Each run gets one tier, emitted as `tier=`:

      pr    the x64 legs: build + test, install + scan and the gui drive on
            ubuntu-latest and windows-2025, the FROM-scratch scan of the
            x86_64 binary, and the gui packaging smoke on Linux and Windows.
      all   every leg on every platform, plus the link check, which runs
            only in this tier.

    A pull request gets all when it changes a build input ($BuildInputs: a
    lockfile, a manifest, the toolchain, a cargo config or a pin), and pr
    otherwise. A build input is what can break one platform without touching
    a line of source, and every release changes one, since its version bump
    edits a Cargo.toml: so every release commit has passed on every platform
    before it merges. -All — the sweep, the ci-full label and the caller's
    fail-safes — and a call without -Event (the local gate) get all.

    A push to master whose tree -TreeVerified matches a green pull_request
    run has already passed that run, so it emits should_run=false and the
    workflow ends after its plan — unless it changes a build input. Those
    files are also the build-cache keys, and caches save on master only, so
    such a push runs tier pr once to save the keys pull requests restore. A
    push with no verified tree runs tier all.

    The multi-platform matrices take their legs from the `*-os=` and
    `isolation-targets=` lines, which already apply the area and the tier, so
    an empty list is the one test those jobs need.

.PARAMETER Path
    Paths to classify, relative to the repository root, forward-slash
    separated. Read from standard input when omitted.

.PARAMETER All
    Emit every area, in tier all. The caller passes it for the sweep, for the
    ci-full label, and as its fail-safe for a diff it could not compute.

.PARAMETER Event
    The event of the run being planned: pull_request or push. Omit it to plan
    tier all, as the local gate does.

.PARAMETER TreeVerified
    With -Event push: the pushed commit's tree equals the head tree of a
    successful pull_request run. The caller looks that up through the API.

.PARAMETER SelfTest
    Assert the golden cases in $GoldenCases and $PlanCases and that every
    tracked path matches a Structural rule, then exit. Classifies nothing.

.EXAMPLE
    git diff --name-only HEAD^1 HEAD | ./.github/scripts/classify-diff.ps1

.EXAMPLE
    $changed | ./.github/scripts/classify-diff.ps1 -Event push -TreeVerified
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline)]
    [string[]] $Path,

    [switch] $All,

    [ValidateSet('', 'pull_request', 'push')]
    [string] $Event = '',

    [switch] $TreeVerified,

    [switch] $SelfTest
)

begin {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $script:Inputs = [System.Collections.Generic.List[string]]::new()

    # Every area this script can emit. The workflow reads each as a job output,
    # so adding one here without adding the matching `if:` gates nothing.
    $script:AllAreas = @(
        'core', 'gui', 'gui-full', 'wasm', 'fuzz', 'deps', 'yaml', 'workflows',
        'canary', 'dist', 'pkg', 'toml', 'links', 'typos', 'release-tools'
    )

    # The four crates that link bdinfo-rs-core by path (bdinfo-rs, the two
    # sibling workspaces, and the fuzz targets) rebuild when its sources change.
    # bdinfo-rs itself is a leaf: nothing depends on the CLI crate, so its
    # sources reach `core` alone.
    $script:CoreDependents = @('core', 'gui', 'wasm', 'fuzz')

    # The areas whose jobs install a tool or toolchain named in .github/pins.env,
    # and so change their verdict when a pin — or the machinery that reads one —
    # changes: the nightly reaches core, gui, wasm and the corpus replay; cargo-vet
    # reaches deps; the two Linux packagers (CARGO_DEB, CARGO_GENERATE_RPM) reach
    # pkg, and they and APPIMAGETOOL reach the gui packaging smoke that gui-full
    # gates; ryl reaches the YAML lint and taplo the TOML lint. The remaining
    # pins (npm, wrangler, komac, cloudsmith-cli, and NODE beside wasm) reach
    # the release-tools rehearsal, which installs each one at its pin.
    $script:PinConsumers = @('core', 'gui', 'gui-full', 'wasm', 'fuzz', 'deps', 'pkg', 'yaml', 'toml', 'release-tools')

    # The build inputs: the files that change what gets compiled on every
    # platform without a line of source changing — dependencies, manifests
    # (every version bump, so every release), the toolchain, the cargo
    # configs and the tool pins. A pull request touching one runs tier all.
    # They are also exactly the build and tool cache keys: Swatinem/rust-cache
    # folds every Cargo.lock and Cargo.toml, the rust-toolchain files and every
    # .cargo/config.toml into its key, and the compiled-tool caches key on
    # their pin in .github/pins.env. Every cache step saves on master only, so
    # a verified push that changes one runs tier pr: skipping it would leave
    # the new keys unsaved, and every pull request would build cold until the
    # next sweep.
    $script:BuildInputs = @(
        'Cargo.lock', '*/Cargo.lock', 'Cargo.toml', '*/Cargo.toml',
        'rust-toolchain.toml', '.cargo/config.toml', '*/.cargo/config.toml',
        '.github/pins.env'
    )

    # Leg lists for the multi-platform matrices. Tier pr keeps the x64 legs
    # (PrRunners, one per shell family, and the x86_64 binary); tier all runs
    # every leg. Of the defects CI caught between 2026-08-16 and 2026-11-18,
    # none was specific to one platform; the other legs run for build-input
    # changes, the sweep and the ci-full label.
    # ShippedRunners is one native runner per target dist-workspace.toml
    # releases; keep the two in step. DriveRunners are the five runners with a
    # real window stack — macos-15-intel's hosted VMs expose no Metal — in the
    # column order gui-drive-mosaic.ps1 draws. PackageRunners are one runner
    # per OS family, the legs gui.yml's package job knows. IsolationTargets
    # are the two static-musl targets core.yml's isolation job scans.
    $script:ShippedRunners = @('ubuntu-latest', 'ubuntu-24.04-arm', 'windows-2025', 'windows-11-arm', 'macos-15-intel', 'macos-15')
    $script:PrRunners = @('ubuntu-latest', 'windows-2025')
    $script:DriveRunners = @('ubuntu-latest', 'ubuntu-24.04-arm', 'windows-2025', 'windows-11-arm', 'macos-15')
    $script:PackageRunners = @('ubuntu-latest', 'windows-2025', 'macos-15')
    $script:IsolationTargets = @('x86_64-unknown-linux-musl', 'aarch64-unknown-linux-musl')
    $script:PrIsolationTargets = @('x86_64-unknown-linux-musl')

    function Test-Match {
        param([string] $File, [string[]] $Patterns)

        foreach ($p in $Patterns) {
            if ($File -like $p) { return $true }
        }
        return $false
    }

    # Prose carries no build input: no source file includes a Markdown file,
    # rustdoc does not read one, and `cargo package` requires only that the
    # readme named in a manifest exists. Prose under a crate directory is
    # therefore prose, not that crate's source.
    function Test-Prose {
        param([string] $File)

        return (Test-Match $File @('*.md', 'LICENSE', '*/LICENSE', 'NOTICE'))
    }

    # Opaque bytes: no URL for lychee to resolve and no word for typos to spell.
    # Mirrors the `binary` attributes in .gitattributes.
    function Test-Binary {
        param([string] $File)

        return (Test-Match $File @(
                '*.iso', '*.m2ts', '*.clpi', '*.mpls', '*.bdmv',
                '*.png', '*.ico', '*.icns', '*.jpg', '*.jpeg', '*.gif', '*.webp',
                '*.exe', '*.pdb',
                'fuzz/corpus/*'
            ))
    }

    # ------------------------------------------------------------------ rules
    # Ordered only for readability; every matching rule contributes its areas.
    # Structural = $false marks the two whole-tree scanners, whose own configs
    # decide what they read — they can match any file and so cannot serve as
    # evidence that a path was deliberately classified.
    $script:Rules = @(
        @{
            Name       = 'core and CLI sources'
            Areas      = $script:CoreDependents
            Structural = $true
            Why        = 'bdinfo-rs-core is a path dependency of bdinfo-rs, both sibling workspaces and the fuzz targets, so its sources rebuild all four.'
            Match      = { param($f) (Test-Match $f @('crates/bdinfo-rs-core/*')) -and -not (Test-Prose $f) }
        },
        @{
            Name       = 'CLI sources and fixtures'
            Areas      = @('core')
            Structural = $true
            Why        = 'The bdinfo-rs binary crate is a leaf. Its sources, the committed disc fixtures and the golden reports feed build + test, coverage and the install + scan jobs; no other crate links it.'
            Match      = { param($f) (Test-Match $f @('crates/bdinfo-rs/*')) -and -not (Test-Prose $f) }
        },
        @{
            Name       = 'debian packaging inputs'
            Areas      = @('pkg')
            Structural = $true
            Why        = 'build-linux-packages.sh reads this tree to assemble the .deb.'
            Match      = { param($f) Test-Match $f @('crates/bdinfo-rs/debian/*') }
        },
        @{
            Name       = 'gui crate'
            Areas      = @('gui', 'gui-full')
            Structural = $true
            Why        = 'Sources, the generated icon set the packaging step consumes, and the crate manifest all feed the gui workflow — including the drive, packaging and mosaic jobs that gui-full gates.'
            Match      = { param($f) (Test-Match $f @('crates/bdinfo-rs-gui/*')) -and -not (Test-Prose $f) }
        },
        @{
            Name       = 'wasm crate'
            Areas      = @('wasm')
            Structural = $true
            Why        = 'Sources, the web assets and the parity golden all feed the wasm workflow.'
            Match      = { param($f) (Test-Match $f @('crates/bdinfo-rs-wasm/*')) -and -not (Test-Prose $f) }
        },
        @{
            Name       = 'fuzz workspace'
            Areas      = @('fuzz')
            Structural = $true
            Why        = 'Targets, the seed corpus and fuzz/Cargo.lock are exactly what the replay job builds and feeds.'
            Match      = { param($f) (Test-Match $f @('fuzz/*')) -and -not (Test-Prose $f) }
        },
        @{
            Name       = 'root workspace manifest'
            Areas      = $script:CoreDependents + @('deps', 'dist', 'toml')
            Structural = $true
            Why        = 'bdinfo-rs-core inherits version, edition, rust-version, license and authors from [workspace.package], so the manifest reaches every crate that links it; dist derives the release workflow from it.'
            Match      = { param($f) $f -eq 'Cargo.toml' }
        },
        @{
            Name       = 'root lockfile'
            Areas      = @('core', 'deps', 'pkg')
            Structural = $true
            Why        = 'Resolves the root workspace only: crates/bdinfo-rs-gui, crates/bdinfo-rs-wasm and fuzz each carry their own Cargo.lock and never read this one.'
            Match      = { param($f) $f -eq 'Cargo.lock' }
        },
        @{
            Name       = 'toolchain and formatting configuration'
            Areas      = $script:CoreDependents + @('gui-full', 'toml')
            Structural = $true
            Why        = 'rust-toolchain.toml pins the compiler for every workspace in the tree; rustfmt reads the nearest rustfmt.toml walking up from each file, so the root file governs the sibling crates too. gui-full because a toolchain change changes the binary the gui drive and packaging jobs build.'
            Match      = { param($f) Test-Match $f @('rust-toolchain.toml', 'rustfmt.toml') }
        },
        @{
            Name       = 'root clippy configuration'
            Areas      = $script:CoreDependents + @('gui-full', 'toml')
            Structural = $true
            Why        = 'crates/bdinfo-rs-gui carries its own clippy.toml but crates/bdinfo-rs-wasm does not; rather than depend on clippy resolving a configuration across workspace roots, this fires every lint that could read it. gui-full for the same conservative reach: a toolchain-rule file fires the whole gui stack.'
            Match      = { param($f) $f -eq 'clippy.toml' }
        },
        @{
            Name       = 'cargo configuration'
            Areas      = $script:CoreDependents + @('gui-full', 'toml')
            Structural = $true
            Why        = 'Cargo merges configuration from every ancestor directory of the invocation, so the root aliases and build settings apply inside the sibling workspaces as well — including the builds the gui drive and packaging jobs run, hence gui-full.'
            Match      = { param($f) $f -eq '.cargo/config.toml' }
        },
        @{
            Name       = 'root mutation and test-runner configuration'
            Areas      = @('core', 'toml')
            Structural = $true
            Why        = 'cargo-mutants and nextest each read the configuration under the workspace root they are invoked in; the sibling workspaces carry their own .cargo/mutants.toml and neither reads these.'
            Match      = { param($f) Test-Match $f @('.cargo/mutants.toml', '.config/nextest.toml') }
        },
        @{
            Name       = 'spell-check configuration'
            Areas      = @('typos', 'toml')
            Structural = $true
            Why        = 'The allow-list and exclusions decide the typos verdict and nothing else.'
            Match      = { param($f) $f -eq 'typos.toml' }
        },
        @{
            Name       = 'dependency ban policy'
            Areas      = @('deps', 'toml')
            Structural = $true
            Why        = 'The cargo-deny policy for bans, licences and sources.'
            Match      = { param($f) Test-Match $f @('deny.toml', 'crates/*/deny.toml') }
        },
        @{
            Name       = 'vet audit store'
            Areas      = @('deps')
            Structural = $true
            Why        = 'The cargo-vet audits, imports and configuration. Written by cargo-vet and excluded from taplo, so a change here reaches no formatter.'
            Match      = { param($f) Test-Match $f @('supply-chain/*') }
        },
        @{
            Name       = 'release layout'
            Areas      = @('dist', 'pkg', 'toml')
            Structural = $true
            Why        = 'dist generate --check regenerates the release workflow from dist-workspace.toml, and the Linux package build reads its target list.'
            Match      = { param($f) $f -eq 'dist-workspace.toml' }
        },
        @{
            Name       = 'orchestrator workflow'
            Areas      = @('yaml', 'workflows', 'canary')
            Structural = $true
            Why        = 'Editing the file that routes every gate job must exercise that routing end to end; one build and test leg per shell family runs the plan, a caller and an inner job.'
            Match      = { param($f) $f -eq '.github/workflows/ci.yml' }
        },
        @{
            Name       = 'root-workspace reusable workflow'
            Areas      = @('yaml', 'workflows', 'core', 'deps', 'dist', 'fuzz', 'pkg')
            Structural = $true
            Why        = 'The file is the root-workspace gate: an edit to it, including a pinned action digest, changes what its build, lint, coverage, install, packaging, audit, drift-guard and corpus-replay jobs do. Each of those keeps its own area gate inside the file, so every area they consume has to fire for the edit to reach them.'
            Match      = { param($f) $f -eq '.github/workflows/core.yml' }
        },
        @{
            Name       = 'whole-tree scanner reusable workflow'
            Areas      = @('yaml', 'workflows', 'toml', 'typos', 'links')
            Structural = $true
            Why        = 'The file is the gate for the scanners that read the whole repository; see the root-workspace reusable workflow.'
            Match      = { param($f) $f -eq '.github/workflows/repo.yml' }
        },
        @{
            Name       = 'gui reusable workflow'
            Areas      = @('yaml', 'workflows', 'gui', 'gui-full')
            Structural = $true
            Why        = 'The file is the gui gate: an edit to it, including a pinned action digest, changes what those jobs do — the drive, packaging and mosaic jobs gui-full gates included.'
            Match      = { param($f) $f -eq '.github/workflows/gui.yml' }
        },
        @{
            Name       = 'wasm reusable workflow'
            Areas      = @('yaml', 'workflows', 'wasm')
            Structural = $true
            Why        = 'The file is the wasm gate; see the gui reusable workflow.'
            Match      = { param($f) $f -eq '.github/workflows/wasm.yml' }
        },
        @{
            Name       = 'generated release workflow'
            Areas      = @('yaml', 'workflows', 'dist')
            Structural = $true
            Why        = 'cargo-dist generates this file; an edit that dist would not regenerate byte-for-byte fails dist generate --check.'
            Match      = { param($f) $f -eq '.github/workflows/v-release.yml' }
        },
        @{
            Name       = 'dist build setup'
            Areas      = @('yaml', 'dist')
            Structural = $true
            Why        = 'cargo-dist splices this file into the generated release workflow.'
            Match      = { param($f) $f -eq '.github/build-setup.yml' }
        },
        @{
            Name       = 'release-tools reusable workflow'
            Areas      = @('yaml', 'workflows', 'release-tools')
            Structural = $true
            Why        = 'The file is the release-tools rehearsal; an edit to it changes what its jobs install and run.'
            Match      = { param($f) $f -eq '.github/workflows/release-tools.yml' }
        },
        @{
            Name       = 'remaining workflows'
            Areas      = @('yaml', 'workflows')
            Structural = $true
            Why        = 'zizmor audits every file under .github/workflows and action-validator schema-checks it. Workflows the orchestrator never calls are verified by their own dispatch or tag run, not by re-running an unrelated gate.'
            Match      = { param($f) Test-Match $f @('.github/workflows/*') }
        },
        @{
            Name       = 'zizmor configuration'
            Areas      = @('yaml', 'workflows')
            Structural = $true
            Why        = 'The suppression list decides the zizmor verdict.'
            Match      = { param($f) $f -eq '.github/zizmor.yml' }
        },
        @{
            Name       = 'pin manifest'
            Areas      = $script:PinConsumers
            Structural = $true
            Why        = 'The one home for every hand-maintained tool and toolchain version. A change here changes which compiler or tool those jobs install, so it has to reach all of them.'
            Match      = { param($f) $f -eq '.github/pins.env' }
        },
        @{
            Name       = 'pin composite action'
            Areas      = $script:PinConsumers + @('workflows')
            Structural = $true
            Why        = 'Every job that installs a pinned tool reads the manifest through this action, so a break in it is a break in all of them; action-validator and zizmor read the action definitions under .github/actions as well as the workflows.'
            Match      = { param($f) Test-Match $f @('.github/actions/pins/*') }
        },
        @{
            Name       = 'wasm build composite action'
            Areas      = @('wasm', 'yaml', 'workflows')
            Structural = $true
            Why        = 'The action installs the wasm32 target, the wasm-bindgen CLI and Node for the wasm gate; the npm publish and the demo deploy also use it, and neither runs on a pull request.'
            Match      = { param($f) Test-Match $f @('.github/actions/wasm-build/*') }
        },
        @{
            Name       = 'shared script helpers'
            Areas      = $script:PinConsumers
            Structural = $true
            Why        = 'Get-Pins here is the manifest''s only parser, called by the pins action on behalf of every job that installs a pinned tool. Its other functions are shared by the publishing scripts, which the release-tools rehearsal runs (publish-gui-winget.ps1 dot-sources this file).'
            Match      = { param($f) $f -eq '.github/scripts/_common.ps1' }
        },
        @{
            Name       = 'mutation composite action'
            Areas      = @('core', 'gui', 'wasm', 'yaml', 'workflows')
            Structural = $true
            Why        = 'The mutate-crate composite is the body of the three advisory PR-diff mutation jobs, which the core, gui and wasm areas gate; action-validator and zizmor read the action definitions under .github/actions as well as the workflows.'
            Match      = { param($f) Test-Match $f @('.github/actions/mutate-crate/*') }
        },
        @{
            Name       = 'msrv composite action'
            Areas      = @('core', 'gui', 'wasm', 'yaml', 'workflows')
            Structural = $true
            Why        = 'The msrv-check composite is the body of all three workspaces'' MSRV jobs, so a break in it is a break in each of them; action-validator and zizmor read the action definitions under .github/actions as well as the workflows.'
            Match      = { param($f) Test-Match $f @('.github/actions/msrv-check/*') }
        },
        @{
            Name       = 'fuzz toolchain composite action'
            Areas      = @('fuzz', 'yaml', 'workflows')
            Structural = $true
            Why        = 'The fuzz-toolchain composite installs the nightly, target and cargo-fuzz for core.yml''s corpus replay gate — the only pull-request job it reaches, and the fuzz area is what runs it — and for fuzz.yml''s deep pass, which runs on its own schedule.'
            Match      = { param($f) Test-Match $f @('.github/actions/fuzz-toolchain/*') }
        },
        @{
            Name       = 'crate lint composite action'
            Areas      = @('gui', 'wasm', 'yaml', 'workflows')
            Structural = $true
            Why        = 'The lint-crate composite runs the rustfmt/typos/machete/shear quartet for the two sibling crates'' gates. The root workspace runs those tools through its own steps and is unaffected.'
            Match      = { param($f) Test-Match $f @('.github/actions/lint-crate/*') }
        },
        @{
            Name       = 'gui packaging composite action'
            Areas      = @('gui', 'gui-full', 'yaml', 'workflows')
            Structural = $true
            Why        = 'The gui-package composite is the body of gui.yml''s packaging smoke — a gui-full job, so the area that runs it must fire — and the only pull-request job that runs it; the gui-release.yml lane shares it but runs on a tag or a dispatch. action-validator and zizmor read the action definitions under .github/actions as well as the workflows.'
            Match      = { param($f) Test-Match $f @('.github/actions/gui-package/*') }
        },
        @{
            Name       = 'source rule script'
            Areas      = @('core')
            Structural = $true
            Why        = 'The lint job runs it over the root workspace sources.'
            Match      = { param($f) $f -eq '.github/scripts/source-rules.ps1' }
        },
        @{
            Name       = 'gui gate scripts'
            Areas      = @('gui', 'gui-full')
            Structural = $true
            Why        = 'The gui workflow runs these directly, and _gui-walk.ps1 is the click-target table its injected drive legs dot-source; the drive and mosaic scripts belong to the jobs gui-full gates. The publishing helpers are named publish-gui-* so that this pattern cannot reach them.'
            Match      = { param($f) (Test-Match $f @('.github/scripts/gui-*.ps1', '.github/scripts/_gui-walk.ps1')) }
        },
        @{
            Name       = 'wasm gate script'
            Areas      = @('wasm')
            Structural = $true
            Why        = 'The wasm workflow runs it directly, twice: the LICENSE/NOTICE parity check and the unsafe-token tripwire.'
            Match      = { param($f) (Test-Match $f @('.github/scripts/wasm-*.ps1')) }
        },
        @{
            Name       = 'coverage floor script'
            Areas      = @('gui', 'wasm')
            Structural = $true
            Why        = 'Both sibling-crate workflows hand it their llvm-cov export, so it decides both coverage verdicts. The root workspace enforces its floors through cargo-llvm-cov''s own --fail-under flags and never reads this script.'
            Match      = { param($f) $f -eq '.github/scripts/cov-floor.ps1' }
        },
        @{
            Name       = 'linux package script'
            Areas      = @('pkg')
            Structural = $true
            Why        = 'The .deb/.rpm job runs it.'
            Match      = { param($f) $f -eq '.github/build-linux-packages.sh' }
        },
        @{
            Name       = 'checkout byte fidelity'
            Areas      = $script:CoreDependents
            Structural = $true
            Why        = 'The attributes decide the bytes every job checks out: eol=lf keeps rustfmt --check green, `binary` keeps the fuzz corpus and disc fixtures from line-ending rewriting, and -text preserves the CRLF the golden reports are compared against.'
            Match      = { param($f) $f -eq '.gitattributes' }
        },
        @{
            Name       = 'link-check exclusions'
            Areas      = @('links')
            Structural = $true
            Why        = 'The ignore list decides the lychee verdict.'
            Match      = { param($f) $f -eq '.lycheeignore' }
        },
        @{
            Name       = 'remaining YAML'
            Areas      = @('yaml')
            Structural = $true
            Why        = 'ryl lints every tracked YAML file in the repository, not only the workflows.'
            Match      = { param($f) Test-Match $f @('*.yml', '*.yaml') }
        },
        @{
            Name       = 'remaining TOML'
            Areas      = @('toml')
            Structural = $true
            Why        = 'taplo formats and lints every *.toml outside the trees its own exclude list names.'
            Match      = {
                param($f)
                if (-not (Test-Match $f @('*.toml'))) { return $false }
                return -not (Test-Match $f @('supply-chain/*', 'target/*', 'scratch/*'))
            }
        },
        @{
            Name       = 'crate manifests'
            Areas      = @('deps')
            Structural = $true
            Why        = 'cargo-deny resolves bans, licences and sources from the manifests.'
            Match      = { param($f) Test-Match $f @('*/Cargo.toml') }
        },
        @{
            Name       = 'prose'
            Areas      = @()
            Structural = $true
            Why        = 'Reaches lychee and typos through the whole-tree rules below and no other job: nothing includes, compiles or parses it.'
            Match      = { param($f) Test-Prose $f }
        },
        @{
            Name       = 'publishing helpers'
            Areas      = @('release-tools')
            Structural = $true
            Why        = 'The tag and dispatch publishing lanes run these; the release-tools rehearsal runs publish-gui-winget.ps1 in its prepare mode and installs the tools the others call at the same pins. cloudsmith-push.ps1 is the package push both the CLI and the GUI lane call, so it is named here as well as the publish-* legs. The lanes'' own dry runs verify the parts the rehearsal does not run.'
            Match      = { param($f) Test-Match $f @('.github/scripts/publish-*.ps1', '.github/scripts/cloudsmith-push.ps1') }
        },
        @{
            Name       = 'banned-word and classifier scripts'
            Areas      = @()
            Structural = $true
            Why        = 'Both run unconditionally on every pull request — the banned-word check from a workflow this classifier does not gate, and this script from the job that calls it — so neither needs an area to be verified.'
            Match      = { param($f) Test-Match $f @('.github/scripts/check-banned-words.ps1', '.github/scripts/classify-diff.ps1') }
        },
        @{
            Name       = 'reusable-workflow permission checker'
            Areas      = @('yaml', 'workflows')
            Structural = $true
            Why        = 'The lint YAML job runs it beside action-validator, over the same .github/workflows tree.'
            Match      = { param($f) $f -eq '.github/scripts/check-workflow-permissions.ps1' }
        },
        @{
            Name       = 'trusted-publishing trigger checker'
            Areas      = @('yaml', 'workflows')
            Structural = $true
            Why        = 'The lint YAML job runs it beside the permission checker, over the same .github/workflows tree.'
            Match      = { param($f) $f -eq '.github/scripts/check-trusted-publishing-triggers.ps1' }
        },
        @{
            Name       = 'rolling-issue lookup'
            Areas      = @('yaml', 'workflows')
            Structural = $true
            Why        = 'The lint YAML job runs its self-test beside the permission checker. The workflows that dot-source it file issues only from scheduled, tag and master push runs, which no pull request reaches.'
            Match      = { param($f) $f -eq '.github/scripts/find-open-issue.ps1' }
        },
        @{
            Name       = 'release green check'
            Areas      = @('yaml', 'workflows')
            Structural = $true
            Why        = 'The lint YAML job runs its self-test beside the permission checker. guard-ancestor.yml runs the check itself only on release tags and publish dispatches, which no pull request reaches.'
            Match      = { param($f) $f -eq '.github/scripts/check-release-green.ps1' }
        },
        @{
            Name       = 'packaging templates'
            Areas      = @()
            Structural = $true
            Why        = 'Rendered by the tag and dispatch publishing lanes only; no pull-request job reads them.'
            Match      = { param($f) Test-Match $f @('packaging/*') }
        },
        @{
            Name       = 'container build'
            Areas      = @()
            Structural = $true
            Why        = 'The image workflow runs on workflow_run after a completed Release and on dispatch, never on a pull request.'
            Match      = { param($f) Test-Match $f @('Dockerfile', '.dockerignore') }
        },
        @{
            Name       = 'repository metadata'
            Areas      = @()
            Structural = $true
            Why        = 'Read by git, editors, the citation widget and the commit-message linter — none of which is a job this classifier gates.'
            Match      = { param($f) Test-Match $f @('.gitignore', '*/.gitignore', '.editorconfig', '.convco', 'CITATION.cff') }
        },

        # --- whole-tree scanners -------------------------------------------
        # Both read the working tree rather than a declared file set, so their
        # exclusions are mirrored from the tools' own configuration.
        @{
            Name       = 'link surface'
            Areas      = @('links')
            Structural = $false
            Why        = 'lychee walks the whole tree, so any file it can read as text can carry a URL that changes its verdict.'
            Match      = {
                param($f)
                if (Test-Binary $f) { return $false }
                return -not (Test-Match $f @(
                        'Cargo.lock',
                        'fuzz/corpus/*',
                        'crates/bdinfo-rs/tests/fixtures/golden/*',
                        'crates/bdinfo-rs-wasm/tests/golden_report.txt'
                    ))
            }
        },
        @{
            Name       = 'spell-check surface'
            Areas      = @('typos')
            Structural = $false
            Why        = 'typos walks the whole tree; the exclusions mirror files.extend-exclude in typos.toml.'
            Match      = {
                param($f)
                if (Test-Binary $f) { return $false }
                return -not (Test-Match $f @(
                        'target/*', 'fuzz/target/*', 'fuzz/corpus/*',
                        'crates/bdinfo-rs/tests/fixtures/*',
                        'crates/bdinfo-rs-wasm/tests/golden_report.txt',
                        'crates/bdinfo-rs-core/src/language_codes.rs',
                        'supply-chain/*', 'Cargo.lock', '*.exe'
                    ))
            }
        }
    )

    # One matrix's legs for a tier, as the JSON array the workflow hands to
    # fromJson: the pr tier keeps the runners in -PrLegs, every other tier all
    # of them, in -Runners order.
    function Get-Legs {
        param([string[]] $Runners, [string] $Tier, [string[]] $PrLegs = @())

        $legs = if ($Tier -eq 'pr') { @($Runners | Where-Object { $_ -in $PrLegs }) } else { @($Runners) }
        return ConvertTo-Json -InputObject @($legs) -Compress
    }

    # The whole plan for one run, as ordered output lines: one per area, then
    # the matrices' leg lists, the tier and should_run. The self-test calls
    # this directly; the end block prints it.
    function Get-Plan {
        param([string[]] $Paths = @(), [switch] $All, [string] $Event = '', [switch] $TreeVerified)

        $fired = [System.Collections.Generic.SortedSet[string]]::new()
        if ($All) {
            foreach ($a in $script:AllAreas) { [void] $fired.Add($a) }
        }
        else {
            foreach ($f in $Paths) {
                $f = $f.Trim()
                if (-not $f) { continue }
                foreach ($a in (Get-PathAreas $f).Areas) { [void] $fired.Add($a) }
            }
        }

        $buildInput = [bool] @($Paths | Where-Object { $_ -and (Test-Match $_.Trim() $script:BuildInputs) }).Count
        $tier = 'all'
        $shouldRun = $true
        if (-not $All -and $Event -eq 'pull_request' -and -not $buildInput) { $tier = 'pr' }
        elseif (-not $All -and $Event -eq 'push' -and $TreeVerified) {
            # The pull_request run already passed this tree; only a cache
            # key worth saving is left to run for.
            $tier = 'pr'
            $shouldRun = $buildInput
        }

        # build + test: one leg per released target when the root workspace
        # is in play, one leg per shell family when only the orchestrator
        # changed.
        $testOs = '[]'
        if ($fired.Contains('core')) { $testOs = Get-Legs $script:ShippedRunners $tier $script:PrRunners }
        elseif ($fired.Contains('canary')) { $testOs = Get-Legs $script:PrRunners $tier $script:PrRunners }
        $e2eOs = if ($fired.Contains('core')) { Get-Legs $script:ShippedRunners $tier $script:PrRunners } else { '[]' }
        $isolationTargets = if ($fired.Contains('core')) { Get-Legs $script:IsolationTargets $tier $script:PrIsolationTargets } else { '[]' }
        $guiTestOs = if ($fired.Contains('gui')) { Get-Legs $script:ShippedRunners $tier $script:PrRunners } else { '[]' }
        $packageOs = if ($fired.Contains('gui-full')) { Get-Legs $script:PackageRunners $tier $script:PrRunners } else { '[]' }
        $driveOs = if ($fired.Contains('gui-full')) { Get-Legs $script:DriveRunners $tier $script:PrRunners } else { '[]' }

        $lines = [System.Collections.Generic.List[string]]::new()
        foreach ($a in $script:AllAreas) {
            $lines.Add("$a=$($fired.Contains($a).ToString().ToLowerInvariant())")
        }
        # `test` is an area line: build + test is in play at all, whichever
        # tier its legs fall in.
        $lines.Add("test=$(($fired.Contains('core') -or $fired.Contains('canary')).ToString().ToLowerInvariant())")
        $lines.Add("test-os=$testOs")
        $lines.Add("e2e-os=$e2eOs")
        $lines.Add("isolation-targets=$isolationTargets")
        $lines.Add("gui-test-os=$guiTestOs")
        $lines.Add("package-os=$packageOs")
        $lines.Add("drive-os=$driveOs")
        $lines.Add("tier=$tier")
        $lines.Add("should_run=$($shouldRun.ToString().ToLowerInvariant())")
        return $lines
    }

    # -StructuralOnly answers "does ANY structural rule claim this path" and
    # stops at the first one, leaving Areas incomplete. It exists for the
    # exhaustiveness pass, which reads nothing else and runs one rule sweep per
    # tracked path — the whole index, tens of thousands of entries. Measured
    # 2026-08-15 on the full self-test: 15.2 s without it, 4.0 s with, same
    # verdict. Never use it where Areas is read.
    function Get-PathAreas {
        param([string] $File, [switch] $StructuralOnly)

        $areas = [System.Collections.Generic.SortedSet[string]]::new()
        $structural = $false

        foreach ($rule in $script:Rules) {
            if (-not (& $rule.Match $File)) { continue }
            if ($rule.Structural) {
                $structural = $true
                if ($StructuralOnly) { break }
            }
            foreach ($a in $rule.Areas) { [void] $areas.Add($a) }
        }

        return [pscustomobject]@{
            Areas      = @($areas)
            Structural = $structural
        }
    }
}

process {
    if ($Path) { $script:Inputs.AddRange([string[]] $Path) }
}

end {
    # ------------------------------------------------------------- self-test
    if ($SelfTest) {
        # Each case pins one rule's outcome. A case is the assertion that the
        # rule's Why holds, so a case that starts failing is a claim to re-check,
        # not a number to update.
        $GoldenCases = @(
            @{ Path = 'crates/bdinfo-rs/tests/fixtures/README.md'; Areas = 'links' }
            @{ Path = 'crates/bdinfo-rs-gui/README.md'; Areas = 'links typos' }
            @{ Path = 'README.md'; Areas = 'links typos' }
            @{ Path = 'crates/bdinfo-rs/tests/fixtures/BigBuckBunny/BDMV/index.bdmv'; Areas = 'core' }
            @{ Path = 'crates/bdinfo-rs/tests/fixtures/golden/folder.txt'; Areas = 'core' }
            @{ Path = 'crates/bdinfo-rs/src/main.rs'; Areas = 'core links typos' }
            @{ Path = 'crates/bdinfo-rs-core/src/bdrom/m2ts.rs'; Areas = 'core fuzz gui links typos wasm' }
            @{ Path = 'crates/bdinfo-rs-gui/packaging/icons/hicolor/32x32/apps/bdinfo-rs-gui.png'; Areas = 'gui gui-full' }
            @{ Path = 'crates/bdinfo-rs-gui/src/main.rs'; Areas = 'gui gui-full links typos' }
            @{ Path = '.cargo/config.toml'; Areas = 'core fuzz gui gui-full links toml typos wasm' }
            @{ Path = 'rust-toolchain.toml'; Areas = 'core fuzz gui gui-full links toml typos wasm' }
            @{ Path = 'clippy.toml'; Areas = 'core fuzz gui gui-full links toml typos wasm' }
            @{ Path = '.cargo/mutants.toml'; Areas = 'core links toml typos' }
            @{ Path = '.config/nextest.toml'; Areas = 'core links toml typos' }
            @{ Path = 'Cargo.lock'; Areas = 'core deps pkg' }
            @{ Path = 'Cargo.toml'; Areas = 'core deps dist fuzz gui links toml typos wasm' }
            @{ Path = '.gitattributes'; Areas = 'core fuzz gui links typos wasm' }
            @{ Path = '.lycheeignore'; Areas = 'links typos' }
            @{ Path = 'scorecard.yml'; Areas = 'links typos yaml' }
            @{ Path = '.github/dependabot.yml'; Areas = 'links typos yaml' }
            @{ Path = '.github/workflows/ci.yml'; Areas = 'canary links typos workflows yaml' }
            @{ Path = '.github/workflows/core.yml'; Areas = 'core deps dist fuzz links pkg typos workflows yaml' }
            @{ Path = '.github/workflows/repo.yml'; Areas = 'links toml typos workflows yaml' }
            @{ Path = '.github/workflows/gui.yml'; Areas = 'gui gui-full links typos workflows yaml' }
            @{ Path = '.github/workflows/sweep-mutants.yml'; Areas = 'links typos workflows yaml' }
            @{ Path = '.github/workflows/docker.yml'; Areas = 'links typos workflows yaml' }
            @{ Path = '.github/workflows/release-tools.yml'; Areas = 'links release-tools typos workflows yaml' }
            @{ Path = '.github/actions/mutate-crate/action.yml'; Areas = 'core gui links typos wasm workflows yaml' }
            @{ Path = '.github/pins.env'; Areas = 'core deps fuzz gui gui-full links pkg release-tools toml typos wasm yaml' }
            @{ Path = '.github/actions/pins/action.yml'; Areas = 'core deps fuzz gui gui-full links pkg release-tools toml typos wasm workflows yaml' }
            @{ Path = '.github/actions/wasm-build/action.yml'; Areas = 'links typos wasm workflows yaml' }
            @{ Path = '.github/actions/msrv-check/action.yml'; Areas = 'core gui links typos wasm workflows yaml' }
            @{ Path = '.github/actions/fuzz-toolchain/action.yml'; Areas = 'fuzz links typos workflows yaml' }
            @{ Path = '.github/actions/lint-crate/action.yml'; Areas = 'gui links typos wasm workflows yaml' }
            @{ Path = '.github/actions/gui-package/action.yml'; Areas = 'gui gui-full links typos workflows yaml' }
            @{ Path = '.github/scripts/gui-package-windows.ps1'; Areas = 'gui gui-full links typos' }
            @{ Path = '.github/scripts/_gui-walk.ps1'; Areas = 'gui gui-full links typos' }
            @{ Path = '.github/scripts/wasm-rules.ps1'; Areas = 'links typos wasm' }
            @{ Path = '.github/scripts/cov-floor.ps1'; Areas = 'gui links typos wasm' }
            @{ Path = '.github/scripts/publish-gui-aur.ps1'; Areas = 'links release-tools typos' }
            @{ Path = '.github/scripts/publish-gui-winget.ps1'; Areas = 'links release-tools typos' }
            @{ Path = '.github/scripts/_common.ps1'; Areas = 'core deps fuzz gui gui-full links pkg release-tools toml typos wasm yaml' }
            @{ Path = '.github/scripts/cloudsmith-push.ps1'; Areas = 'links release-tools typos' }
            @{ Path = '.github/scripts/find-open-issue.ps1'; Areas = 'links typos workflows yaml' }
            @{ Path = '.github/scripts/check-release-green.ps1'; Areas = 'links typos workflows yaml' }
            @{ Path = 'packaging/aur/PKGBUILD.template'; Areas = 'links typos' }
            @{ Path = 'Dockerfile'; Areas = 'links typos' }
            @{ Path = 'fuzz/fuzz_targets/mpls.rs'; Areas = 'fuzz links typos' }
            @{ Path = 'fuzz/corpus/mpls/seed'; Areas = 'fuzz' }
            @{ Path = 'supply-chain/audits.toml'; Areas = 'deps links' }
            @{ Path = 'deny.toml'; Areas = 'deps links toml typos' }
        )

        # Each case pins one row of the tier decision, and the leg lists and
        # should_run that follow from it; Expect names only the lines the row
        # is about. Paths reuse the files the cases above pin.
        $six = '["ubuntu-latest","ubuntu-24.04-arm","windows-2025","windows-11-arm","macos-15-intel","macos-15"]'
        $prTwo = '["ubuntu-latest","windows-2025"]'
        $five = '["ubuntu-latest","ubuntu-24.04-arm","windows-2025","windows-11-arm","macos-15"]'
        $packageAll = '["ubuntu-latest","windows-2025","macos-15"]'
        $isolationAll = '["x86_64-unknown-linux-musl","aarch64-unknown-linux-musl"]'
        $isolationPr = '["x86_64-unknown-linux-musl"]'
        $coreAndGui = @('crates/bdinfo-rs-core/src/bdrom/m2ts.rs', 'crates/bdinfo-rs-gui/src/main.rs')
        $prLegs = @{
            tier = 'pr'; should_run = 'true'; 'test-os' = $prTwo; 'e2e-os' = $prTwo; 'isolation-targets' = $isolationPr
            'gui-test-os' = $prTwo; 'package-os' = $prTwo; 'drive-os' = $prTwo
        }
        $everything = @{
            tier = 'all'; should_run = 'true'; core = 'true'; links = 'true'; 'gui-full' = 'true'; 'release-tools' = 'true'
            'test-os' = $six; 'e2e-os' = $six; 'isolation-targets' = $isolationAll
            'gui-test-os' = $six; 'package-os' = $packageAll; 'drive-os' = $five
        }
        $PlanCases = @(
            # Pull requests: the x64 legs, unless a build input changed.
            @{ Name = 'pull request of source: pr tier, the x64 leg of every matrix'; Paths = $coreAndGui; Event = 'pull_request'; Expect = $prLegs }
            @{ Name = 'pull request of the orchestrator: the canary legs'; Paths = @('.github/workflows/ci.yml'); Event = 'pull_request'; Expect = @{ tier = 'pr'; 'test-os' = $prTwo } }
            # The corpus replay and the .deb/.rpm smoke are the only jobs that
            # exercise a fuzz target or the package script: the area fires on
            # the pull request whatever the tier.
            @{ Name = 'pull request of a fuzz target: fuzz fires'; Paths = @('fuzz/fuzz_targets/mpls.rs'); Event = 'pull_request'; Expect = @{ tier = 'pr'; should_run = 'true'; fuzz = 'true' } }
            @{ Name = 'pull request of the package script: pkg fires'; Paths = @('.github/build-linux-packages.sh'); Event = 'pull_request'; Expect = @{ tier = 'pr'; should_run = 'true'; pkg = 'true' } }
            # The release-tools rehearsal is the only pull-request job that
            # runs a publishing script.
            @{ Name = 'pull request of a publishing script: release-tools fires'; Paths = @('.github/scripts/publish-gui-winget.ps1'); Event = 'pull_request'
                Expect = @{ tier = 'pr'; should_run = 'true'; 'release-tools' = 'true'; core = 'false'; 'gui-full' = 'false' }
            }
            # A release bumps the workspace version, so its pull request runs
            # every platform before it can merge.
            @{ Name = 'pull request of the workspace manifest (a release): all tier'; Paths = @('Cargo.toml', 'Cargo.lock', 'CHANGELOG.md'); Event = 'pull_request'
                Expect = @{ tier = 'all'; should_run = 'true'; core = 'true'; 'test-os' = $six; 'e2e-os' = $six; 'isolation-targets' = $isolationAll }
            }
            @{ Name = 'pull request of the gui manifest (a gui release): all tier'; Paths = @('crates/bdinfo-rs-gui/Cargo.toml'); Event = 'pull_request'
                Expect = @{ tier = 'all'; 'gui-test-os' = $six; 'package-os' = $packageAll; 'drive-os' = $five }
            }
            @{ Name = 'pull request of the root lockfile: all tier'; Paths = @('Cargo.lock'); Event = 'pull_request'
                Expect = @{ tier = 'all'; should_run = 'true'; gui = 'false'; 'test-os' = $six; 'e2e-os' = $six; 'gui-test-os' = '[]' }
            }
            @{ Name = 'pull request of a sibling lockfile: all tier'; Paths = @('crates/bdinfo-rs-gui/Cargo.lock'); Event = 'pull_request'; Expect = @{ tier = 'all' } }
            @{ Name = 'pull request of the fuzz lockfile: all tier'; Paths = @('fuzz/Cargo.lock'); Event = 'pull_request'; Expect = @{ tier = 'all' } }
            @{ Name = 'pull request of a crate manifest: all tier'; Paths = @('crates/bdinfo-rs-wasm/Cargo.toml'); Event = 'pull_request'; Expect = @{ tier = 'all' } }
            @{ Name = 'pull request of the toolchain: all tier'; Paths = @('rust-toolchain.toml'); Event = 'pull_request'; Expect = @{ tier = 'all' } }
            @{ Name = 'pull request of the root cargo config: all tier'; Paths = @('.cargo/config.toml'); Event = 'pull_request'; Expect = @{ tier = 'all' } }
            @{ Name = 'pull request of a crate cargo config: all tier'; Paths = @('crates/bdinfo-rs-gui/.cargo/config.toml'); Event = 'pull_request'; Expect = @{ tier = 'all' } }
            @{ Name = 'pull request of the pin manifest: all tier'; Paths = @('.github/pins.env'); Event = 'pull_request'
                Expect = @{ tier = 'all'; 'gui-full' = 'true'; 'release-tools' = 'true'; 'package-os' = $packageAll; 'drive-os' = $five }
            }
            @{ Name = 'pull request with the ci-full label: every area, all tier'; Paths = @(); All = $true; Event = 'pull_request'; Expect = $everything }
            @{ Name = 'sweep: every area, all tier'; Paths = @(); All = $true; Expect = $everything }
            # Pushes to master: a verified tree reruns nothing but a cache
            # key, on the x64 legs.
            @{ Name = 'verified push of source: ends after plan'; Paths = $coreAndGui; Event = 'push'; Verified = $true; Expect = @{ should_run = 'false' } }
            @{ Name = 'verified push of prose: ends after plan'; Paths = @('README.md'); Event = 'push'; Verified = $true; Expect = @{ should_run = 'false' } }
            @{ Name = 'verified push of no file: ends after plan'; Paths = @(); Event = 'push'; Verified = $true; Expect = @{ should_run = 'false' } }
            @{ Name = 'verified push of a fuzz target: ends after plan'; Paths = @('fuzz/fuzz_targets/mpls.rs'); Event = 'push'; Verified = $true; Expect = @{ should_run = 'false' } }
            @{ Name = 'verified push of the root lockfile: pr tier, to save the caches'; Paths = @('Cargo.lock'); Event = 'push'; Verified = $true
                Expect = @{ tier = 'pr'; should_run = 'true'; 'test-os' = $prTwo; 'e2e-os' = $prTwo; 'isolation-targets' = $isolationPr }
            }
            @{ Name = 'verified push of the pin manifest: pr tier, to save the caches'; Paths = @('.github/pins.env'); Event = 'push'; Verified = $true
                Expect = @{ tier = 'pr'; should_run = 'true'; 'package-os' = $prTwo; 'drive-os' = $prTwo }
            }
            @{ Name = 'unverified push: all tier, touched areas only'; Paths = @('crates/bdinfo-rs-core/src/bdrom/m2ts.rs'); Event = 'push'
                Expect = @{
                    tier = 'all'; should_run = 'true'; yaml = 'false'; 'gui-full' = 'false'; 'test-os' = $six; 'e2e-os' = $six
                    'isolation-targets' = $isolationAll; 'gui-test-os' = $six; 'package-os' = '[]'; 'drive-os' = '[]'
                }
            }
            @{ Name = 'push fail-safe: every area, all tier'; Paths = @(); All = $true; Event = 'push'; Expect = $everything }
            @{ Name = 'local gate: all tier, the full matrix'; Paths = @('crates/bdinfo-rs-core/src/bdrom/m2ts.rs')
                Expect = @{ tier = 'all'; should_run = 'true'; test = 'true'; 'test-os' = $six; 'gui-full' = 'false' }
            }
        )

        $failures = [System.Collections.Generic.List[string]]::new()

        foreach ($case in $GoldenCases) {
            $got = (Get-PathAreas $case.Path).Areas -join ' '
            if ($got -ne $case.Areas) {
                $failures.Add("  $($case.Path)`n      expected: $($case.Areas)`n      got:      $got")
            }
        }

        foreach ($case in $PlanCases) {
            $plan = @{}
            foreach ($line in (Get-Plan -Paths $case['Paths'] -All:([bool] $case['All']) -Event ([string] $case['Event']) -TreeVerified:([bool] $case['Verified']))) {
                $key, $value = $line -split '=', 2
                $plan[$key] = $value
            }
            foreach ($key in $case.Expect.Keys) {
                if ($plan[$key] -ne $case.Expect[$key]) {
                    $failures.Add("  plan: $($case.Name)`n      $key expected: $($case.Expect[$key])`n      $key got:      $($plan[$key])")
                }
            }
        }

        # Exhaustiveness. A tracked path that matches no Structural rule gates
        # nothing and would be verified only by a scheduled full run, so the
        # gate refuses it until a rule either claims it or declares, with a
        # Why, that no pull-request job reads it.
        $tracked = @(git ls-files)
        if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed' }

        $unclassified = @($tracked | Where-Object { -not (Get-PathAreas $_ -StructuralOnly).Structural })
        if ($unclassified) {
            $failures.Add("  no rule claims these tracked paths:`n" +
                (($unclassified | ForEach-Object { "      $_" }) -join "`n"))
        }

        if ($failures.Count -gt 0) {
            Write-Host "classify-diff self-test FAILED`n"
            $failures | ForEach-Object { Write-Host $_ }
            exit 1
        }

        Write-Host "classify-diff self-test passed: $($GoldenCases.Count) path cases, $($PlanCases.Count) plan cases, $($tracked.Count) tracked paths classified."
        exit 0
    }

    # ------------------------------------------------------------- classify
    Get-Plan -Paths $script:Inputs -All:$All -Event $Event -TreeVerified:$TreeVerified
}
