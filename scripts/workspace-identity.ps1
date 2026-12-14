#requires -Version 7.0

# Cross-platform workspace scope identity, cache root resolution, and dual-layout
# specs directory resolution (L1 core library).
# Supports both 3-layer flat (.ai-specs/features/<F>) and legacy 2-layer
# (.ai-workspace/specs/features/<F>, .ai-sop/specs/features/<F>) layouts.

if (-not (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot "path-identity.ps1")
}

function Get-AiSopWorkspaceScopeHash {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$WorkspacePath = "",
        [ValidateRange(1, 64)]
        [int]$Length = 12
    )

    if ([string]::IsNullOrWhiteSpace($WorkspacePath)) {
        return "_global"
    }
    try {
        $norm = (Resolve-PhysicalPathIdentity -Path $WorkspacePath).ToLowerInvariant()
    } catch {
        $norm = [System.IO.Path]::GetFullPath($WorkspacePath).ToLowerInvariant()
    }
    $hash = [System.Security.Cryptography.SHA256]::HashData(
        [System.Text.Encoding]::UTF8.GetBytes($norm)
    )
    return ([System.BitConverter]::ToString($hash) -replace "-", "").Substring(0, $Length).ToLowerInvariant()
}

function Get-AiSopCrossPlatformCacheRoot {
    [CmdletBinding()]
    param()

    if ([System.OperatingSystem]::IsWindows()) {
        if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            return [System.IO.Path]::GetFullPath($env:LOCALAPPDATA)
        }
        $localAppData = [System.Environment]::GetFolderPath(
            [System.Environment+SpecialFolder]::LocalApplicationData
        )
        if (-not [string]::IsNullOrWhiteSpace($localAppData)) {
            return [System.IO.Path]::GetFullPath($localAppData)
        }
        return [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    }

    if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) {
        return [System.IO.Path]::GetFullPath($env:XDG_CACHE_HOME)
    }
    return [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
}

function Resolve-AiSopSpecsRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceRoot
    )

    $ws = try {
        Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    } catch {
        [System.IO.Path]::GetFullPath($WorkspaceRoot)
    }
    $v2Root = Join-Path $ws ".ai-specs"
    if (Test-Path -LiteralPath $v2Root -PathType Container) {
        return (Resolve-PhysicalPathIdentity -Path $v2Root)
    }
    $legacyRoot = Join-Path $ws (Join-Path ".ai-workspace" "specs")
    if (Test-Path -LiteralPath $legacyRoot -PathType Container) {
        return (Resolve-PhysicalPathIdentity -Path $legacyRoot)
    }
    # Default new/uninitialized workspaces to the flat 3-layer .ai-specs layout.
    return (Resolve-PhysicalPathIdentity -Path $v2Root)
}

function Get-AiSopSpecsRelativeRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceRoot
    )

    $ws = try {
        Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    } catch {
        [System.IO.Path]::GetFullPath($WorkspaceRoot)
    }
    if (Test-Path -LiteralPath (Join-Path $ws ".ai-specs") -PathType Container) {
        return ".ai-specs"
    }
    if (Test-Path -LiteralPath (Join-Path $ws (Join-Path ".ai-workspace" "specs")) -PathType Container) {
        return ".ai-workspace/specs"
    }
    return ".ai-specs"
}

function Resolve-AiSopFeatureSpecDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceRoot,
        [Parameter(Mandatory)]
        [string]$Feature
    )

    $ws = try {
        Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    } catch {
        [System.IO.Path]::GetFullPath($WorkspaceRoot)
    }
    $v2Feature = Join-Path $ws (Join-Path ".ai-specs" (Join-Path "features" $Feature))
    if (Test-Path -LiteralPath $v2Feature -PathType Container) {
        return (Resolve-PhysicalPathIdentity -Path $v2Feature)
    }
    $legacyFeature = Join-Path $ws (Join-Path ".ai-workspace" (Join-Path "specs" (Join-Path "features" $Feature)))
    if (Test-Path -LiteralPath $legacyFeature -PathType Container) {
        return (Resolve-PhysicalPathIdentity -Path $legacyFeature)
    }
    $sopLegacyFeature = Join-Path $ws (Join-Path ".ai-sop" (Join-Path "specs" (Join-Path "features" $Feature)))
    if (Test-Path -LiteralPath $sopLegacyFeature -PathType Container) {
        return (Resolve-PhysicalPathIdentity -Path $sopLegacyFeature)
    }
    $specsRoot = Resolve-AiSopSpecsRoot -WorkspaceRoot $ws
    return (Resolve-PhysicalPathIdentity -Path (Join-Path $specsRoot (Join-Path "features" $Feature)))
}

