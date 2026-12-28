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
$ExternalBootstrap = Join-Path $SopRoot "distribution/bootstrap/install-ai-sop.ps1"

function Remove-AiSopBootstrapDirSafe {
    param([string]$DirPath)
    if (-not (Test-Path -LiteralPath $DirPath)) { return }
    try {
        Get-ChildItem -LiteralPath $DirPath -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.Attributes = [System.IO.FileAttributes]::Normal } catch {}
        }
    } catch {}
    Remove-Item -LiteralPath $DirPath -Recurse -Force -ErrorAction SilentlyContinue
}

function Write-AiSopBootstrapFail {
    param([string]$Result, [string]$ErrorCode, [string]$ErrorMessage, [string]$Commit = "")
    $r = [ordered]@{
        schemaVersion="1.0"; action=$Action; mode=$Mode; sourceUrl=$SourceUrl; commit=$Commit
        result=$Result; changedProjections=@(); errorCode=$ErrorCode
        errorMessage=$ErrorMessage
    }
    if ($OutputFormat -eq "Json") { $r | ConvertTo-Json -Compress } else { Write-Host "result=$Result errorCode=$ErrorCode $ErrorMessage" }
    exit 1
}

# Fresh checkout bootstrap: when .ai-sop is not yet present on Install and ai-sop.lock.json exists
# (.ai-workspace/ai-sop.lock.json preferred, else tools/ai-sop/ai-sop.lock.json)
# with sourceUrl+commit, allow lock-pinned clone + bootstrap.blobSha256 verification for:
#   - SVN / hybrid SVN workspaces (-Mode Svn, or -Mode Auto with .svn or no .git)
#   - Non-submodule Git hosts (no 'path = .ai-sop' entry in .gitmodules)
# Git submodule hosts (DC-016) remain managed exclusively by 'git submodule update --init'.
$hasAiSopSubmodule = $false
$gitmodulesPath = Join-Path $WorkspaceRoot ".gitmodules"
if (Test-Path -LiteralPath $gitmodulesPath -PathType Leaf) {
    try {
        $gmText = [System.IO.File]::ReadAllText($gitmodulesPath)
        if ($gmText -match '(?m)^\s*path\s*=\s*\.ai-sop\s*$') {
            $hasAiSopSubmodule = $true
        }
    } catch {}
}
$isLockBootstrapCandidate = ($Mode -eq "Svn") -or
    ($Mode -eq "Auto" -and ((Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".svn")) -or -not (Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".git")) -or -not $hasAiSopSubmodule)) -or
    ($Mode -eq "Git" -and -not $hasAiSopSubmodule)
