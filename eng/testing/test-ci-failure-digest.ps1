# SPDX-License-Identifier: Apache-2.0
# Licensed to the Ed-Fi Alliance under one or more agreements.
# The Ed-Fi Alliance licenses this file to you under the Apache License, Version 2.0.
# See the LICENSE and NOTICES files in the project root for more information.

<#
.SYNOPSIS
  Smoke test for eng/helpers/ci-failure-digest.ps1. Needs no network. Run: pwsh ./eng/testing/test-ci-failure-digest.ps1
#>
$ErrorActionPreference = 'Stop'
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
. (Join-Path $repoRoot 'eng/helpers/ci-failure-digest.ps1')

function Assert-True {
  param([bool]$Condition, [string]$Message)
  if (-not $Condition) { throw "FAILED: $Message" }
}

# Builds lines in the `gh run view --log-failed` layout.
function New-LogLines {
  param([string]$Job, [string[]]$Texts)
  $Texts | ForEach-Object { "$Job`tUNKNOWN STEP`t2026-11-25T13:29:21.0083248Z $_" }
}

$dockerLoginNoise = New-LogLines 'playwright-e2e (pgsql)' @('##[error]Password required')

$cases = @(
  @{
    Expected = 'Node engine mismatch'
    Lines    = @($dockerLoginNoise) + @(New-LogLines 'Setup' @(
        "$([char]0xFEFF)npm error code EBADENGINE",
        'npm error notsup Required: {"node":">=26.13"}',
        '##[error]Process completed with exit code 1.'))
  }
  @{
    Expected = 'Lock-file drift'
    Lines    = New-LogLines 'Setup' @('npm error `npm ci` can only install packages when your package.json and package-lock.json or npm-shrinkwrap.json are in sync.')
  }
  @{
    Expected = 'TypeScript build'
    Lines    = New-LogLines 'Docker Analysis (fe)' @(
      "##[error]#52 46.40 fe: src/app/routes/paths.ts(23,3): error TS1117: An object literal cannot have multiple properties with the same name.",
      '#52 68.88  NX   Running target build for project fe and 3 tasks it depends on failed')
  }
  @{
    Expected = 'Docker Hub rate limit'
    Lines    = New-LogLines 'playwright-e2e (pgsql)' @(
      'pgadmin4 Error toomanyrequests: You have reached your unauthenticated pull rate limit.',
      'ERROR: Failed to start Docker Compose services.')
  }
  @{
    Expected = 'Unit tests'
    Lines    = New-LogLines 'Build & Test (be)' @(
      '^[[0m^[[7m^[[1m^[[31m FAIL ^[[39m^[[22m^[[27m^[[0m src/auth/login/oidc.strategy.spec.ts',
      '  ● OidcStrategy › rejects an unknown user',
      '  ● Console',
      'Tests:       1 failed, 1929 passed, 1930 total')
  }
  @{
    Expected = 'E2E scenarios'
    Lines    = New-LogLines 'playwright-e2e (mssql)' @(
      '[12/173] [chromium-environmentv2andApi] › tests/e2e/.features-gen/environments-page/environmentv2andApi.feature.spec.js:8:9 › Passing',
      '  1 failed',
      '    [chromium-users] › tests/e2e/.features-gen/users-page/users.feature.spec.js:134:5 › Users › Create user › Example #14 ',
      '  171 passed (6.6m)')
  }
  @{
    Expected = 'E2E sync timeout (environmentv2andApi)'
    Lines    = New-LogLines 'playwright-e2e (pgsql)' @(
      '  1 failed',
      '    [chromium-environmentv2andApi-setup] › tests/e2e/.features-gen/environments-page/environmentv2andApi-setup.feature.spec.js:8:9 › Environments V2 with Api setup')
  }
  @{
    Expected = 'Compose services failed to start'
    Lines    = New-LogLines 'playwright-e2e (pgsql)' @('ERROR! Services failed to start.', 'ERROR: Failed to start Docker Compose services.')
  }
  @{
    Expected = 'Unknown'
    Lines    = @($dockerLoginNoise) + @(New-LogLines 'Lint' @('##[error]Something new broke', '##[error]Process completed with exit code 1.'))
  }
)

