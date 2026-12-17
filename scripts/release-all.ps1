[CmdletBinding()]
param(
    [ValidatePattern('^[0-9]+\.[0-9]+\.[0-9]+$')]
    [string]$ReleaseVersion,
    [string[]]$Components = @(),
    [switch]$Publish
)

$ErrorActionPreference = 'Stop'
$repositoryRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'operations-common.ps1')
. (Join-Path $PSScriptRoot 'release-artifact-names.ps1')

function Invoke-MobileEgressNativeResult {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,
        [string[]]$Arguments = @()
    )

    $hadNativePreference = Test-Path Variable:PSNativeCommandUseErrorActionPreference
    if ($hadNativePreference) {
        $originalNativePreference = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }
    $originalErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $FilePath @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $originalErrorActionPreference
        if ($hadNativePreference) {
            $PSNativeCommandUseErrorActionPreference = $originalNativePreference
        }
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output = ($output | Out-String).Trim()
    }
}

function Invoke-MobileEgressNativeCommand {
    param(
        [Parameter(Mandatory)]
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)]
        [string]$Description
    )

    $result = Invoke-MobileEgressNativeResult -FilePath $FilePath -Arguments $Arguments
    if ($result.ExitCode -ne 0) {
        throw "$Description failed.`n$($result.Output)"
    }
    return $result.Output
}

function Get-MobileEgressPowerShellExecutable {
    $processPath = (Get-Process -Id $PID).Path
    if ([string]::IsNullOrWhiteSpace($processPath) -or -not (Test-Path -LiteralPath $processPath -PathType Leaf)) {
        throw 'Unable to resolve the current PowerShell executable.'
    }
    return $processPath
}

function Invoke-MobileEgressPowerShellScript {
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [string[]]$Arguments = @()
    )

    $engine = Get-MobileEgressPowerShellExecutable
    return Invoke-MobileEgressNativeResult -FilePath $engine -Arguments (@('-NoProfile', '-File', $Path) + $Arguments)
}

function Invoke-MobileEgressRequiredPowerShellScript {
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)]
        [string]$Description
    )

    $result = Invoke-MobileEgressPowerShellScript -Path $Path -Arguments $Arguments
    if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
        Write-Host $result.Output
    }
    if ($result.ExitCode -ne 0) {
        throw "$Description failed with exit code $($result.ExitCode)."
    }
}

function Invoke-MobileEgressComponentGate {
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [ValidateSet('Windows', 'Android')]
        [string[]]$Components
    )

    $global:LASTEXITCODE = 0
    & $Path -Components $Components
    if ($LASTEXITCODE -ne 0) {
        throw "Component repository gate failed with exit code $LASTEXITCODE."
    }
}

function Import-MobileEgressReleaseEnvironment {
    param(
        [scriptblock]$ReadPersistentValue = {
            param($Name, $Scope)
            $target = if ($Scope -eq 'User') {
                [System.EnvironmentVariableTarget]::User
            } else {
                [System.EnvironmentVariableTarget]::Machine
            }
            return [System.Environment]::GetEnvironmentVariable($Name, $target)
        }
    )

    foreach ($name in @('JAVA_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT')) {
        $value = & $ReadPersistentValue $name 'User'
        if ([string]::IsNullOrWhiteSpace($value)) {
            $value = & $ReadPersistentValue $name 'Machine'
        }
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            Set-Item -LiteralPath "Env:$name" -Value $value
        }
    }
}

function Invoke-MobileEgressAndroidRelease {
    param(
        [Parameter(Mandatory)]
        [scriptblock]$InvokeRelease,
        [Parameter(Mandatory)]
        [scriptblock]$ShowDaemonStatus,
        [Parameter(Mandatory)]
        [scriptblock]$StopDaemons
    )

    $first = & $InvokeRelease
    if ($first.ExitCode -eq 0) {
        return
    }
    $knownLock = $first.Output -match 'Unable to delete directory' -and $first.Output -match '(?i)lint-cache'
    if (-not $knownLock) {
        throw "Android release failed with exit code $($first.ExitCode)."
    }

    Write-Host 'The known Gradle lint-cache lock was detected. Stopping only Gradle daemons and retrying once.'
    & $ShowDaemonStatus
    & $StopDaemons
    $second = & $InvokeRelease
    if ($second.ExitCode -ne 0) {
        throw "Android release failed after the one permitted Gradle lock retry with exit code $($second.ExitCode)."
    }
}

function Wait-MobileEgressDraftAsset {
    param(
        [Parameter(Mandatory)]
        [pscustomobject]$Artifact,
        [Parameter(Mandatory)]
        [scriptblock]$GetAssets,
        [int]$PollIntervalMilliseconds = 2000,
        [int]$TimeoutSeconds = 600
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $assets = @(& $GetAssets)
        $matches = @($assets | Where-Object { $_.name -ceq $Artifact.Name })
        if ($matches.Count -gt 1) {
            throw "GitHub draft contains duplicate asset $($Artifact.Name)."
        }
        if ($matches.Count -eq 1) {
            $remote = $matches[0]
            if (-not [string]::IsNullOrWhiteSpace($remote.digest) -and $remote.digest -cne $Artifact.Digest) {
                throw "GitHub draft asset $($Artifact.Name) has a different digest; it will not be overwritten."
            }
            if ($remote.state -eq 'uploaded' -and $remote.digest -ceq $Artifact.Digest) {
                return
            }
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            throw "GitHub did not confirm the uploaded digest for $($Artifact.Name) within $TimeoutSeconds seconds. The draft remains unpublished."
        }
        if ($PollIntervalMilliseconds -gt 0) {
            Start-Sleep -Milliseconds $PollIntervalMilliseconds
        }
    }
}

function Sync-MobileEgressDraftAssets {
    param(
        [Parameter(Mandatory)]
        [object[]]$Artifacts,
        [Parameter(Mandatory)]
        [scriptblock]$GetAssets,
        [Parameter(Mandatory)]
        [scriptblock]$StartUploadAsset,
        [Parameter(Mandatory)]
        [scriptblock]$WaitUploadAsset,
        [int]$PollIntervalMilliseconds = 2000,
        [int]$TimeoutSeconds = 600
    )

    $expectedNames = @($Artifacts | ForEach-Object { $_.Name })
    $initialAssets = @(& $GetAssets)
    $unexpected = @($initialAssets | Where-Object { $expectedNames -cnotcontains $_.name })
    if ($unexpected.Count -ne 0) {
        throw "GitHub draft contains unexpected assets: $($unexpected.name -join ', '). The draft remains unpublished."
    }

    $missingArtifacts = [System.Collections.Generic.List[object]]::new()
    foreach ($artifact in $Artifacts) {
        $current = @($initialAssets | Where-Object { $_.name -ceq $artifact.Name })
        if ($current.Count -gt 1) {
            throw "GitHub draft contains duplicate asset $($artifact.Name)."
        }
        if ($current.Count -eq 0) {
            $missingArtifacts.Add($artifact)
            continue
        }
        if ($current[0].state -ne 'uploaded' -or $current[0].digest -cne $artifact.Digest) {
            throw "GitHub draft asset $($artifact.Name) has a different digest; it will not be overwritten."
        }
    }

    $uploads = [System.Collections.Generic.List[object]]::new()
    foreach ($artifact in $missingArtifacts) {
        Write-Host "Uploading $($artifact.Name)..."
        $operation = & $StartUploadAsset $artifact
        $uploads.Add([pscustomobject]@{
            Artifact = $artifact
            Operation = $operation
        })
    }
    foreach ($upload in $uploads) {
        & $WaitUploadAsset $upload
    }

    foreach ($artifact in $Artifacts) {
        if ($missingArtifacts.Count -ne 0) {
            Wait-MobileEgressDraftAsset `
                -Artifact $artifact `
                -GetAssets $GetAssets `
                -PollIntervalMilliseconds $PollIntervalMilliseconds `
                -TimeoutSeconds $TimeoutSeconds
        }
        Write-Host "Verified GitHub digest for $($artifact.Name)."
    }

    $finalAssets = @(& $GetAssets)
    if ($finalAssets.Count -ne $Artifacts.Count) {
        throw 'GitHub draft does not contain exactly the required release assets.'
    }
    foreach ($artifact in $Artifacts) {
        $remote = @($finalAssets | Where-Object { $_.name -ceq $artifact.Name })
        if ($remote.Count -ne 1 -or $remote[0].state -ne 'uploaded' -or $remote[0].digest -cne $artifact.Digest) {
            throw "GitHub draft asset verification failed for $($artifact.Name)."
        }
    }
}

