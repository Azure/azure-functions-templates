<#
.SYNOPSIS
    Validates manifest template references and signed-tag releases on GitHub.

.DESCRIPTION
    For each unique (repositoryUrl, gitRef, folderPath) tuple in the manifest:
    1. Verifies the repository is accessible.
    2. Verifies the gitRef is fully qualified (refs/tags/* or refs/heads/*), resolves on GitHub,
       and points to a signed tag with a verified signature when it is a tag.
    3. Verifies each signed tag has a published, non-draft GitHub release.
    4. Verifies the folderPath exists at that ref (skipped for '.').
    Warns when gitRef is a branch (refs/heads/*) instead of a signed tag.

    Requires: gh CLI authenticated with repo read access.

.PARAMETER ManifestPath
    Path to the manifest.json file to validate.

.EXAMPLE
    .\validate-manifest-refs.ps1
    .\validate-manifest-refs.ps1 -ManifestPath ./manifest.json
#>

param(
    [string]$ManifestPath
)

$ErrorActionPreference = "Stop"

if (-not $ManifestPath) {
    $ManifestPath = Join-Path $PSScriptRoot "../../Functions.Templates/Template-Manifest/manifest.json"
}

if (-not (Test-Path $ManifestPath)) {
    Write-Host "ERROR: Manifest not found at $ManifestPath" -ForegroundColor Red
    exit 1
}

# Verify gh is available
$null = Get-Command gh -ErrorAction Stop

$manifest = Get-Content $ManifestPath -Raw | ConvertFrom-Json
$errors = @()
$warnings = @()
$checked = @{}
$passed = 0

Write-Host "`n=== Manifest Smoke Test ===" -ForegroundColor Cyan
Write-Host "File: $ManifestPath"
Write-Host "Checking $($manifest.templates.Count) templates...`n"

foreach ($t in $manifest.templates) {
    $repoKey = "$($t.repositoryUrl)|$($t.gitRef)|$($t.folderPath)"
    if ($checked.ContainsKey($repoKey)) { continue }
    $checked[$repoKey] = $true

    $repoPath = $t.repositoryUrl -replace 'https://github.com/', ''
    $label = "$repoPath@$($t.gitRef)"

    # Check repo exists
    $null = gh api "repos/$repoPath" --jq '.full_name' 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errors += "$($t.id): repo not accessible — $repoPath"
        Write-Host "  FAIL  $label (repo not found)" -ForegroundColor Red
        continue
    }

    # Check gitRef exists — must be fully qualified (refs/tags/* or refs/heads/*)
    $gitRef = $t.gitRef
    if ($gitRef -notmatch '^refs/(tags|heads)/') {
        $errors += "$($t.id): gitRef '$gitRef' is not fully qualified — must start with refs/tags/ or refs/heads/"
        Write-Host "  FAIL  $label (gitRef not fully qualified)" -ForegroundColor Red
        continue
    }

    $refResponse = gh api "repos/$repoPath/git/$gitRef" 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errors += "$($t.id): gitRef '$gitRef' not found in $repoPath"
        Write-Host "  FAIL  $label (ref not found)" -ForegroundColor Red
        continue
    }

    $ref = ($refResponse -join "`n") | ConvertFrom-Json
    if ($gitRef -match '^refs/tags/') {
        if ($ref.object.type -ne 'tag') {
            $errors += "$($t.id): gitRef '$gitRef' must point to a signed tag (object type: '$($ref.object.type)') — $repoPath"
            Write-Host "  FAIL  $label (not a signed tag)" -ForegroundColor Red
            continue
        }

        $tagResponse = gh api "repos/$repoPath/git/tags/$($ref.object.sha)" 2>&1
        if ($LASTEXITCODE -ne 0) {
            $errors += "$($t.id): could not verify signed tag '$gitRef' in $repoPath"
            Write-Host "  FAIL  $label (tag verification unavailable)" -ForegroundColor Red
            continue
        }

        $tag = ($tagResponse -join "`n") | ConvertFrom-Json
        if ($tag.verification.verified -ne $true) {
            $errors += "$($t.id): gitRef '$gitRef' must be a verified signed tag (verification: '$($tag.verification.reason)') — $repoPath"
            Write-Host "  FAIL  $label (signed tag verification failed)" -ForegroundColor Red
            continue
        }

        $tagName = $gitRef.Substring('refs/tags/'.Length)
        $encodedTagName = [System.Uri]::EscapeDataString($tagName)
        $releaseResponse = gh api "repos/$repoPath/releases/tags/$encodedTagName" 2>&1
        if ($LASTEXITCODE -ne 0) {
            $errors += "$($t.id): no GitHub release found or release lookup failed for tag '$tagName' — $repoPath"
            Write-Host "  FAIL  $label (release not found or unavailable)" -ForegroundColor Red
            continue
        }

        $release = ($releaseResponse -join "`n") | ConvertFrom-Json
        if ($release.tag_name -ne $tagName) {
            $errors += "$($t.id): release tag '$($release.tag_name)' does not match '$tagName' — $repoPath"
            Write-Host "  FAIL  $label (release tag mismatch)" -ForegroundColor Red
            continue
        }

        if ($release.draft -eq $true) {
            $errors += "$($t.id): release for tag '$tagName' is still a draft — $repoPath"
            Write-Host "  FAIL  $label (release is a draft)" -ForegroundColor Red
            continue
        }
    } else {
        $warnings += "$($t.id): '$gitRef' is a branch, not a signed tag — $repoPath"
    }

    # Check folderPath exists at the gitRef
    $contentPath = if ($t.folderPath -eq '.') { '' } else { "/$($t.folderPath)" }
    $encodedGitRef = [uri]::EscapeDataString($t.gitRef)
    $null = gh api "repos/$repoPath/contents${contentPath}?ref=$encodedGitRef" --jq '.[0].name // .name' 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errors += "$($t.id): folderPath '$($t.folderPath)' not found at ref '$($t.gitRef)' in $repoPath"
        Write-Host "  FAIL  $label (folder not found at ref)" -ForegroundColor Red
        continue
    }

    $passed++
    Write-Host "  OK    $label" -ForegroundColor Green
}

# Summary
Write-Host "`n=== Summary ===" -ForegroundColor Cyan
Write-Host "Checked: $($checked.Count) unique repo+ref+path combinations"
Write-Host "Passed:  $passed" -ForegroundColor Green

if ($warnings.Count -gt 0) {
    Write-Host "Warnings: $($warnings.Count)" -ForegroundColor Yellow
    foreach ($w in $warnings) { Write-Host "  WARN: $w" -ForegroundColor Yellow }
}

if ($errors.Count -gt 0) {
    Write-Host "Errors: $($errors.Count)" -ForegroundColor Red
    foreach ($e in $errors) { Write-Host "  ERROR: $e" -ForegroundColor Red }
    exit 1
} else {
    Write-Host "`nMANIFEST REFS VALIDATION PASSED" -ForegroundColor Green
    exit 0
}