function Resolve-AiSopWorkspaceFromSpecDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SpecDirectory
    )

    if ([string]::IsNullOrWhiteSpace($SpecDirectory)) {
        return $null
    }
    $trimmed = $SpecDirectory.TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $featuresDir = Split-Path -Parent $trimmed
    if (
        [string]::IsNullOrWhiteSpace($featuresDir) -or
        -not (Split-Path -Leaf $featuresDir).Equals(
            "features",
            [System.StringComparison]::OrdinalIgnoreCase
        )
    ) {
        return $null
    }
    $specsOrRootDir = Split-Path -Parent $featuresDir
    if ([string]::IsNullOrWhiteSpace($specsOrRootDir)) {
        return $null
    }
    $specsOrRootLeaf = Split-Path -Leaf $specsOrRootDir
    $derivedWorkspace = $null
    if ($specsOrRootLeaf.Equals(".ai-specs", [System.StringComparison]::OrdinalIgnoreCase)) {
        $derivedWorkspace = Split-Path -Parent $specsOrRootDir
    } elseif ($specsOrRootLeaf.Equals("specs", [System.StringComparison]::OrdinalIgnoreCase)) {
        $containerDir = Split-Path -Parent $specsOrRootDir
        if (-not [string]::IsNullOrWhiteSpace($containerDir)) {
            $containerLeaf = Split-Path -Leaf $containerDir
            if (
                $containerLeaf.Equals(".ai-workspace", [System.StringComparison]::OrdinalIgnoreCase) -or
                $containerLeaf.Equals(".ai-sop", [System.StringComparison]::OrdinalIgnoreCase)
            ) {
                $derivedWorkspace = Split-Path -Parent $containerDir
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($derivedWorkspace)) {
        return $null
    }
    try {
        return (Resolve-PhysicalPathIdentity -Path $derivedWorkspace)
    } catch {
        return [System.IO.Path]::GetFullPath($derivedWorkspace)
    }
}

function Test-AiSopCanonicalSpecDirectory {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$SpecDirectory,
        [AllowEmptyString()]
        [string]$Feature = "",
        [AllowEmptyString()]
        [string]$WorkspaceRoot = ""
    )

    if ([string]::IsNullOrWhiteSpace($SpecDirectory)) {
        return $false
    }
    $trimmed = $SpecDirectory.TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $leaf = Split-Path -Leaf $trimmed
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        return $false
    }
    if (
        -not [string]::IsNullOrWhiteSpace($Feature) -and
        -not $leaf.Equals($Feature, [System.StringComparison]::OrdinalIgnoreCase)
    ) {
        return $false
    }
    $derivedWorkspace = Resolve-AiSopWorkspaceFromSpecDirectory -SpecDirectory $trimmed
    if ([string]::IsNullOrWhiteSpace($derivedWorkspace)) {
        return $false
    }
    if (-not [string]::IsNullOrWhiteSpace($WorkspaceRoot)) {
        $resolvedWorkspace = try {
            Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
        } catch {
            [System.IO.Path]::GetFullPath($WorkspaceRoot)
        }
        $comparison = if ([System.OperatingSystem]::IsWindows()) {
            [System.StringComparison]::OrdinalIgnoreCase
        } else {
            [System.StringComparison]::Ordinal
        }
        if (-not $derivedWorkspace.Equals($resolvedWorkspace, $comparison)) {
            return $false
        }
    }
    return $true
}

function Test-AiSopOwnerSpecDirectoryCompatible {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$OwnerSpecDirectory,
        [AllowEmptyString()]
        [string]$ResolvedSpecDirectory,
        [AllowEmptyString()]
        [string]$Feature = "",
        [AllowEmptyString()]
        [string]$WorkspaceRoot = ""
    )

    if ([string]::IsNullOrWhiteSpace($OwnerSpecDirectory) -or [string]::IsNullOrWhiteSpace($ResolvedSpecDirectory)) {
        return $false
    }
    $comparison = if ([System.OperatingSystem]::IsWindows()) {
        [System.StringComparison]::OrdinalIgnoreCase
    } else {
        [System.StringComparison]::Ordinal
    }
    $normOwner = try { Resolve-PhysicalPathIdentity -Path $OwnerSpecDirectory } catch { [System.IO.Path]::GetFullPath($OwnerSpecDirectory) }
    $normResolved = try { Resolve-PhysicalPathIdentity -Path $ResolvedSpecDirectory } catch { [System.IO.Path]::GetFullPath($ResolvedSpecDirectory) }
    if ($normOwner.Equals($normResolved, $comparison)) {
        return $true
    }
    if ([string]::IsNullOrWhiteSpace($Feature) -or [string]::IsNullOrWhiteSpace($WorkspaceRoot)) {
        return $false
    }
    # Allow seamless 2-layer (.ai-workspace/specs/features/<F>) <-> 3-layer (.ai-specs/features/<F>)
    # migration recovery only when both paths are canonical spec directories for the exact same
    # Feature inside the exact same physical WorkspaceRoot.
    return (
        (Test-AiSopCanonicalSpecDirectory -SpecDirectory $normOwner -Feature $Feature -WorkspaceRoot $WorkspaceRoot) -and
        (Test-AiSopCanonicalSpecDirectory -SpecDirectory $normResolved -Feature $Feature -WorkspaceRoot $WorkspaceRoot)
    )
}