function Ensure-MobileEgressLocalReleaseTag {
    param(
        [Parameter(Mandatory)]
        [string]$Tag,
        [Parameter(Mandatory)]
        [string]$HeadCommit,
        [Parameter(Mandatory)]
        [scriptblock]$GetTagCommit,
        [Parameter(Mandatory)]
        [scriptblock]$CreateTag
    )

    $existingCommit = & $GetTagCommit
    if (-not [string]::IsNullOrWhiteSpace($existingCommit)) {
        if ($existingCommit -ne $HeadCommit) {
            throw "$Tag already identifies a different commit and must never be moved."
        }
        return $existingCommit
    }
    & $CreateTag $Tag
    return $HeadCommit
}

function Assert-MobileEgressAndroidReleaseVersion {
    param(
        [Parameter(Mandatory)]
        [string]$BuildFileContent,
        [Parameter(Mandatory)]
        [string]$ExpectedVersion,
        [int]$MaximumPriorVersionCode = 0
    )

    $codeMatch = [regex]::Match($BuildFileContent, '(?m)^\s*versionCode\s*=\s*([0-9]+)\s*$')
    $actualVersion = Get-MobileEgressAndroidVersionName -BuildFileContent $BuildFileContent
    if ($actualVersion -ne $ExpectedVersion) {
        throw "android/app/build.gradle.kts versionName must equal $ExpectedVersion before release."
    }
    if (-not $codeMatch.Success) {
        throw 'android/app/build.gradle.kts versionCode is missing or malformed.'
    }
    $versionCode = [int]$codeMatch.Groups[1].Value
    if ($versionCode -le $MaximumPriorVersionCode) {
        throw "Android versionCode must be greater than $MaximumPriorVersionCode before release."
    }
}

function Get-MobileEgressMaximumTaggedAndroidVersionCode {
    param(
        [Parameter(Mandatory)]
        [string]$RepositoryRoot,
        [Parameter(Mandatory)]
        [string]$ExcludedTag
    )

    $tagOutput = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'tag', '--list', 'v[0-9]*') -Description 'Git release tag lookup'
    $maximum = 0
    foreach ($existingTag in @($tagOutput -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne $ExcludedTag })) {
        $result = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'show', "${existingTag}:android/app/build.gradle.kts")
        if ($result.ExitCode -ne 0) {
            throw "Unable to inspect Android versionCode from $existingTag."
        }
        $match = [regex]::Match($result.Output, '(?m)^\s*versionCode\s*=\s*([0-9]+)\s*$')
        if (-not $match.Success) {
            throw "Android versionCode is missing or malformed in $existingTag."
        }
        $code = [int]$match.Groups[1].Value
        if ($code -gt $maximum) {
            $maximum = $code
        }
    }
    return $maximum
}

function Get-MobileEgressGitHubRelease {
    param(
        [Parameter(Mandatory)]
        [string]$Tag
    )

    $result = Invoke-MobileEgressNativeResult -FilePath 'gh' -Arguments @(
        'release', 'view', $Tag,
        '--repo', 'cbjjensen/mobile-egress',
        '--json', 'tagName,isDraft,isPrerelease,url,body,assets'
    )
    if ($result.ExitCode -ne 0) {
        if ($result.Output -match '(?i)release not found|not found') {
            return $null
        }
        throw "GitHub release lookup failed.`n$($result.Output)"
    }
    return $result.Output | ConvertFrom-Json
}

function Get-MobileEgressGitHubReleases {
    param(
        [scriptblock]$ListReleases = {
            $result = Invoke-MobileEgressNativeResult -FilePath 'gh' -Arguments @(
                'release', 'list',
                '--repo', 'cbjjensen/mobile-egress',
                '--limit', '100',
                '--json', 'tagName,isDraft,isPrerelease'
            )
            if ($result.ExitCode -ne 0) {
                throw "GitHub release list failed.`n$($result.Output)"
            }
            return @($result.Output | ConvertFrom-Json)
        },
        [scriptblock]$ViewRelease = {
            param($Tag)
            return Get-MobileEgressGitHubRelease -Tag $Tag
        }
    )

    foreach ($release in @(& $ListReleases | Where-Object { -not $_.isDraft })) {
        & $ViewRelease $release.tagName
    }
}

function Set-MobileEgressGitHubReleaseBody {
    param(
        [Parameter(Mandatory)]
        [string]$Tag,
        [AllowEmptyString()]
        [string]$Body
    )

    $notesFile = New-TemporaryFile
    try {
        Set-Content -LiteralPath $notesFile.FullName -Value $Body -Encoding UTF8
        $null = Invoke-MobileEgressNativeCommand -FilePath 'gh' -Arguments @(
            'release', 'edit', $Tag,
            '--repo', 'cbjjensen/mobile-egress',
            '--notes-file', $notesFile.FullName
        ) -Description 'Updating GitHub release download links'
    } finally {
        Remove-Item -LiteralPath $notesFile.FullName -Force -ErrorAction SilentlyContinue
    }
}

