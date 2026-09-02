#requires -Version 5.1
<#
.SYNOPSIS
  Installs a current-user ARM64 Windows rebuild toolset from official vendor sources.

.NOTES
  Run from Windows PowerShell 5.1 on Windows 11 ARM64:
    Set-ExecutionPolicy -Scope Process Bypass -Force
    .\Install-Arm64-RebuildApps.ps1

  Adobe Acrobat Reader does not currently have a native Windows ARM64 build.
  By default this script skips Reader rather than silently installing x64 under emulation.
  Use -AllowAdobeX64Emulation if you want the official Adobe x64 build.
#>

[CmdletBinding()]
param(
    [switch]$AllowAdobeX64Emulation,
    [switch]$KeepDownloads
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$DownloadRoot = Join-Path $env:TEMP ('arm64-rebuild-' + [guid]::NewGuid().ToString('N'))
$LogFile = Join-Path ([Environment]::GetFolderPath('Desktop')) 'arm64-rebuild-install.log'
New-Item -ItemType Directory -Path $DownloadRoot -Force | Out-Null
Start-Transcript -Path $LogFile -Append | Out-Null

function Write-Step([string]$Message) {
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Assert-Arm64Windows {
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        throw 'This script must be run on Windows.'
    }
    $arch = $env:PROCESSOR_ARCHITECTURE
    # Native ARM64
    if ($arch -eq 'ARM64') {
        Write-Host "ARM64 Windows detected" -ForegroundColor Green
        return
    }
    throw "This script requires ARM64 Windows. Detected architecture: $arch"
}

function Invoke-OfficialDownload {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile
    )
    Write-Host "Downloading: $Uri"
    Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $OutFile
    if (-not (Test-Path $OutFile) -or (Get-Item $OutFile).Length -lt 1KB) {
        throw "Download failed or was unexpectedly small: $OutFile"
    }
}

function Assert-SignedFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string[]]$AllowedPublishers
    )
    $sig = Get-AuthenticodeSignature -FilePath $Path
    if ($sig.Status -ne 'Valid') {
        throw ("Invalid or missing Authenticode signature on {0}. Status: {1}" -f $Path, $sig.Status)
    }
    $subject = $sig.SignerCertificate.Subject
    if (-not ($AllowedPublishers | Where-Object { $subject -like "*$_*" })) {
        throw ("Unexpected publisher for {0}: {1}" -f $Path, $subject)
    }

    Write-Host ("Verified publisher: {0}" -f $subject) -ForegroundColor DarkGreen
}

function Add-UserPath {
    param([Parameter(Mandatory)][string]$Directory)
    $current = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @($current -split ';' | Where-Object { $_ })
    if ($parts -notcontains $Directory) {
        [Environment]::SetEnvironmentVariable('Path', (($parts + $Directory) -join ';'), 'User')
    }
    if (($env:Path -split ';') -notcontains $Directory) {
        $env:Path = "$Directory;$env:Path"
    }
}

function Install-Exe {
    param([string]$Path, [string[]]$Arguments, [string[]]$AllowedPublishers)
    Assert-SignedFile -Path $Path -AllowedPublishers $AllowedPublishers
    $p = Start-Process -FilePath $Path -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -notin 0, 1641, 3010) { throw "Installer failed with exit code $($p.ExitCode): $Path" }
}

function Get-GitHubLatestAsset {
    param([string]$Repository, [string]$AssetRegex)
    $headers = @{ 'User-Agent' = 'Michael-ARM64-Rebuild-Script'; 'Accept' = 'application/vnd.github+json' }
    $release = Invoke-RestMethod -Headers $headers -Uri "https://api.github.com/repos/$Repository/releases/latest"
    $asset = @($release.assets | Where-Object { $_.name -match $AssetRegex }) | Select-Object -First 1
    if (-not $asset) { throw "No matching ARM64 asset found in $Repository latest release: $AssetRegex" }
    return $asset
}