if (
    -not (Test-Path -LiteralPath $ExternalBootstrap) -and
    $Action -eq "Install" -and
    $isLockBootstrapCandidate
) {
    $wsLockPath = Join-Path $WorkspaceRoot ".ai-workspace/ai-sop.lock.json"
    $legacyLockPath = Join-Path $WorkspaceRoot "tools/ai-sop/ai-sop.lock.json"
    $lockPath = if (Test-Path -LiteralPath $wsLockPath -PathType Leaf) { $wsLockPath } else { $legacyLockPath }
    if (Test-Path -LiteralPath $lockPath -PathType Leaf) {
        $lockObj = $null
        try {
            $lockObj = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
        } catch {
            Write-AiSopBootstrapFail -Result "LOCK_INVALID" -ErrorCode "AI_SOP_LOCK_INVALID" -ErrorMessage $_.Exception.Message
        }
        $cloneUrl = if (-not [string]::IsNullOrWhiteSpace($SourceUrl)) { $SourceUrl } else { [string]$lockObj.sourceUrl }
        $cloneCommit = [string]$lockObj.commit
        if (-not [string]::IsNullOrWhiteSpace($cloneUrl) -and $cloneCommit -match '^[0-9a-f]{40}$') {
            $prevPrompt = $env:GIT_TERMINAL_PROMPT
            $env:GIT_TERMINAL_PROMPT = "0"
            try {
                Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                & git clone --quiet $cloneUrl $SopRoot 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                    Write-AiSopBootstrapFail -Result "INSTALL_FAILED" -ErrorCode "AI_SOP_GIT_FAILED" -ErrorMessage "Bootstrap git clone failed for '$cloneUrl'" -Commit $cloneCommit
                }
                & git -C $SopRoot checkout --quiet $cloneCommit 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                    Write-AiSopBootstrapFail -Result "INSTALL_FAILED" -ErrorCode "AI_SOP_GIT_FAILED" -ErrorMessage "Bootstrap git checkout failed for locked commit '$cloneCommit'" -Commit $cloneCommit
                }
                $actualHead = (& git -C $SopRoot rev-parse HEAD 2>$null | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or $actualHead -cne $cloneCommit) {
                    Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                    Write-AiSopBootstrapFail -Result "COMMIT_MISMATCH" -ErrorCode "AI_SOP_HEAD_DRIFT" -ErrorMessage "Bootstrap HEAD '$actualHead' != locked commit '$cloneCommit'" -Commit $cloneCommit
                }
                if (-not (Test-Path -LiteralPath $ExternalBootstrap -PathType Leaf)) {
                    Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                    Write-AiSopBootstrapFail -Result "BOOTSTRAP_MISSING" -ErrorCode "AI_SOP_BOOTSTRAP_MISSING" -ErrorMessage $ExternalBootstrap -Commit $cloneCommit
                }
                $expectedBootSha = if ($null -ne $lockObj.bootstrap -and -not [string]::IsNullOrWhiteSpace([string]$lockObj.bootstrap.blobSha256)) { ([string]$lockObj.bootstrap.blobSha256).ToLowerInvariant() } else { "" }
                if ($expectedBootSha -notmatch '^[0-9a-f]{64}$') {
                    Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                    Write-AiSopBootstrapFail -Result "LOCK_INVALID" -ErrorCode "AI_SOP_BOOTSTRAP_HASH_MISSING" -ErrorMessage "Lock file missing valid bootstrap.blobSha256" -Commit $cloneCommit
                }
                $rawBootSha = (Get-FileHash -LiteralPath $ExternalBootstrap -Algorithm SHA256).Hash.ToLowerInvariant()
                $lfBootBytes = [System.Text.UTF8Encoding]::new($false).GetBytes(([System.IO.File]::ReadAllText($ExternalBootstrap) -replace "`r`n", "`n"))
                $lfBootSha = ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($lfBootBytes))).ToLowerInvariant()
                if ($rawBootSha -cne $expectedBootSha -and $lfBootSha -cne $expectedBootSha) {
                    Remove-AiSopBootstrapDirSafe -DirPath $SopRoot
                    Write-AiSopBootstrapFail -Result "LOCK_HASH_MISMATCH" -ErrorCode "AI_SOP_BOOTSTRAP_HASH_MISMATCH" -ErrorMessage "Bootstrap hash mismatch: actual=$rawBootSha expected=$expectedBootSha" -Commit $cloneCommit
                }
            } finally {
                if ($null -eq $prevPrompt) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue } else { $env:GIT_TERMINAL_PROMPT = $prevPrompt }
            }
        }
    }
}

if (-not (Test-Path -LiteralPath $ExternalBootstrap)) {
    Write-AiSopBootstrapFail -Result "BOOTSTRAP_MISSING" -ErrorCode "AI_SOP_BOOTSTRAP_MISSING" -ErrorMessage $ExternalBootstrap
}

& pwsh -NoProfile -File $ExternalBootstrap `
    -Mode $Mode -Action $Action -WorkspaceRoot $WorkspaceRoot `
    -SourceUrl $SourceUrl -OutputFormat $OutputFormat -GitTimeoutSeconds $GitTimeoutSeconds
exit $LASTEXITCODE