function Assert-MobileEgressReleaseZipMatchesSources {
    param(
        [Parameter(Mandatory)]
        [string]$ZipPath,
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$ExpectedSources
    )

    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
        throw "Release ZIP is missing: $ZipPath"
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $fileEntries = @($archive.Entries | Where-Object { -not [string]::IsNullOrWhiteSpace($_.Name) })
        if ($fileEntries.Count -ne $ExpectedSources.Count) {
            throw 'Release ZIP does not contain exactly the expected files.'
        }
        foreach ($entry in $ExpectedSources.GetEnumerator()) {
            $matches = @($fileEntries | Where-Object { $_.FullName.Replace('\', '/') -ceq $entry.Key })
            if ($matches.Count -ne 1) {
                throw "Release ZIP does not contain exactly one $($entry.Key)."
            }
            if (-not (Test-Path -LiteralPath $entry.Value -PathType Leaf)) {
                throw "Verified release source is missing: $($entry.Value)"
            }
            $sourceHash = (Get-FileHash -LiteralPath $entry.Value -Algorithm SHA256).Hash.ToLowerInvariant()
            $stream = $matches[0].Open()
            $hasher = [System.Security.Cryptography.SHA256]::Create()
            try {
                $zipHash = ([System.BitConverter]::ToString($hasher.ComputeHash($stream))).Replace('-', '').ToLowerInvariant()
            } finally {
                $hasher.Dispose()
                $stream.Dispose()
            }
            if ($zipHash -cne $sourceHash) {
                throw "Release ZIP entry $($entry.Key) does not match its verified source."
            }
        }
    } finally {
        $archive.Dispose()
    }
}

function Assert-MobileEgressInstallerPayload {
    param([Parameter(Mandatory)][string]$InstallerPath, [Parameter(Mandatory)][string]$PayloadPath, [Parameter(Mandatory)][System.Collections.IDictionary]$ExpectedSources)

    Assert-MobileEgressReleaseZipMatchesSources -ZipPath $PayloadPath -ExpectedSources $ExpectedSources
    if (-not ('MobileEgress.ReleasePayloadBytes' -as [type])) {
        Add-Type -TypeDefinition @'
namespace MobileEgress {
    public static class ReleasePayloadBytes {
        public static bool Contains(byte[] executable, byte[] payload) {
            if (payload.Length == 0) return false;
            for (int i = 0; i <= executable.Length - payload.Length; i++) {
                if (executable[i] != payload[0]) continue;
                int j = 1;
                while (j < payload.Length && executable[i + j] == payload[j]) j++;
                if (j == payload.Length) return true;
            }
            return false;
        }
    }
}
'@
    }
    if (-not [MobileEgress.ReleasePayloadBytes]::Contains([IO.File]::ReadAllBytes($InstallerPath), [IO.File]::ReadAllBytes($PayloadPath))) {
        throw 'The signed installer does not embed the exact verified release payload.'
    }
}

function Resolve-MobileEgressReleaseComponents {
    param([AllowEmptyCollection()][string[]]$Components = @())

    if ($null -eq $Components -or $Components.Count -eq 0) {
        return @('Desktop', 'Android')
    }

    if ($Components -contains 'macOS') {
        throw 'macOS cannot be released separately. Select Desktop to release Windows and macOS together.'
    }
    $unsupported = @($Components | Where-Object { $_ -notin @('Desktop', 'Windows', 'Android') } | Select-Object -Unique)
    if ($unsupported.Count -ne 0) {
        throw "Unsupported release component: $($unsupported -join ', '). Supported components are Desktop, Windows, and Android."
    }
    if (($Components -contains 'Desktop') -and ($Components -contains 'Windows')) {
        throw 'Desktop and Windows cannot be selected together because Desktop already contains Windows.'
    }

    $resolved = [System.Collections.Generic.List[string]]::new()
    foreach ($component in @('Desktop', 'Windows', 'Android')) {
        if ($Components -contains $component) {
            $resolved.Add($component)
        }
    }
    return @($resolved)
}

function Get-MobileEgressReleasePolicy {
    param([Parameter(Mandatory)][string]$Version)

    # Immutable historical approvals belong here; unlisted versions use the normal scope rules.
    $historicalPolicies = @{
        '1.1.0' = @{
            ExactScope = 'Windows,Android'
            ScopeError = 'The immutable v1.1.0 interim release must contain exactly Windows and Android.'
        }
        '1.1.1' = @{
            ExactScope = 'Windows'
            ScopeError = 'The v1.1.1 Windows hotfix release must contain exactly Windows.'
            DownloadOverride = @{
                CurrentTag = 'v1.1.1'
                RequiredArtifacts = @('mobile-egress-windows-1.1.1.zip', 'mobile-egress-client.exe')
                DisabledFallbackKeys = @('macos')
                PinnedFallbacks = @{
                    android = @{ Tag = 'v1.1.0'; Name = 'zfnf-mobile-egress-android-1.1.0.apk' }
                }
            }
        }
        '1.1.3' = @{
            ExactScope = 'Windows,Android'
            ScopeError = 'The v1.1.3 relay-liveness release must contain exactly Windows and Android.'
        }
    }

    $policy = @{
        ExactScope = ''
        ScopeError = ''
        MacUnavailableReason = 'Not included in this release scope; use a later Desktop release for macOS'
        DownloadOverride = $null
    }
    # The owner approved this Windows-only Server installer hotfix on 2026-10-10.
    # Existing Mac and Android downloads remain on their published releases.
    if ($Version -ceq '2.0.7') {
        $policy.ExactScope = 'Windows'
        $policy.ScopeError = 'The v2.0.7 Windows Server installer hotfix must contain exactly Windows.'
    }
    # The authorized Windows-only follow-up fixes PowerShell signature status handling.
    if ($Version -ceq '2.0.8') {
        $policy.ExactScope = 'Windows'
        $policy.ScopeError = 'The v2.0.8 Windows signature status hotfix must contain exactly Windows.'
    }
    # The approved HTTP hostname pilot updates only the Windows installer.
    if ($Version -ceq '2.0.12') {
        $policy.ExactScope = 'Windows'
        $policy.ScopeError = 'The v2.0.12 HTTP hostname pilot must contain exactly Windows.'
    }
    if ($historicalPolicies.ContainsKey($Version)) {
        foreach ($entry in $historicalPolicies[$Version].GetEnumerator()) {
            $policy[$entry.Key] = $entry.Value
        }
        $policy.MacUnavailableReason = 'Deferred to a later release pending Apple Developer Program enrollment'
    }
    return $policy
}

function Assert-MobileEgressApprovedReleaseScope {
    param(
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [string[]]$Components
    )

    $resolved = @(Resolve-MobileEgressReleaseComponents -Components $Components)
    $scope = $resolved -join ','
    $policy = Get-MobileEgressReleasePolicy -Version $Version
    if ($policy.ExactScope) {
        if ($scope -cne $policy.ExactScope) {
            throw $policy.ScopeError
        }
        return
    }
    if ($scope -ceq 'Windows') {
        throw 'The uncoupled Windows selector must be paired with Android for normal non-Apple releases, or use Desktop to release Windows and macOS together.'
    }
}

function Get-MobileEgressReleaseGateComponents {
    param([Parameter(Mandatory)][string[]]$Components)

    $resolved = @(Resolve-MobileEgressReleaseComponents -Components $Components)
    $gateComponents = [System.Collections.Generic.List[string]]::new()
    if (($resolved -contains 'Desktop') -or ($resolved -contains 'Windows')) { $gateComponents.Add('Windows') }
    if ($resolved -contains 'Android') { $gateComponents.Add('Android') }
    return @($gateComponents)
}

function Get-MobileEgressReleaseArtifactDefinitions {
    param(
        [Parameter(Mandatory)]
        [string]$RepositoryRoot,
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [string[]]$Components
    )

    $resolvedComponents = @(Resolve-MobileEgressReleaseComponents -Components $Components)
    if ([version]$Version -ge [version]'2.0.0') {
        if (($resolvedComponents -contains 'Desktop') -or ($resolvedComponents -contains 'Windows')) {
            $setupName = Get-MobileEgressClientWindowsInstallerName -Version $Version
            [pscustomobject]@{ Name = $setupName; Path = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-windows-$Version\$setupName" }
        }
        if ($resolvedComponents -contains 'Desktop') {
            $macName = Get-MobileEgressClientMacPackageName -Version $Version
            [pscustomobject]@{ Name = $macName; Path = Join-Path $RepositoryRoot "windows-client\build\release\$macName" }
            if (Test-MobileEgressUserDmgRelease -Version $Version) {
                $dmgName = Get-MobileEgressClientMacDmgName -Version $Version
                [pscustomobject]@{ Name = $dmgName; Path = Join-Path $RepositoryRoot "windows-client\build\release\$dmgName" }
            }
        }
        if ($resolvedComponents -contains 'Android') {
            $androidName = Get-MobileEgressAndroidApkName -Version $Version
            [pscustomobject]@{ Name = $androidName; Path = Join-Path $RepositoryRoot "android\app\build\outputs\apk\release\$androidName" }
        }
        return
    }
    if (($resolvedComponents -contains 'Desktop') -or ($resolvedComponents -contains 'Windows')) {
        $windowsName = Get-MobileEgressWindowsDownloadName -Version $Version
        $windowsPath = if ($windowsName -eq 'MobileEgressSetup.exe') { "windows-client\build\release\mobile-egress-windows-$Version\MobileEgressSetup.exe" } else { "windows-client\build\release\$windowsName" }
        [pscustomobject]@{
            Name = $windowsName
            Path = Join-Path $RepositoryRoot $windowsPath
        }
        [pscustomobject]@{
            Name = 'mobile-egress-client.exe'
            Path = Join-Path $RepositoryRoot 'windows-client\build\bin\mobile-egress-client.exe'
        }
        if ($Version -notmatch '^1\.1\.[0-6]$') {
            [pscustomobject]@{
                Name = 'MobileEgressClientSetup.exe'
                Path = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-windows-$Version\MobileEgressClientSetup.exe"
            }
        }
    }
    if ($resolvedComponents -contains 'Desktop') {
        [pscustomobject]@{
            Name = "mobile-egress-macos-$Version-arm64.pkg"
            Path = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-macos-$Version-arm64.pkg"
        }
        if ($Version -notmatch '^1\.1\.[0-6]$') {
            [pscustomobject]@{
                Name = "mobile-egress-client-macos-$Version-arm64.pkg"
                Path = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-macos-$Version-arm64.pkg"
            }
        }
    }
    if ($resolvedComponents -contains 'Android') {
        $androidApkName = Get-MobileEgressAndroidApkName -Version $Version
        [pscustomobject]@{
            Name = $androidApkName
            Path = Join-Path $RepositoryRoot "android\app\build\outputs\apk\release\$androidApkName"
        }
    }
}

function Get-MobileEgressWindowsDownloadName {
    param([Parameter(Mandatory)][string]$Version)
    # Published historical contracts are immutable.
    if ([version]$Version -ge [version]'2.0.0') { return Get-MobileEgressClientWindowsInstallerName -Version $Version }
    if ($Version -match '^1\.1\.[0-6]$') { return "mobile-egress-windows-$Version.zip" }
    return 'MobileEgressSetup.exe'
}

function Get-MobileEgressWindowsBuildScriptName {
    param([Parameter(Mandatory)][string]$Version)
    if ([version]$Version -ge [version]'2.0.0') { return 'build-client-windows.ps1' }
    return 'build-windows.ps1'
}

function Get-MobileEgressReleaseDownloadItemDefinitions {
    param(
        [Parameter(Mandatory)]
        [string]$Version
    )

    if ([version]$Version -ge [version]'2.0.0') {
        [pscustomobject]@{ Key = 'client-windows'; Label = 'Windows Client installer'; CurrentName = Get-MobileEgressClientWindowsInstallerName -Version $Version }
        [pscustomobject]@{ Key = 'client-macos'; Label = 'macOS Client PKG (Apple Silicon)'; CurrentName = Get-MobileEgressClientMacPackageName -Version $Version }
        if (Test-MobileEgressUserDmgRelease -Version $Version) {
            [pscustomobject]@{ Key = 'client-macos-dmg'; Label = 'macOS Client DMG (Apple Silicon, no admin, keep app open)'; CurrentName = Get-MobileEgressClientMacDmgName -Version $Version }
        }
        [pscustomobject]@{ Key = 'android'; Label = 'Android Agent APK'; CurrentName = Get-MobileEgressAndroidApkName -Version $Version }
        return
    }
    if ($Version -notmatch '^1\.1\.[0-6]$') {
        [pscustomobject]@{ Key = 'client-windows'; Label = 'Windows Client installer'; CurrentName = 'MobileEgressClientSetup.exe' }
        [pscustomobject]@{ Key = 'client-macos'; Label = 'macOS Client PKG (Apple Silicon)'; CurrentName = "mobile-egress-client-macos-$Version-arm64.pkg" }
    }
    return @(
        [pscustomobject]@{
            Key = 'windows'
            Label = 'Windows installer'
            CurrentName = Get-MobileEgressWindowsDownloadName -Version $Version
        },
        [pscustomobject]@{
            Key = 'client'
            Label = 'EC2 Client'
            CurrentName = 'mobile-egress-client.exe'
        },
        [pscustomobject]@{
            Key = 'macos'
            Label = 'macOS controller PKG (Apple Silicon)'
            CurrentName = "mobile-egress-macos-$Version-arm64.pkg"
        },
        [pscustomobject]@{
            Key = 'android'
            Label = 'Android agent APK'
            CurrentName = Get-MobileEgressAndroidApkName -Version $Version
        }
    )
}

function Test-MobileEgressReleaseDownloadAssetName {
    param(
        [Parameter(Mandatory)]
        [string]$Key,
        [Parameter(Mandatory)]
        [string]$Name
    )

    switch ($Key) {
        'client-windows' { return $Name -ceq 'MobileEgressClientSetup.exe' -or $Name -ceq 'InevitableMobileRelaySetup.exe' }
        'client-macos' { return $Name -cmatch '^(mobile-egress-client-macos|inevitable-mobile-relay-macos)-[0-9]+\.[0-9]+\.[0-9]+-arm64\.pkg$' }
        'client-macos-dmg' { return $Name -cmatch '^inevitable-mobile-relay-macos-[0-9]+\.[0-9]+\.[0-9]+-arm64\.dmg$' }
        'windows' { return $Name -ceq 'MobileEgressSetup.exe' -or $Name -match '^mobile-egress-windows-[0-9]+\.[0-9]+\.[0-9]+\.zip$' }
        'client' { return $Name -ceq 'mobile-egress-client.exe' }
        'macos' { return $Name -match '^mobile-egress-macos-[0-9]+\.[0-9]+\.[0-9]+-arm64\.pkg$' }
        'android' { return $Name -cmatch '^(zfnf-mobile-egress-android|inevitable-mobile-relay-android)-[0-9]+\.[0-9]+\.[0-9]+\.apk$' -or $Name -ceq 'app-release.apk' }
        default { throw "Unsupported download item: $Key" }
    }
}

function New-MobileEgressReleaseDownloadUrl {
    param(
        [Parameter(Mandatory)]
        [string]$Tag,
        [Parameter(Mandatory)]
        [string]$Name
    )

    $escapedName = [System.Uri]::EscapeDataString($Name)
    return "https://github.com/cbjjensen/mobile-egress/releases/download/$Tag/$escapedName"
}

function Resolve-MobileEgressReleaseDownloadLinks {
    param(
        [Parameter(Mandatory)]
        [string]$CurrentTag,
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [object[]]$ReleasedArtifacts,
        [AllowEmptyCollection()]
        [object[]]$PublishedReleases = @()
    )

    $releasedNames = @($ReleasedArtifacts | ForEach-Object { $_.Name })
    $windowsKey = if ([version]$Version -ge [version]'2.0.0') { 'client-windows' } else { 'windows' }
    $currentWindowsReleased = @($releasedNames | Where-Object { if ([version]$Version -ge [version]'2.0.0') { $_ -ceq (Get-MobileEgressClientWindowsInstallerName -Version $Version) } else { Test-MobileEgressReleaseDownloadAssetName -Key $windowsKey -Name $_ } }).Count -gt 0
    $policy = Get-MobileEgressReleasePolicy -Version $Version
    $downloadOverride = $policy.DownloadOverride
    if ($null -ne $downloadOverride) {
        # Apply historical download exceptions only to their exact tag and artifact set.
        $missingArtifacts = @($downloadOverride.RequiredArtifacts | Where-Object { $releasedNames -cnotcontains $_ })
        if ($CurrentTag -cne $downloadOverride.CurrentTag -or
            $releasedNames.Count -ne $downloadOverride.RequiredArtifacts.Count -or
            $missingArtifacts.Count -ne 0) {
            $downloadOverride = $null
        }
    }
    foreach ($item in @(Get-MobileEgressReleaseDownloadItemDefinitions -Version $Version)) {
        $currentMatch = @($releasedNames | Where-Object { if ([version]$Version -ge [version]'2.0.0') { $_ -ceq $item.CurrentName } else { Test-MobileEgressReleaseDownloadAssetName -Key $item.Key -Name $_ } } | Select-Object -First 1)
        if ($currentMatch.Count -ne 0) {
            [pscustomobject]@{
                Key = $item.Key
                Label = $item.Label
                Tag = $CurrentTag
                Name = $currentMatch[0]
                Url = New-MobileEgressReleaseDownloadUrl -Tag $CurrentTag -Name $currentMatch[0]
                UnavailableReason = ''
            }
            continue
        }

        $fallback = $null
        $publishedFallbackDisabled = $false
        $pinnedFallback = $null
        if ($null -ne $downloadOverride) {
            $publishedFallbackDisabled = $item.Key -in $downloadOverride.DisabledFallbackKeys
            $pinnedFallback = $downloadOverride.PinnedFallbacks[$item.Key]
        }
        if (-not $publishedFallbackDisabled) {
            foreach ($release in @($PublishedReleases | Where-Object { -not $_.isDraft })) {
                if ([version]$Version -ge [version]'2.0.0') {
                    if ([string]$release.tagName -notmatch '^v([0-9]+)\.[0-9]+\.[0-9]+$' -or [int]$Matches[1] -ne ([version]$Version).Major) { continue }
                }
                if ($null -ne $pinnedFallback -and [string]$release.tagName -cne $pinnedFallback.Tag) {
                    continue
                }
                foreach ($asset in @($release.assets)) {
                    $assetMatches = if ($null -ne $pinnedFallback) {
                        [string]$asset.name -ceq $pinnedFallback.Name
                    } else {
                        Test-MobileEgressReleaseDownloadAssetName -Key $item.Key -Name $asset.name
                    }
                    if ($assetMatches -and [version]$Version -ge [version]'2.0.0') {
                        $fallbackVersion = ([string]$release.tagName).Substring(1)
                        $expectedItem = @(Get-MobileEgressReleaseDownloadItemDefinitions -Version $fallbackVersion | Where-Object Key -CEQ $item.Key)
                        $assetMatches = $expectedItem.Count -eq 1 -and [string]$asset.name -ceq [string]$expectedItem[0].CurrentName
                    }
                    if ($assetMatches) {
                        $fallback = [pscustomobject]@{
                            Tag = $release.tagName
                            Name = $asset.name
                        }
                        break
                    }
                }
                if ($null -ne $fallback) {
                    break
                }
            }
        }

        [pscustomobject]@{
            Key = $item.Key
            Label = $item.Label
            Tag = if ($null -ne $fallback) { $fallback.Tag } else { '' }
            Name = if ($null -ne $fallback) { $fallback.Name } else { '' }
            Url = if ($null -ne $fallback) { New-MobileEgressReleaseDownloadUrl -Tag $fallback.Tag -Name $fallback.Name } else { '' }
            UnavailableReason = if ($null -eq $fallback -and $item.Key -in @('macos', 'client-macos', 'client-macos-dmg') -and $currentWindowsReleased) {
                $policy.MacUnavailableReason
            } else {
                ''
            }
        }
    }
}

function Format-MobileEgressReleaseDownloadSection {
    param(
        [Parameter(Mandatory)]
        [object[]]$DownloadLinks
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('## Downloads')
    $lines.Add('')
    foreach ($link in $DownloadLinks) {
        if ([string]::IsNullOrWhiteSpace($link.Url)) {
            $reason = if ([string]::IsNullOrWhiteSpace([string]$link.UnavailableReason)) { 'Not available yet' } else { [string]$link.UnavailableReason }
            $lines.Add("- $($link.Label): $reason")
        } else {
            $lines.Add("- $($link.Label): [$($link.Name)]($($link.Url))")
        }
    }
    return ($lines -join "`n")
}

function Update-MobileEgressReleaseBodyDownloadSection {
    param(
        [AllowEmptyString()]
        [string]$Body = '',
        [Parameter(Mandatory)]
        [string]$DownloadSection
    )

    $startMarker = '<!-- mobile-egress-downloads:start -->'
    $endMarker = '<!-- mobile-egress-downloads:end -->'
    $managedSection = "$startMarker`n$DownloadSection`n$endMarker"
    $pattern = '(?s)<!-- mobile-egress-downloads:start -->.*?<!-- mobile-egress-downloads:end -->'
    if ($Body -match $pattern) {
        $evaluator = [System.Text.RegularExpressions.MatchEvaluator]{ param($Match) $managedSection }
        return [regex]::Replace($Body, $pattern, $evaluator, 1)
    }
    if ([string]::IsNullOrWhiteSpace($Body)) {
        return $managedSection
    }
    return "$($Body.TrimEnd())`n`n$managedSection"
}

function Sync-MobileEgressReleaseDownloadNotes {
    param(
        [Parameter(Mandatory)]
        [string]$CurrentTag,
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [object[]]$ReleasedArtifacts,
        [AllowEmptyString()]
        [string]$CurrentBody = '',
        [AllowEmptyCollection()]
        [object[]]$PublishedReleases = @(),
        [Parameter(Mandatory)]
        [scriptblock]$UpdateReleaseBody
    )

    $downloadLinks = Resolve-MobileEgressReleaseDownloadLinks `
        -CurrentTag $CurrentTag `
        -Version $Version `
        -ReleasedArtifacts $ReleasedArtifacts `
        -PublishedReleases $PublishedReleases
    $downloadSection = Format-MobileEgressReleaseDownloadSection -DownloadLinks $downloadLinks
    $updatedBody = Update-MobileEgressReleaseBodyDownloadSection -Body $CurrentBody -DownloadSection $downloadSection
    & $UpdateReleaseBody $updatedBody
}

function Get-MobileEgressReleaseArtifacts {
    param(
        [Parameter(Mandatory)]
        [string]$RepositoryRoot,
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [string[]]$Components
    )

    $artifacts = foreach ($definition in @(Get-MobileEgressReleaseArtifactDefinitions -RepositoryRoot $RepositoryRoot -Version $Version -Components $Components)) {
        if (-not (Test-Path -LiteralPath $definition.Path -PathType Leaf)) {
            throw "Required release artifact is missing: $($definition.Path)"
        }
        $hash = (Get-FileHash -LiteralPath $definition.Path -Algorithm SHA256).Hash.ToLowerInvariant()
        [pscustomobject]@{
            Name = $definition.Name
            Path = $definition.Path
            Digest = "sha256:$hash"
        }
    }
    return @($artifacts)
}

function Assert-MobileEgressReleaseFreezeRecord {
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        [Parameter(Mandatory)]
        [string]$Tag,
        [Parameter(Mandatory)]
        [string]$SourceCommit,
        [Parameter(Mandatory)]
        [string[]]$Components,
        [Parameter(Mandatory)]
        [object[]]$Artifacts,
        [switch]$CreateIfMissing
    )

    $expectedArtifacts = @($Artifacts | ForEach-Object {
        [ordered]@{
            name = [string]$_.Name
            digest = [string]$_.Digest
        }
    })
    $expected = [ordered]@{
        schemaVersion = 1
        tag = $Tag
        sourceCommit = $SourceCommit
        components = @($Components)
        artifacts = $expectedArtifacts
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        if (-not $CreateIfMissing) {
            throw "The tagged release freeze record is missing: $Path"
        }
        $directory = Split-Path -Parent $Path
        $null = New-Item -ItemType Directory -Force -Path $directory
        $json = $expected | ConvertTo-Json -Depth 5
        [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
    }

    try {
        $actual = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json
    } catch {
        throw "The release freeze record is malformed: $Path"
    }
    $actualComponents = @($actual.components | ForEach-Object { [string]$_ })
    $actualArtifacts = @($actual.artifacts)
    $matches = `
        $actual.schemaVersion -eq 1 -and `
        [string]$actual.tag -ceq $Tag -and `
        [string]$actual.sourceCommit -ceq $SourceCommit -and `
        ($actualComponents -join ',') -ceq (@($Components) -join ',') -and `
        $actualArtifacts.Count -eq $expectedArtifacts.Count
    if ($matches) {
        for ($index = 0; $index -lt $expectedArtifacts.Count; $index++) {
            if (
                [string]$actualArtifacts[$index].name -cne [string]$expectedArtifacts[$index].name -or
                [string]$actualArtifacts[$index].digest -cne [string]$expectedArtifacts[$index].digest
            ) {
                $matches = $false
                break
            }
        }
    }
    if (-not $matches) {
        throw 'The current release evidence does not match the frozen source, component scope, artifact names, and digests.'
    }
}

function Read-MobileEgressClientExecutableVersion {
    param([Parameter(Mandatory)][string]$Path)

    # PowerShell's native invocation can omit stdout for a Windows GUI-subsystem
    # executable. Explicit pipes also ensure we wait for its version response.
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Path
    $start.Arguments = '--version'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw 'Could not start the Client version check.' }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(10000)) {
            try { $process.Kill() } catch { }
            throw 'Client version check exceeded ten seconds.'
        }
        if ($process.ExitCode -ne 0) { throw 'Client version check failed.' }
        $null = $stderr.GetAwaiter().GetResult()
        return $stdout.GetAwaiter().GetResult()
    } finally { $process.Dispose() }
}

function Assert-MobileEgressDirectWindowsArtifacts {
    param(
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$SourceCommit,
        [scriptblock]$SignatureReader = {param($Path) Get-AuthenticodeSignature -LiteralPath $Path},
        [scriptblock]$BuildInfoReader = {param($Path) Invoke-MobileEgressNativeCommand -FilePath 'go' -Arguments @('version','-m',$Path) -Description 'Reading signed Client build provenance'},
        [scriptblock]$VersionReader = {param($Path) Read-MobileEgressClientExecutableVersion -Path $Path},
        [scriptblock]$PayloadVerifier = {param($InstallerPath,$PayloadPath,$Sources) Assert-MobileEgressInstallerPayload -InstallerPath $InstallerPath -PayloadPath $PayloadPath -ExpectedSources $Sources}
    )
    $root = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-windows-$Version"
    $setupName = Get-MobileEgressClientWindowsInstallerName -Version $Version
    $certificatePath = Join-Path $RepositoryRoot 'windows-signing\mobile-egress-code-signing.cer'
    $recordPath = Join-Path $RepositoryRoot 'windows-signing\release-signing-certificate.txt'
    $record = Get-Content -Raw -LiteralPath $recordPath
    $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($certificatePath)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        $fingerprint = ([BitConverter]::ToString($hasher.ComputeHash($certificate.RawData))).Replace('-','')
        $thumbprintMatch = [regex]::Match($record,'(?im)^SHA-1 thumbprint:\s*([0-9A-F]{40})\s*$')
        $fingerprintMatch = [regex]::Match($record,'(?im)^SHA-256 fingerprint:\s*((?:[0-9A-F]{2}:){31}[0-9A-F]{2})\s*$')
        if (-not $thumbprintMatch.Success -or -not $fingerprintMatch.Success -or $thumbprintMatch.Groups[1].Value -cne $certificate.Thumbprint.ToUpperInvariant() -or $fingerprintMatch.Groups[1].Value.Replace(':','') -cne $fingerprint) { throw 'The tracked Windows publisher proofs do not agree.' }
        $sources = [ordered]@{}
        foreach ($name in @('mobile-egress-client.exe','mobile-egress-client-app.exe',$setupName)) {
            $path = Join-Path $root $name
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Signed direct Client executable is missing: $name" }
            $signature = & $SignatureReader $path
            if ($signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate -or $null -eq $signature.TimeStamperCertificate -or [Convert]::ToBase64String($signature.SignerCertificate.RawData) -cne [Convert]::ToBase64String($certificate.RawData)) { throw "Direct Client signature validation failed for $name." }
            $info = (& $BuildInfoReader $path | Out-String)
            $command = if ($name -ceq $setupName) { 'mobile-egress-setup' } else { [IO.Path]::GetFileNameWithoutExtension($name) }
            if ($info -notmatch ('(?m)^\s*path\s+mobile-egress/windows-client/cmd/' + [regex]::Escape($command) + '\s*$') -or $info -notmatch ('(?m)^\s*build\s+vcs.revision=' + [regex]::Escape($SourceCommit) + '\s*$') -or $info -notmatch '(?m)^\s*build\s+vcs.modified=false\s*$' -or $info -notmatch '(?m)^\s*build\s+GOOS=windows\s*$' -or $info -notmatch '(?m)^\s*build\s+GOARCH=amd64\s*$') { throw "Direct Client build provenance does not match the clean requested source and platform: $name" }
            if ($name -cne $setupName) {
                if ((& $VersionReader $path | Out-String).Trim() -cne $Version) { throw "Direct Client version does not match the release: $name" }
                $sources[$name]=$path
            }
        }
        $sources['mobile-egress-code-signing.cer']=$certificatePath
        $sources['release-signing-certificate.txt']=$recordPath
        & $PayloadVerifier (Join-Path $root $setupName) (Join-Path $root 'payload-verification.zip') $sources
    } finally { $hasher.Dispose();$certificate.Dispose() }
}

function Assert-MobileEgressReleaseArtifacts {
    param(
        [Parameter(Mandatory)]
        [string]$RepositoryRoot,
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [string[]]$Components,
        [string]$SourceCommit = ''
    )

    $resolvedComponents = @(Resolve-MobileEgressReleaseComponents -Components $Components)
    $includesDesktop = $resolvedComponents -contains 'Desktop'
    $includesWindows = $includesDesktop -or ($resolvedComponents -contains 'Windows')
    if ($includesWindows -and [version]$Version -ge [version]'2.0.0') {
        Assert-MobileEgressDirectWindowsArtifacts -RepositoryRoot $RepositoryRoot -Version $Version -SourceCommit $SourceCommit
    } elseif ($includesWindows) {
        if ($SourceCommit -notmatch '^[0-9a-f]{40}$') {
            throw 'SourceCommit is required to validate Windows release artifacts.'
        }
        $record = Get-Content -Raw -LiteralPath (Join-Path $RepositoryRoot 'windows-signing\release-signing-certificate.txt')
        $thumbprintMatch = [regex]::Match($record, '(?im)^SHA-1 thumbprint:\s*([0-9A-F]{40})\s*$')
        if (-not $thumbprintMatch.Success) {
            throw 'The tracked Windows publisher thumbprint is missing or malformed.'
        }
        $expectedThumbprint = $thumbprintMatch.Groups[1].Value
        $binRoot = Join-Path $RepositoryRoot 'windows-client\build\bin'
        $expectedExecutables = @(
            'mobile-egress-admin.exe',
            'mobile-egress-client.exe',
            'mobile-egress-relay.exe',
            'mobile-egress-windows.exe',
            'MobileEgressSetup.exe'
        )
        foreach ($name in $expectedExecutables) {
            $path = Join-Path $binRoot $name
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                throw "Signed Windows executable is missing: $name"
            }
            $signature = Get-AuthenticodeSignature -LiteralPath $path
            if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $expectedThumbprint -or $null -eq $signature.TimeStamperCertificate) {
                throw "Windows signature validation failed for $name."
            }
        }

        $controllerVersionInfo = (Get-Item -LiteralPath (Join-Path $binRoot 'mobile-egress-windows.exe')).VersionInfo
        if ($controllerVersionInfo.FileVersionRaw -ne [version]"$Version.0") {
            throw 'The signed Windows controller metadata does not match the requested release.'
        }

        $manifestPath = Join-Path $binRoot 'release-manifest.json'
        $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
        $clientPath = Join-Path $binRoot 'mobile-egress-client.exe'
        $clientHash = (Get-FileHash -LiteralPath $clientPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($manifest.version -ne 2 -or $manifest.client.version -ne $Version -or $manifest.client.sha256 -cne $clientHash -or $manifest.client.signerThumbprint -cne $expectedThumbprint.ToLowerInvariant()) {
            throw 'The Windows release manifest does not match the requested release and signed Client.'
        }

        $zipSources = [ordered]@{}
        foreach ($name in $expectedExecutables) {
            $entryName = if ($name -eq 'MobileEgressSetup.exe') { $name } else { "payload/$name" }
            $zipSources[$entryName] = Join-Path $binRoot $name
        }
        $zipSources['payload/mobile-egress-code-signing.cer'] = Join-Path $RepositoryRoot 'windows-signing\mobile-egress-code-signing.cer'
        $zipSources['payload/release-manifest.json'] = $manifestPath
        $zipSources['payload/release-signing-certificate.txt'] = Join-Path $RepositoryRoot 'windows-signing\release-signing-certificate.txt'
        $zipSources['START-HERE.txt'] = Join-Path $RepositoryRoot 'windows-client\setup-start-here.txt'
        Assert-MobileEgressReleaseZipMatchesSources `
            -ZipPath (Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-windows-$Version.zip") `
            -ExpectedSources $zipSources

        if ((Get-MobileEgressWindowsDownloadName -Version $Version) -eq 'MobileEgressSetup.exe') {
            $packageRoot = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-windows-$Version"
            $installerPath = Join-Path $packageRoot 'MobileEgressSetup.exe'
            if ((Get-FileHash -LiteralPath $installerPath -Algorithm SHA256).Hash -cne (Get-FileHash -LiteralPath (Join-Path $binRoot 'MobileEgressSetup.exe') -Algorithm SHA256).Hash) {
                throw 'The downloadable installer differs from the verified signed setup.'
            }
            $payloadSources = [ordered]@{}
            foreach ($entry in $zipSources.GetEnumerator()) {
                if ($entry.Key.StartsWith('payload/')) { $payloadSources[$entry.Key.Substring(8)] = $entry.Value }
            }
            Assert-MobileEgressInstallerPayload -InstallerPath $installerPath -PayloadPath (Join-Path $packageRoot 'payload-verification.zip') -ExpectedSources $payloadSources
        }

        if ($Version -notmatch '^1\.1\.[0-6]$') {
            $clientRoot = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-windows-$Version"
            $clientSetup = Join-Path $clientRoot 'MobileEgressClientSetup.exe'
            $clientSources = [ordered]@{}
            foreach ($name in @('mobile-egress-client.exe', 'mobile-egress-client-app.exe', 'MobileEgressClientSetup.exe')) {
                $path = Join-Path $clientRoot $name
                $signature = Get-AuthenticodeSignature -LiteralPath $path
                if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $expectedThumbprint -or $null -eq $signature.TimeStamperCertificate) { throw "Client signature validation failed for $name." }
                if ($name -ne 'MobileEgressClientSetup.exe') { $clientSources[$name] = $path }
            }
            if ((Get-FileHash -LiteralPath $clientSources['mobile-egress-client.exe'] -Algorithm SHA256).Hash.ToLowerInvariant() -cne $clientHash) { throw 'Standalone and EC2 Client service artifacts must be identical.' }
            $clientSources['mobile-egress-code-signing.cer'] = Join-Path $RepositoryRoot 'windows-signing\mobile-egress-code-signing.cer'
            $clientSources['release-signing-certificate.txt'] = Join-Path $RepositoryRoot 'windows-signing\release-signing-certificate.txt'
            Assert-MobileEgressInstallerPayload -InstallerPath $clientSetup -PayloadPath (Join-Path $clientRoot 'payload-verification.zip') -ExpectedSources $clientSources
        }

    }

    if ($includesDesktop) {
        Invoke-MobileEgressRequiredPowerShellScript `
            -Path (Join-Path $PSScriptRoot 'release-desktop.ps1') `
            -Arguments @('-ReleaseVersion', $Version, '-SourceCommit', $SourceCommit, '-ValidateArtifacts') `
            -Description 'macOS Desktop release verification'
    }

    if ($resolvedComponents -contains 'Android') {
        $sdkRoot = Get-MobileEgressAndroidSdkRoot -RepositoryRoot $RepositoryRoot
        $apksignerDirectory = Get-ChildItem -LiteralPath (Join-Path $sdkRoot 'build-tools') -Directory |
            Where-Object { $_.Name -match '^35(\.|$)' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'apksigner.bat') -PathType Leaf) } |
            Sort-Object Name -Descending |
            Select-Object -First 1
        if ($null -eq $apksignerDirectory) {
            throw 'Android Build-Tools 35 apksigner is unavailable.'
        }
        $apkPath = Join-Path $RepositoryRoot "android\app\build\outputs\apk\release\$(Get-MobileEgressAndroidApkName -Version $Version)"
        $apkVerification = Invoke-MobileEgressNativeResult -FilePath (Join-Path $apksignerDirectory.FullName 'apksigner.bat') -Arguments @('verify', '--verbose', '--print-certs', $apkPath)
        if ($apkVerification.ExitCode -ne 0) {
            throw 'APK signature verification failed.'
        }
        $androidRecord = Get-Content -Raw -LiteralPath (Join-Path $RepositoryRoot 'android\release-signing-certificate.txt')
        $expectedAndroidMatch = [regex]::Match($androidRecord, '(?im)^SHA-256 fingerprint:\s*((?:[0-9A-F]{2}:){31}[0-9A-F]{2})\s*$')
        $actualAndroidMatch = [regex]::Match($apkVerification.Output, '(?im)^Signer #1 certificate SHA-256 digest:\s*([0-9a-f]{64})\s*$')
        if (-not $expectedAndroidMatch.Success -or -not $actualAndroidMatch.Success -or $expectedAndroidMatch.Groups[1].Value.Replace(':', '').ToLowerInvariant() -cne $actualAndroidMatch.Groups[1].Value.ToLowerInvariant()) {
            throw 'The APK signer does not match the tracked Android signing identity.'
        }
    }
}

function Invoke-MobileEgressRelease {
    param(
        [Parameter(Mandatory)]
        [string]$Version,
        [Parameter(Mandatory)]
        [string]$RepositoryRoot,
        [AllowEmptyCollection()]
        [string[]]$Components = @(),
        [switch]$PublishRelease
    )

    if ($Version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'ReleaseVersion must be a three-part semantic version such as 1.0.4.'
    }
    if (-not [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::Windows)) {
        throw 'The signed Inevitable Mobile Relay release workflow must run on the Windows publisher workstation.'
    }

    Import-MobileEgressReleaseEnvironment
    $tag = "v$Version"
    $resolvedComponents = @(Resolve-MobileEgressReleaseComponents -Components $Components)
    Assert-MobileEgressApprovedReleaseScope -Version $Version -Components $resolvedComponents
    $includesDesktop = $resolvedComponents -contains 'Desktop'
    $includesWindows = $includesDesktop -or ($resolvedComponents -contains 'Windows')
    $includesAndroid = $resolvedComponents -contains 'Android'

    $status = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'status', '--porcelain') -Description 'Git worktree check'
    if (-not [string]::IsNullOrWhiteSpace($status)) {
        throw 'The release requires a clean worktree. Commit the intended source and version changes first.'
    }
    $branch = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'branch', '--show-current') -Description 'Git branch check'
    if ($branch.Trim() -ne 'main') {
        throw 'The release must run from main.'
    }
    $head = (Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'rev-parse', 'HEAD') -Description 'Git commit lookup').Trim()

    $remoteMain = ''
    if ($PublishRelease) {
        $null = Invoke-MobileEgressNativeCommand -FilePath 'gh' -Arguments @('auth', 'status') -Description 'GitHub authentication'
        $remote = (Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'remote', 'get-url', 'origin') -Description 'Git origin lookup').Trim()
        if ($remote -notmatch '(?i)(?:github\.com[:/])cbjjensen/mobile-egress(?:\.git)?$') {
            throw 'Git origin is not cbjjensen/mobile-egress.'
        }
        $null = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'fetch', 'origin', 'main', '--tags') -Description 'Git remote refresh'
        $remoteMain = (Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'rev-parse', 'origin/main') -Description 'Remote main lookup').Trim()
        $ancestor = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'merge-base', '--is-ancestor', $remoteMain, $head)
        if ($ancestor.ExitCode -ne 0) {
            throw 'Local main does not contain origin/main. Reconcile the branch before release.'
        }
    }

    if ($includesAndroid) {
        $androidBuild = Get-Content -Raw -LiteralPath (Join-Path $RepositoryRoot 'android\app\build.gradle.kts')
        $maximumPriorVersionCode = Get-MobileEgressMaximumTaggedAndroidVersionCode -RepositoryRoot $RepositoryRoot -ExcludedTag $tag
        Assert-MobileEgressAndroidReleaseVersion `
            -BuildFileContent $androidBuild `
            -ExpectedVersion $Version `
            -MaximumPriorVersionCode $maximumPriorVersionCode
    }

    $localTagResult = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'rev-list', '-n', '1', $tag)
    $localTagCommit = if ($localTagResult.ExitCode -eq 0) { $localTagResult.Output.Trim() } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($localTagCommit) -and $localTagCommit -ne $head) {
        throw "$tag already identifies a different commit and must never be moved."
    }

    $remoteTagCommit = ''
    if ($PublishRelease) {
        $remoteTagResult = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'ls-remote', 'origin', "refs/tags/$tag^{}")
        if ($remoteTagResult.ExitCode -ne 0) {
            throw "Remote tag lookup failed.`n$($remoteTagResult.Output)"
        }
        if (-not [string]::IsNullOrWhiteSpace($remoteTagResult.Output)) {
            $remoteTagCommit = ($remoteTagResult.Output -split "`t")[0]
        }
        if (-not [string]::IsNullOrWhiteSpace($remoteTagCommit) -and $remoteTagCommit -ne $head) {
            throw "$tag already identifies a different remote commit and must never be moved."
        }
    }

    $resumeArtifacts = -not [string]::IsNullOrWhiteSpace($localTagCommit) -or -not [string]::IsNullOrWhiteSpace($remoteTagCommit)
    Assert-MobileEgressCurrentReleaseBuildVersion -Version $Version -FrozenResume:$resumeArtifacts
    $artifactDefinitions = @(Get-MobileEgressReleaseArtifactDefinitions -RepositoryRoot $RepositoryRoot -Version $Version -Components $resolvedComponents)
    if ($resumeArtifacts) {
        $missingResumeArtifacts = @($artifactDefinitions | Where-Object { -not (Test-Path -LiteralPath $_.Path -PathType Leaf) })
        if ($missingResumeArtifacts.Count -ne 0) {
            throw "$tag already exists, but the local signed artifacts are unavailable. Restore the exact artifacts; never rebuild or replace a tagged release."
        }
    }

    $windowsSigningScript = Join-Path $PSScriptRoot 'setup-windows-signing.ps1'
    $androidReleaseScript = Join-Path $PSScriptRoot 'release-android.ps1'
    $desktopReleaseScript = Join-Path $PSScriptRoot 'release-desktop.ps1'
    $windowsBuildScript = Join-Path $PSScriptRoot (Get-MobileEgressWindowsBuildScriptName -Version $Version)
    if ($includesWindows) {
        Invoke-MobileEgressRequiredPowerShellScript -Path $windowsSigningScript -Arguments @('-ValidateOnly') -Description 'Windows publisher validation'
    }
    if ($includesAndroid) {
        Invoke-MobileEgressRequiredPowerShellScript -Path $androidReleaseScript -Arguments @('-ValidateOnly') -Description 'Android signing validation'
    }
    $gateComponents = @(Get-MobileEgressReleaseGateComponents -Components $resolvedComponents)
    Invoke-MobileEgressComponentGate -Path (Join-Path $PSScriptRoot 'test-all.ps1') -Components $gateComponents

    if (-not $resumeArtifacts) {
        if ($includesDesktop) {
            $windowsZip = if ([version]$Version -ge [version]'2.0.0') { Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-windows-$Version" } else { Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-windows-$Version.zip" }
            $macName = if ([version]$Version -ge [version]'2.0.0') { Get-MobileEgressClientMacPackageName -Version $Version } else { "mobile-egress-macos-$Version-arm64.pkg" }
            $macPkg = Join-Path $RepositoryRoot "windows-client\build\release\$macName"
            $macRecord = Join-Path $RepositoryRoot ('windows-client\build\release\' + $macName.Replace('.pkg', '.verification.json'))
            $existingDesktopOutput = @(@($windowsZip, $macPkg, $macRecord) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
            if ($existingDesktopOutput.Count -ne 0) {
                throw "Unsigned release state is ambiguous because $($existingDesktopOutput[0]) already exists. Do not overwrite it automatically."
            }
            Invoke-MobileEgressRequiredPowerShellScript `
                -Path $desktopReleaseScript `
                -Arguments @('-ReleaseVersion', $Version, '-SourceCommit', $head, '-BuildArtifacts') `
                -Description 'Coupled Windows and macOS Desktop release'
        } elseif ($includesWindows) {
            $windowsZip = if ([version]$Version -ge [version]'2.0.0') { Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-client-windows-$Version" } else { Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-windows-$Version.zip" }
            if (Test-Path -LiteralPath $windowsZip) {
                throw "Unsigned release state is ambiguous because $windowsZip already exists. Do not overwrite it automatically."
            }
            Invoke-MobileEgressRequiredPowerShellScript `
                -Path $windowsBuildScript `
                -Arguments @('-ReleaseVersion', $Version) `
                -Description 'Signed Windows release'
        }

        if ($includesAndroid) {
            $invokeAndroid = {
                $result = Invoke-MobileEgressPowerShellScript -Path $androidReleaseScript
                if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
                    Write-Host $result.Output
                }
                return $result
            }
            Invoke-MobileEgressAndroidRelease `
                -InvokeRelease $invokeAndroid `
                -ShowDaemonStatus {
                    $result = Invoke-MobileEgressNativeResult -FilePath (Join-Path $RepositoryRoot 'android\gradlew.bat') -Arguments @('--status')
                    if (-not [string]::IsNullOrWhiteSpace($result.Output)) { Write-Host $result.Output }
                } `
                -StopDaemons {
                    $result = Invoke-MobileEgressNativeResult -FilePath (Join-Path $RepositoryRoot 'android\gradlew.bat') -Arguments @('--stop')
                    if (-not [string]::IsNullOrWhiteSpace($result.Output)) { Write-Host $result.Output }
                    if ($result.ExitCode -ne 0) { throw 'Stopping Gradle daemons failed.' }
                }
        }
    }

    Assert-MobileEgressReleaseArtifacts -RepositoryRoot $RepositoryRoot -Version $Version -Components $resolvedComponents -SourceCommit $head
    $artifacts = Get-MobileEgressReleaseArtifacts -RepositoryRoot $RepositoryRoot -Version $Version -Components $resolvedComponents
    $freezeRecordPath = Join-Path $RepositoryRoot "windows-client\build\release\mobile-egress-$Version.freeze.json"
    Assert-MobileEgressReleaseFreezeRecord `
        -Path $freezeRecordPath `
        -Tag $tag `
        -SourceCommit $head `
        -Components $resolvedComponents `
        -Artifacts $artifacts `
        -CreateIfMissing:(-not $resumeArtifacts)
    foreach ($artifact in $artifacts) {
        Write-Host "$($artifact.Digest)  $($artifact.Name)"
    }
    $localTagCommit = Ensure-MobileEgressLocalReleaseTag -Tag $tag -HeadCommit $head -GetTagCommit {
        $result = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'rev-list', '-n', '1', $tag)
        if ($result.ExitCode -eq 0) { return $result.Output.Trim() }
        return ''
    } -CreateTag {
        param($TagToCreate)
        $null = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'tag', '-a', $TagToCreate, $head, '-m', "$(Get-MobileEgressReleaseDisplayName -Version $Version) $Version") -Description 'Creating local release tag'
    }
    if (-not $PublishRelease) {
        Write-Host "Signed $tag artifacts are verified and frozen at $head locally. Re-run with -Publish after explicit publication approval."
        return
    }

    if ($remoteMain -ne $head) {
        $null = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'push', 'origin', 'main') -Description 'Pushing main'
    }

    $remoteTagResult = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'ls-remote', 'origin', "refs/tags/$tag^{}")
    $remoteTagCommit = if ($remoteTagResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($remoteTagResult.Output)) { ($remoteTagResult.Output -split "`t")[0] } else { '' }
    if ([string]::IsNullOrWhiteSpace($remoteTagCommit)) {
        $null = Invoke-MobileEgressNativeCommand -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'push', 'origin', $tag) -Description 'Pushing release tag'
        $remoteTagResult = Invoke-MobileEgressNativeResult -FilePath 'git' -Arguments @('-C', $RepositoryRoot, 'ls-remote', 'origin', "refs/tags/$tag^{}")
        $remoteTagCommit = if ($remoteTagResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($remoteTagResult.Output)) { ($remoteTagResult.Output -split "`t")[0] } else { '' }
    }
    if ($localTagCommit -ne $head -or $remoteTagCommit -ne $head) {
        throw 'The checkout, local release tag, and remote release tag do not identify the same commit.'
    }

    $release = Get-MobileEgressGitHubRelease -Tag $tag
    if ($null -eq $release) {
        $null = Invoke-MobileEgressNativeCommand -FilePath 'gh' -Arguments @(
            'release', 'create', $tag,
            '--repo', 'cbjjensen/mobile-egress',
            '--verify-tag', '--draft',
            '--title', "$(Get-MobileEgressReleaseDisplayName -Version $Version) $Version",
            '--generate-notes'
        ) -Description 'Creating GitHub draft release'
        $release = Get-MobileEgressGitHubRelease -Tag $tag
    }

    $getAssets = {
        $current = Get-MobileEgressGitHubRelease -Tag $tag
        return @($current.assets)
    }
    if (-not $release.isDraft) {
        Sync-MobileEgressDraftAssets -Artifacts $artifacts -GetAssets $getAssets -StartUploadAsset {
            throw 'Published release assets are immutable and cannot be uploaded or replaced.'
        } -WaitUploadAsset {
            param($Upload)
        }
        $publishedReleases = @(Get-MobileEgressGitHubReleases)
        Sync-MobileEgressReleaseDownloadNotes `
            -CurrentTag $tag `
            -Version $Version `
            -ReleasedArtifacts $artifacts `
            -CurrentBody $release.body `
            -PublishedReleases $publishedReleases `
            -UpdateReleaseBody {
                param($Body)
                Set-MobileEgressGitHubReleaseBody -Tag $tag -Body $Body
            }
        Write-Host "$tag is already published with the verified artifacts: $($release.url)"
        return
    }

    Sync-MobileEgressDraftAssets -Artifacts $artifacts -GetAssets $getAssets -StartUploadAsset {
        param($Artifact)
        return Start-ThreadJob -ArgumentList @($tag, $Artifact.Path, $Artifact.Name) -ScriptBlock {
            param($UploadTag, $UploadPath, $ArtifactName)

            $output = @(& gh release upload $UploadTag $UploadPath --repo cbjjensen/mobile-egress 2>&1)
            return [pscustomobject]@{
                ArtifactName = $ArtifactName
                ExitCode = $LASTEXITCODE
                Output = ($output | Out-String).Trim()
            }
        }
    } -WaitUploadAsset {
        param($Upload)

        $result = Receive-Job -Job $Upload.Operation -Wait -AutoRemoveJob
        if ($result.ExitCode -ne 0) {
            throw "Uploading $($Upload.Artifact.Name) failed.`n$($result.Output)"
        }
    }
    $release = Get-MobileEgressGitHubRelease -Tag $tag
    $publishedReleases = @(Get-MobileEgressGitHubReleases)
    Sync-MobileEgressReleaseDownloadNotes `
        -CurrentTag $tag `
        -Version $Version `
        -ReleasedArtifacts $artifacts `
        -CurrentBody $release.body `
        -PublishedReleases $publishedReleases `
        -UpdateReleaseBody {
            param($Body)
            Set-MobileEgressGitHubReleaseBody -Tag $tag -Body $Body
        }
    $null = Invoke-MobileEgressNativeCommand -FilePath 'gh' -Arguments @(
        'release', 'edit', $tag,
        '--repo', 'cbjjensen/mobile-egress',
        '--draft=false', '--prerelease'
    ) -Description 'Publishing GitHub prerelease'

    $published = Get-MobileEgressGitHubRelease -Tag $tag
    if ($published.isDraft -or -not $published.isPrerelease) {
        throw 'GitHub release publication verification failed.'
    }
    Sync-MobileEgressDraftAssets -Artifacts $artifacts -GetAssets $getAssets -StartUploadAsset {
        throw 'Published release assets are immutable and cannot be uploaded or replaced.'
    } -WaitUploadAsset {
        param($Upload)
    }
    Write-Host "Published verified prerelease: $($published.url)"
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}
if ([string]::IsNullOrWhiteSpace($ReleaseVersion)) {
    throw 'ReleaseVersion is required. Example: .\scripts\release-all.ps1 -ReleaseVersion 1.0.4'
}

Invoke-MobileEgressRelease -Version $ReleaseVersion -RepositoryRoot $repositoryRoot -Components $Components -PublishRelease:$Publish