foreach ($case in $cases) {
  $digest = Get-CiFailureDigest -Lines $case.Lines
  Assert-True ($digest.Category -eq $case.Expected) "expected '$($case.Expected)', got '$($digest.Category)'"
  Assert-True ($digest.Evidence.Count -gt 0) "'$($case.Expected)' has no evidence lines"
  Assert-True (-not ($digest.Evidence -match 'Password required')) "'$($case.Expected)' kept the Docker Hub login noise"
}

$unitDigest = Get-CiFailureDigest -Lines $cases[4].Lines
Assert-True ($unitDigest.Evidence -contains '● OidcStrategy › rejects an unknown user') 'Jest test title missing from evidence'
Assert-True (-not ($unitDigest.Evidence -match 'Console')) 'Jest console block leaked into evidence'
Assert-True (-not ($unitDigest.Evidence -match '\^\[')) 'Jest colour codes leaked into evidence'

$unknownDigest = Get-CiFailureDigest -Lines $cases[-1].Lines
Assert-True ($unknownDigest.Evidence -contains 'Something new broke') 'unknown failure lost its ##[error] line'
Assert-True (@($unknownDigest.Jobs) -contains 'Lint') 'unknown failure lost its job name'

$tsDigest = Get-CiFailureDigest -Lines $cases[2].Lines
Assert-True ($tsDigest.Evidence[0] -like 'fe: src/app/routes/paths.ts*') "buildkit prefix not stripped: $($tsDigest.Evidence[0])"

$sameTsError = @(
  New-LogLines 'Build & Test (utils)' @("utils: packages/utils/src/lib/enum-values.ts:6:14 - error TS2322: Type 'string' is not assignable to type 'number'.")
  New-LogLines 'Build & Test (fe)' @("fe: ../utils/src/lib/enum-values.ts(6,14): error TS2322: Type 'string' is not assignable to type 'number'.")
  New-LogLines 'Build & Test (be)' @("../utils/src/lib/enum-values.ts:6:14 - error TS2322: Type 'string' is not assignable to type 'number'.")
)
$dedupedDigest = Get-CiFailureDigest -Lines $sameTsError
Assert-True ($dedupedDigest.Evidence.Count -eq 1) "same TS error from 3 projects kept $($dedupedDigest.Evidence.Count) lines"
Assert-True ($dedupedDigest.Jobs.Count -eq 3) 'deduplication dropped the job names'

# --- comment formatting ---
$marker = '<!-- ci-failure-digest:on-pullrequest.yml -->'
$hostile = [pscustomobject]@{ Category = 'Unknown'; Jobs = @('evil` job'); Evidence = @('~~~', 'after fence') }
$body = Format-CiFailureComment -Digest $hostile -Marker $marker -WorkflowName 'On Pull Request' -RunId '1' -RunUrl 'https://example/1' -HeadSha 'a1b2c3d4e5f6'
$fenceLines = @($body -split "`n" | Where-Object { $_ -eq '~~~' })
Assert-True ($body.StartsWith($marker)) 'comment does not start with the marker'
Assert-True ($fenceLines.Count -eq 1) 'log text closed the code fence'
Assert-True ($body -match '`evil job`') 'backtick in a job name broke out of its code span'
Assert-True ($body -match 'commit `a1b2c3d`') 'head SHA not shortened'
Assert-True (-not (Test-CiCommentResolved $body)) 'failure comment reported as resolved'

$resolved = Format-CiResolvedComment -PreviousBody $body -Marker $marker -WorkflowName 'On Pull Request' -RunId '2' -RunUrl 'https://example/2' -HeadSha 'ffffffffff'
Assert-True ($resolved.StartsWith($marker)) 'resolved comment does not start with the marker'
Assert-True (Test-CiCommentResolved $resolved) 'resolved comment not detected as resolved'
Assert-True ($resolved -match '<summary>Last failure: On Pull Request failed: Unknown</summary>') 'previous failure heading missing'
Assert-True (-not ($resolved -match 'Updated in place')) 'stale footer kept in resolved comment'
Assert-True (([regex]::Matches($resolved, [regex]::Escape($marker))).Count -eq 1) 'marker duplicated in resolved comment'

Write-Host "PASSED: $($cases.Count) categories and comment formatting"
