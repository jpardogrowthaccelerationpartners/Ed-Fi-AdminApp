# SPDX-License-Identifier: Apache-2.0
# Licensed to the Ed-Fi Alliance under one or more agreements.
# The Ed-Fi Alliance licenses this file to you under the Apache License, Version 2.0.
# See the LICENSE and NOTICES files in the project root for more information.

# Classifies `gh run view --log-failed` output and formats the PR comment posted by
# .github/workflows/ci-failure-digest.yml. Dot-source this file.
# Tested by eng/testing/test-ci-failure-digest.ps1.

$script:MaxEvidenceLines = 10
$script:MaxLineLength = 300
$script:E2eFailedSummary = '^\s+\d+ failed$'

# First match wins, so a root cause comes before the symptom it triggers: a TS error also
# fails the Nx build, and a Docker Hub rate limit also fails compose startup.
$script:FailureCategories = @(
  @{ Name = 'Node engine mismatch'; Match = 'npm (error|ERR!) code EBADENGINE'; Evidence = 'npm (error|ERR!) (code EBADENGINE|notsup)' }
  @{ Name = 'Lock-file drift'; Match = 'can only install packages when your package\.json and package-lock\.json' }
  @{ Name = 'TypeScript build'; Match = 'error TS\d+:' }
  @{ Name = 'Docker Hub rate limit'; Match = 'toomanyrequests' }
  @{ Name = 'Unit tests'; Match = '^\s*FAIL\s+\S'; Evidence = '^\s*FAIL\s+\S|^\s+● (?!Console)|^Tests:' }
  @{ Name = 'E2E scenarios'; Match = $script:E2eFailedSummary }
  @{ Name = 'Compose services failed to start'; Match = 'Failed to start Docker Compose services'; Evidence = '^ERROR|Error response from daemon' }
  @{ Name = 'Dependency review'; Match = 'Dependency review detected' }
  @{ Name = 'Nx target'; Match = 'Running target \S+ for project .* failed' }
)

# --log-failed lines are "<job>`t<step>`t<timestamp> <text>". Jest's colours arrive either as
# real escape bytes or as the literal text "^[[", depending on the runner's terminal.
function ConvertFrom-FailedLogLine {
  param([string]$Line)
  $job, $null, $text = $Line -split "`t", 3
  $text = "$text" -replace '^﻿', '' -replace '^\d{4}-\d\d-\d\dT[\d:.]+Z ', '' -replace '(\x1b|\^\[)\[[0-9;]*m', ''
  [pscustomobject]@{ Job = $job; Text = $text }
}

function Format-EvidenceLine {
  param([string]$Text)
  $clean = ($Text -replace '^##\[error\]', '' -replace '^#\d+ [\d.]+ ', '').Trim()
  if ($clean.Length -gt $script:MaxLineLength) { $clean = $clean.Substring(0, $script:MaxLineLength) + '…' }
  $clean
}

# Each project that compiles a file prints the same TS error with a different relative path.
function Get-EvidenceKey {
  param([string]$Line)
  if ($Line -match '([\w.-]+\.tsx?)[(:](\d+)[,:](\d+).*?(error TS\d+:.*)$') {
    return "$($Matches[1]):$($Matches[2]):$($Matches[3]) $($Matches[4])"
  }
  $Line
}

function Select-Evidence {
  param([object[]]$Entries)
  $seen = [System.Collections.Generic.HashSet[string]]::new()
  @($Entries | ForEach-Object { Format-EvidenceLine $_.Text } |
    Where-Object { $_ -and $seen.Add((Get-EvidenceKey $_)) } | Select-Object -First $script:MaxEvidenceLines)
}

# Playwright prints "  N failed" followed by one indented "[project] › file › title" line per scenario.
function Get-FailedScenarios {
  param([object[]]$Entries)
  $inFailedBlock = $false
  foreach ($entry in $Entries) {
    if ($entry.Text -match $script:E2eFailedSummary) { $inFailedBlock = $true; continue }
    if ($inFailedBlock -and $entry.Text -match '^\s+\[') {
      [pscustomobject]@{ Job = $entry.Job; Text = "$($entry.Job): $($entry.Text.Trim())" }
      continue
    }
    $inFailedBlock = $false
  }
}

