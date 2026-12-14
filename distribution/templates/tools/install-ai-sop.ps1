#requires -Version 7.0
# Root entry point (DC-014): the only installer invocation surface in the
# host project root. It locates the external SOP checkout and delegates to
# distribution/bootstrap/install-ai-sop.ps1 inside it. Fixed CLI:
#   Mode=Auto|Git|Svn, Action=Install|Verify, WorkspaceRoot, SourceUrl,
#   OutputFormat=Text|Json, GitTimeoutSeconds=300 (1..3600 seconds per command)
# JSON result fields: schemaVersion/action/mode/sourceUrl/commit/result/
#                     changedProjections/errorCode/errorMessage
#
# Usage:
#   pwsh -NoProfile -File ./tools/ai-sop/install-ai-sop.ps1 `
#     -Mode Auto -Action Verify -WorkspaceRoot . -OutputFormat Json

[CmdletBinding()]
param(
    [ValidateSet("Auto", "Git", "Svn")]
    [string]$Mode = "Auto",

    [ValidateSet("Install", "Verify")]
    [string]$Action = "Verify",

    [string]$WorkspaceRoot = ".",

    [string]$SourceUrl = "",

    [ValidateSet("Text", "Json")]
    [string]$OutputFormat = "Text",

    [ValidateRange(1,3600)]
    [int]$GitTimeoutSeconds = 300
)

$ErrorActionPreference = "Stop"
$WorkspaceRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot)
$SopRoot = Join-Path $WorkspaceRoot ".ai-sop"
$ExternalBootstrap = Join-Path $SopRoot "distribution\bootstrap\install-ai-sop.ps1"

# Pure SVN fresh checkout bootstrap: if .ai-sop is not yet present on Install in Auto/Svn mode
# (no host .git) and tools/ai-sop/ai-sop.lock.json exists with sourceUrl+commit, clone .ai-sop first
# so bootstrap/install-ai-sop.ps1 can run the full atomic install + projection + verify pipeline.
if (
    -not (Test-Path -LiteralPath $ExternalBootstrap) -and
    $Action -eq "Install" -and
    $Mode -in @("Auto", "Svn") -and
    ($Mode -eq "Svn" -or -not (Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".git")))
) {
    $lockPath = Join-Path $WorkspaceRoot "tools\ai-sop\ai-sop.lock.json"
    if (Test-Path -LiteralPath $lockPath -PathType Leaf) {
        try {
            $lockObj = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
            $cloneUrl = if (-not [string]::IsNullOrWhiteSpace($SourceUrl)) { $SourceUrl } else { [string]$lockObj.sourceUrl }
            $cloneCommit = [string]$lockObj.commit
            if (-not [string]::IsNullOrWhiteSpace($cloneUrl) -and $cloneCommit -match '^[0-9a-f]{40}$') {
                if (Test-Path -LiteralPath $SopRoot) {
                    Remove-Item -LiteralPath $SopRoot -Recurse -Force
                }
                & git clone --quiet $cloneUrl $SopRoot 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    & git -C $SopRoot checkout --quiet $cloneCommit 2>&1 | Out-Null
                }
            }
        } catch {
            # Fall through to BOOTSTRAP_MISSING below if bootstrap clone fails.
        }
    }
}

if (-not (Test-Path -LiteralPath $ExternalBootstrap)) {
    $r = [ordered]@{
        schemaVersion="1.0"; action=$Action; mode=$Mode; sourceUrl=$SourceUrl; commit=""
        result="BOOTSTRAP_MISSING"; changedProjections=@(); errorCode="AI_SOP_BOOTSTRAP_MISSING"
        errorMessage=$ExternalBootstrap
    }
    if ($OutputFormat -eq "Json") { $r | ConvertTo-Json -Compress } else { Write-Host "result=BOOTSTRAP_MISSING" }
    exit 1
}

& pwsh -NoProfile -File $ExternalBootstrap `
    -Mode $Mode -Action $Action -WorkspaceRoot $WorkspaceRoot `
    -SourceUrl $SourceUrl -OutputFormat $OutputFormat -GitTimeoutSeconds $GitTimeoutSeconds
exit $LASTEXITCODE
