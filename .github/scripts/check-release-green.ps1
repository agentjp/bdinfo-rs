#!/usr/bin/env pwsh
# The release gate's green check: a release commit may publish only after the
# full sweep (every CI job on every platform, plus full mutation testing for
# every crate) and a fresh-fuzzing run have both passed on that exact commit.
# guard-ancestor.yml runs it before any tag-triggered lane publishes.
#
# A workflow counts as green for the commit when one of its runs has
#   head_sha   = the commit,
#   event      = schedule or workflow_dispatch, and
#   conclusion = success.
# A tag push's own sweep and fuzz runs (event `push`) never count: the sweep's
# tag run skips the CI orchestrator, and both run beside the publishing lanes,
# so neither can have finished before the guard reads them. The run list gives
# each run's latest attempt, so a re-run that passed counts.
#
# Usage:
#   pwsh check-release-green.ps1 -Sha <commit>    # exit 0 green, 1 not green
#   pwsh check-release-green.ps1 -SelfTest
# Reads the runs through `gh api`, which needs GH_TOKEN with `actions: read`
# in CI. Any gh failure refuses the release rather than guessing.

[CmdletBinding()]
param(
    [string] $Sha = '',
    [switch] $SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RequiredWorkflows = @('sweep.yml', 'fuzz.yml')
$script:CountedEvents = @('schedule', 'workflow_dispatch')

# The verdict for one workflow's runs on one commit: Green, and a one-line
# Detail naming the run that decided it or why none did.
function Get-WorkflowVerdict {
    param([object[]] $Runs, [string] $Sha)

    $onCommit = @($Runs | Where-Object { $null -ne $_ -and $_.head_sha -eq $Sha })
    $counted = @($onCommit | Where-Object { $_.event -in $script:CountedEvents })
    $green = @($counted | Where-Object { $_.status -eq 'completed' -and $_.conclusion -eq 'success' })
    if ($green.Count -gt 0) {
        return @{ Green = $true; Detail = "passed in run $($green[0].id) ($($green[0].event))" }
    }
    $running = @($counted | Where-Object { $_.status -ne 'completed' })
    if ($running.Count -gt 0) {
        return @{ Green = $false; Detail = "run $($running[0].id) is still $($running[0].status); wait for it to pass" }
    }
    if ($counted.Count -gt 0) {
        return @{ Green = $false; Detail = "run $($counted[0].id) ended $($counted[0].conclusion), and no run on this commit passed" }
    }
    if ($onCommit.Count -gt 0) {
        return @{ Green = $false; Detail = 'only tag-push runs exist on this commit, which do not count' }
    }
    return @{ Green = $false; Detail = 'no scheduled or dispatched run on this commit' }
}

# Every run of one workflow on one commit, newest first.
function Get-WorkflowRuns {
    param([string] $Workflow, [string] $Sha)

    $json = gh api "repos/{owner}/{repo}/actions/workflows/$Workflow/runs?head_sha=$Sha&per_page=100" --jq '.workflow_runs'
    if ($LASTEXITCODE -ne 0) { throw "gh api runs of $Workflow exited $LASTEXITCODE" }
    $text = $json -join "`n"
    if ([string]::IsNullOrWhiteSpace($text)) { return @() }
    return @($text | ConvertFrom-Json)
}

# True when every required workflow is green on the commit; prints one line
# per workflow either way.
function Test-ReleaseGreen {
    param([string] $Sha)

    $allGreen = $true
    foreach ($wf in $script:RequiredWorkflows) {
        try {
            $verdict = Get-WorkflowVerdict -Runs (Get-WorkflowRuns -Workflow $wf -Sha $Sha) -Sha $Sha
        }
        catch {
            $verdict = @{ Green = $false; Detail = "could not read its runs ($_); re-run this job" }
        }
        if ($verdict.Green) { Write-Host "OK: $wf $($verdict.Detail)." }
        else {
            Write-Host "::error::$wf is not green on $Sha`: $($verdict.Detail)."
            $allGreen = $false
        }
    }
    return $allGreen
}

if ($SelfTest) {
    # A stand-in for gh: a function outranks the executable of the same name.
    function gh {
        $global:LASTEXITCODE = $script:Rc
        return $script:Json
    }

    $c = 'c0ffee'
    $run = { param($id, $event, $status, $conclusion, $sha = 'c0ffee') @{ id = $id; event = $event; status = $status; conclusion = $conclusion; head_sha = $sha } }
    $verdictCases = @(
        @{ Name = 'no run'; Runs = @(); Green = $false }
        @{ Name = 'a dispatched run passed'; Runs = @((& $run 1 'workflow_dispatch' 'completed' 'success')); Green = $true }
        @{ Name = 'a scheduled run passed'; Runs = @((& $run 1 'schedule' 'completed' 'success')); Green = $true }
        @{ Name = 'only the tag push run passed'; Runs = @((& $run 1 'push' 'completed' 'success')); Green = $false }
        @{ Name = 'the dispatched run is still running'; Runs = @((& $run 1 'workflow_dispatch' 'in_progress' $null)); Green = $false }
        @{ Name = 'the dispatched run failed'; Runs = @((& $run 1 'workflow_dispatch' 'completed' 'failure')); Green = $false }
        @{ Name = 'a failed run and a later passing one'; Runs = @((& $run 2 'workflow_dispatch' 'completed' 'success'), (& $run 1 'workflow_dispatch' 'completed' 'failure')); Green = $true }
        @{ Name = 'a passing run on another commit'; Runs = @((& $run 1 'workflow_dispatch' 'completed' 'success' 'beef')); Green = $false }
        @{ Name = 'a cancelled run'; Runs = @((& $run 1 'workflow_dispatch' 'completed' 'cancelled')); Green = $false }
    )

    $failed = 0
    foreach ($case in $verdictCases) {
        $got = (Get-WorkflowVerdict -Runs $case.Runs -Sha $c).Green
        if ($got -ne $case.Green) { $failed++; Write-Host "FAIL  verdict: $($case.Name): got $got" }
        else { Write-Host "ok    verdict: $($case.Name)" }
    }

    # The whole check through the gh stand-in: both workflows answer the same
    # run list here, so green needs that list to pass.
    $wholeCases = @(
        @{ Name = 'both workflows passed'; Json = (@((& $run 1 'workflow_dispatch' 'completed' 'success')) | ConvertTo-Json -AsArray); Rc = 0; Green = $true }
        @{ Name = 'an empty run list'; Json = '[]'; Rc = 0; Green = $false }
        @{ Name = 'gh fails'; Json = ''; Rc = 1; Green = $false }
    )
    foreach ($case in $wholeCases) {
        $script:Json = $case.Json
        $script:Rc = $case.Rc
        $got = Test-ReleaseGreen -Sha $c 6> $null
        if ($got -ne $case.Green) { $failed++; Write-Host "FAIL  whole: $($case.Name): got $got" }
        else { Write-Host "ok    whole: $($case.Name)" }
    }

    $total = $verdictCases.Count + $wholeCases.Count
    if ($failed -gt 0) {
        Write-Host "check-release-green self-test FAILED ($failed of $total)"
        exit 1
    }
    Write-Host "check-release-green self-test passed ($total cases)."
    exit 0
}

if ($Sha -notmatch '^[0-9a-f]{40}$') { throw "-Sha must be a full 40-character commit id, got '$Sha'" }
if (Test-ReleaseGreen -Sha $Sha) {
    Write-Host "OK: $Sha passed the sweep and fuzzing; it may be released."
    exit 0
}
Write-Host "::error::Refusing to release $Sha until every check above is green. Dispatch what is missing on this commit (gh workflow run sweep.yml --ref <tag or master>, the same for fuzz.yml), wait for it to pass, then re-run this workflow's failed jobs."
exit 1