function Install-Copilot {
    Write-Step 'Microsoft Copilot'
    $file = Join-Path $DownloadRoot 'M365CopilotDesktopInstaller.exe'
    Invoke-OfficialDownload -Uri 'https://go.microsoft.com/fwlink/?linkid=2325486' -OutFile $file
    Install-Exe -Path $file -Arguments @('--quiet', '--start', '-p') -AllowedPublishers @('Microsoft Corporation')
}

function Install-Chrome {
    Write-Step 'Google Chrome ARM64'
    $file = Join-Path $DownloadRoot 'GoogleChromeStandaloneEnterprise_Arm64.msi'
    Invoke-OfficialDownload -Uri 'https://dl.google.com/chrome/install/GoogleChromeStandaloneEnterprise_Arm64.msi' -OutFile $file
    Assert-SignedFile -Path $file -AllowedPublishers @('Google LLC')
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$file`"", '/qn', '/norestart', 'MSIINSTALLPERUSER=1', 'ALLUSERS=2') -Wait -PassThru
    if ($p.ExitCode -notin 0, 1641, 3010) { throw "Chrome MSI failed with exit code $($p.ExitCode). The enterprise MSI may require elevation on some managed PCs." }
}

function Install-VSCode {
    Write-Step 'Visual Studio Code ARM64, current user'
    $file = Join-Path $DownloadRoot 'VSCodeUserSetup-arm64.exe'
    Invoke-OfficialDownload -Uri 'https://update.code.visualstudio.com/latest/win32-arm64-user/stable' -OutFile $file
    Install-Exe -Path $file -Arguments @('/VERYSILENT', '/NORESTART', '/MERGETASKS=!runcode,addcontextmenufiles,addcontextmenufolders,addtopath') -AllowedPublishers @('Microsoft Corporation')
}

function Install-Node {
    Write-Step 'Node.js LTS ARM64, current user portable install'
    $index = Invoke-WebRequest -UseBasicParsing -Uri 'https://nodejs.org/download/release/latest-v24.x/'
    $match = [regex]::Match($index.Content, 'node-v(?<version>[0-9.]+)-win-arm64\.zip')
    if (-not $match.Success) { throw 'Unable to resolve the latest Node.js v24 LTS ARM64 ZIP.' }
    $version = $match.Groups['version'].Value
    $zip = Join-Path $DownloadRoot "node-v$version-win-arm64.zip"
    Invoke-OfficialDownload -Uri "https://nodejs.org/download/release/latest-v24.x/node-v$version-win-arm64.zip" -OutFile $zip
    $destination = Join-Path $env:LOCALAPPDATA 'Programs\nodejs-arm64'
    if (Test-Path $destination) { Remove-Item $destination -Recurse -Force }
    $expanded = Join-Path $DownloadRoot 'node-expanded'
    Expand-Archive -Path $zip -DestinationPath $expanded -Force
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    Copy-Item -Path (Join-Path $expanded "node-v$version-win-arm64\*") -Destination $destination -Recurse -Force
    Add-UserPath $destination
    $npmPrefix = Join-Path $env:LOCALAPPDATA 'npm'
    New-Item -ItemType Directory -Path $npmPrefix -Force | Out-Null
    & (Join-Path $destination 'npm.cmd') config set prefix $npmPrefix
    Add-UserPath $npmPrefix
}

function Install-GitHubCopilotCli {
    Write-Step 'GitHub Copilot CLI via official npm package'
    $npm = Join-Path $env:LOCALAPPDATA 'Programs\nodejs-arm64\npm.cmd'
    if (-not (Test-Path $npm)) { throw 'npm was not found after installing Node.js.' }
    & $npm install --global '@github/copilot'
    if ($LASTEXITCODE -ne 0) { throw "GitHub Copilot CLI installation failed with exit code $LASTEXITCODE" }
}

function Install-PaintDotNet {
    Write-Step 'Paint.NET ARM64'
    $asset = Get-GitHubLatestAsset -Repository 'paintdotnet/release' -AssetRegex '(?i)install.*arm64.*\.zip$|arm64.*install.*\.zip$'
    $zip = Join-Path $DownloadRoot $asset.name
    Invoke-OfficialDownload -Uri $asset.browser_download_url -OutFile $zip
    $expanded = Join-Path $DownloadRoot 'paintdotnet'
    Expand-Archive -Path $zip -DestinationPath $expanded -Force
    $installer = Get-ChildItem $expanded -Recurse -File | Where-Object { $_.Extension -eq '.exe' -and $_.Name -match '(?i)install|setup' } | Select-Object -First 1
    if (-not $installer) { throw 'Paint.NET ARM64 installer was not found in the downloaded archive.' }
    Install-Exe -Path $installer.FullName -Arguments @('/auto', 'CHECKFORUPDATES=1', 'DESKTOPSHORTCUT=0') -AllowedPublishers @('dotPDN LLC', 'Rick Brewster')
}

function Install-PowerShell7 {
    Write-Step 'PowerShell 7 ARM64, current user portable install'
    $asset = Get-GitHubLatestAsset -Repository 'PowerShell/PowerShell' -AssetRegex '^PowerShell-.*-win-arm64\.zip$'
    $zip = Join-Path $DownloadRoot $asset.name
    Invoke-OfficialDownload -Uri $asset.browser_download_url -OutFile $zip
    $destination = Join-Path $env:LOCALAPPDATA 'Programs\PowerShell\7-arm64'
    if (Test-Path $destination) { Remove-Item $destination -Recurse -Force }
    Expand-Archive -Path $zip -DestinationPath $destination -Force
    Add-UserPath $destination
}

function Install-AdobeReader {
    Write-Step 'Adobe Acrobat Reader'
    if (-not $AllowAdobeX64Emulation) {
        Write-Warning 'Skipped. Adobe does not publish a native Windows ARM64 Acrobat Reader build. Re-run with -AllowAdobeX64Emulation to install the official x64 build under Windows emulation.'
        return
    }
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        throw 'Adobe x64 emulation was requested, but winget is unavailable. Install App Installer from Microsoft first.'
    }
    Write-Warning 'Installing Adobe Acrobat Reader x64 under Windows ARM emulation. This is not a native ARM64 binary.'
    & winget.exe install --id Adobe.Acrobat.Reader.64-bit --exact --source winget --scope machine --accept-package-agreements --accept-source-agreements --silent
    if ($LASTEXITCODE -ne 0) { throw "Adobe Reader installation failed with exit code $LASTEXITCODE. Adobe may require machine-wide installation on this build." }
}

try {
    Assert-Arm64Windows
    Write-Host 'ARM64 Windows confirmed. Installing apps from official vendor sources.' -ForegroundColor Green

    $steps = @(
        @{ Name = 'Microsoft Copilot'; Action = ${function:Install-Copilot} },
        @{ Name = 'Google Chrome'; Action = ${function:Install-Chrome} },
        @{ Name = 'Visual Studio Code'; Action = ${function:Install-VSCode} },
        @{ Name = 'Node.js'; Action = ${function:Install-Node} },
        @{ Name = 'GitHub Copilot CLI'; Action = ${function:Install-GitHubCopilotCli} },
        @{ Name = 'Paint.NET'; Action = ${function:Install-PaintDotNet} },
        @{ Name = 'PowerShell 7'; Action = ${function:Install-PowerShell7} },
        @{ Name = 'Adobe Acrobat Reader'; Action = ${function:Install-AdobeReader} }
    )

    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($step in $steps) {
        try { & $step.Action }
        catch {
            $name = $step.Name
            $failures.Add("${name}: $($_.Exception.Message)")
            Write-Error -ErrorAction Continue "$name failed: $($_.Exception.Message)"
        }
    }

    Write-Host "`nInstall run complete. Open a new terminal so updated user PATH entries are inherited." -ForegroundColor Green
    if ($failures.Count) {
        Write-Warning "Some installs did not complete:`n - $($failures -join "`n - ")"
        exit 1
    }
}
finally {
    if (-not $KeepDownloads -and (Test-Path $DownloadRoot)) {
        Remove-Item $DownloadRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    Stop-Transcript -ErrorAction SilentlyContinue | Out-Null
    Write-Host "Log: $LogFile"
}