function Get-CiFailureDigest {
  param([Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)

  # The Docker Hub login step is continue-on-error and has no secrets on Dependabot PRs,
  # so its error shows up in every failed log without ever failing the job.
  $entries = @($Lines | ForEach-Object { ConvertFrom-FailedLogLine $_ } | Where-Object { $_.Text -notmatch 'Password required' })

  foreach ($category in $script:FailureCategories) {
    $hits = @($entries | Where-Object { $_.Text -match $category.Match })
    if ($hits.Count -eq 0) { continue }

    $name = $category.Name
    if ($name -eq 'E2E scenarios') {
      $evidence = @(Get-FailedScenarios $entries)
      # Match the feature file, not the "[chromium-environmentv2andApi]" project that also runs other features.
      if ($evidence.Text -match 'environmentv2andApi(-setup)?\.feature') { $name = 'E2E sync timeout (environmentv2andApi)' }
    } else {
      $pattern = if ($category.Evidence) { $category.Evidence } else { $category.Match }
      $evidence = @($entries | Where-Object { $_.Text -match $pattern })
    }
    return [pscustomobject]@{
      Category = $name
      Jobs     = @($hits.Job | Select-Object -Unique)
      Evidence = @(Select-Evidence $evidence)
    }
  }

  $errors = @($entries | Where-Object { $_.Text -match '^##\[error\]' -and $_.Text -notmatch 'Process completed with exit code' })
  if ($errors.Count -eq 0) { $errors = @($entries | Select-Object -Last $script:MaxEvidenceLines) }
  [pscustomobject]@{
    Category = 'Unknown'
    Jobs     = @($entries.Job | Where-Object { $_ } | Select-Object -Unique)
    Evidence = @(Select-Evidence $errors)
  }
}

function Get-ShortSha {
  param([string]$Sha)
  $Sha.Substring(0, [Math]::Min(7, $Sha.Length))
}

# Job names and log lines come from the PR's own workflow run, so keep them inside code spans
# and a fence they cannot close.
function Format-CiFailureComment {
  param(
    [Parameter(Mandatory = $true)]$Digest,
    [Parameter(Mandatory = $true)][string]$Marker,
    [Parameter(Mandatory = $true)][string]$WorkflowName,
    [Parameter(Mandatory = $true)][string]$RunId,
    [Parameter(Mandatory = $true)][string]$RunUrl,
    [Parameter(Mandatory = $true)][string]$HeadSha
  )
  $jobs = ($Digest.Jobs | ForEach-Object { '`' + ($_ -replace '`', '') + '`' }) -join ', '
  $evidence = @($Digest.Evidence | ForEach-Object { $_ -replace '~~~', '~~\~' })
  @(
    $Marker
    "### ❌ $WorkflowName failed: $($Digest.Category)"
    ''
    "**Run:** [$RunId]($RunUrl) · commit ``$(Get-ShortSha $HeadSha)`` · jobs: $jobs"
    ''
    '~~~text'
    $evidence
    '~~~'
    ''
    '_Updated in place on each failed run of this workflow. A green run marks it resolved._'
  ) -join "`n"
}

function Test-CiCommentResolved {
  param([Parameter(Mandatory = $true)][string]$Body)
  $Body -match '(?m)^### ✅'
}

function Format-CiResolvedComment {
  param(
    [Parameter(Mandatory = $true)][string]$PreviousBody,
    [Parameter(Mandatory = $true)][string]$Marker,
    [Parameter(Mandatory = $true)][string]$WorkflowName,
    [Parameter(Mandatory = $true)][string]$RunId,
    [Parameter(Mandatory = $true)][string]$RunUrl,
    [Parameter(Mandatory = $true)][string]$HeadSha
  )
  $previous = ($PreviousBody -replace [regex]::Escape($Marker), '').Trim()
  $heading = ($previous -split "`n" | Where-Object { $_ -like '### *' } | Select-Object -First 1) -replace '^###\s*❌?\s*', ''
  $details = ($previous -replace '(?m)^(### |_Updated in place).*\r?\n?', '').Trim()
  @(
    $Marker
    "### ✅ ${WorkflowName}: resolved by run [$RunId]($RunUrl) (commit ``$(Get-ShortSha $HeadSha)``)"
    ''
    "<details><summary>Last failure: $heading</summary>"
    ''
    $details
    ''
    '</details>'
  ) -join "`n"
}
