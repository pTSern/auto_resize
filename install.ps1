# install.ps1 - Automated Installer for auto_resize CLI tool
$ErrorActionPreference = "Stop"

function Refresh-SessionPath {
    $machinePath = [System.Environment]::GetEnvironmentVariable("Path", "Machine")
    $userPath = [System.Environment]::GetEnvironmentVariable("Path", "User")
    $parts = @($machinePath, $userPath) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $env:Path = ($parts -join ";")
}

function Broadcast-EnvironmentChange {
    try {
        if (-not ("AutoResize.Win32Env" -as [type])) {
            Add-Type -Namespace "AutoResize" -Name "Win32Env" -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Auto)]
public static extern System.IntPtr SendMessageTimeout(
    System.IntPtr hWnd, uint Msg, System.UIntPtr wParam, string lParam,
    uint fuFlags, uint uTimeout, out System.UIntPtr lpdwResult);
"@
        }
        $result = [System.UIntPtr]::Zero
        [void][AutoResize.Win32Env]::SendMessageTimeout(
            [IntPtr]0xffff, 0x001a, [UIntPtr]::Zero, "Environment", 0x0002, 5000, [ref]$result
        )
    } catch {}
}

function Ensure-DirectoryInPath {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [ValidateSet("Machine", "User")][string]$Scope = "User"
    )
    if (-not (Test-Path -LiteralPath $Directory)) { return }

    $normalizedTarget = $Directory.TrimEnd('\')

    # Ensure present in current session PATH
    $sessionEntries = @($env:Path -split ';' | Where-Object { $_ } | ForEach-Object { $_.Trim().TrimEnd('\') })
    if ($sessionEntries -notcontains $normalizedTarget) {
        $env:Path = "$env:Path;$Directory"
    }

    # Ensure present in persistent PATH
    try {
        $existing = [System.Environment]::GetEnvironmentVariable("Path", $Scope)
        $entries = @($existing -split ';' | Where-Object { $_ } | ForEach-Object { $_.Trim().TrimEnd('\') })
        if ($entries -notcontains $normalizedTarget) {
            $newPath = if ([string]::IsNullOrWhiteSpace($existing)) { $Directory } else { "$($existing.TrimEnd(';'));$Directory" }
            [System.Environment]::SetEnvironmentVariable("Path", $newPath, $Scope)
            Broadcast-EnvironmentChange
        }
    } catch {
        Write-Host "Warning: Could not persist '$Directory' to $Scope PATH: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Test-DirectoryWritable {
    param([string]$Directory)
    if ([string]::IsNullOrWhiteSpace($Directory) -or -not (Test-Path -LiteralPath $Directory)) {
        return $false
    }
    $probePath = Join-Path $Directory (".auto_resize_write_test_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    try {
        [System.IO.File]::WriteAllText($probePath, "")
        Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Test-GitAvailable {
    param([bool]$IsAdmin = $false)

    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if (-not $gitCmd) {
        $candidateDirs = @()
        if ($env:ProgramFiles) { $candidateDirs += (Join-Path $env:ProgramFiles "Git\cmd") }
        if (${env:ProgramFiles(x86)}) { $candidateDirs += (Join-Path ${env:ProgramFiles(x86)} "Git\cmd") }
        if ($env:LOCALAPPDATA) { $candidateDirs += (Join-Path $env:LOCALAPPDATA "Programs\Git\cmd") }
        foreach ($dir in $candidateDirs) {
            if ($dir -and (Test-Path (Join-Path $dir "git.exe"))) {
                $inProgramFiles = ($env:ProgramFiles -and $dir -like "$env:ProgramFiles*") -or (${env:ProgramFiles(x86)} -and $dir -like "${env:ProgramFiles(x86)}*")
                $scope = if ($IsAdmin -and $inProgramFiles) { "Machine" } else { "User" }
                Ensure-DirectoryInPath -Directory $dir -Scope $scope
                $gitCmd = Get-Command git -ErrorAction SilentlyContinue
                if ($gitCmd) { break }
            }
        }
    }

    if (-not $gitCmd) { return $false }

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $gitOutput = @(& git --version 2>$null)
        $gitExit = $LASTEXITCODE
        $gitVersion = $gitOutput | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") } | Select-Object -First 1
        return ($gitExit -eq 0 -and -not [string]::IsNullOrWhiteSpace("$gitVersion"))
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

function Get-GlobalNpmPrefix {
    param([string]$NpmCommand = "npm")

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $prefixOut = @(& $NpmCommand prefix -g 2>$null)
        $prefixExit = $LASTEXITCODE
        $rawPrefix = $prefixOut | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") } | Select-Object -First 1
        if ($prefixExit -eq 0 -and -not [string]::IsNullOrWhiteSpace("$rawPrefix")) {
            return "$rawPrefix".Trim()
        }

        $configOut = @(& $NpmCommand config get prefix 2>$null)
        $configExit = $LASTEXITCODE
        $rawPrefix = $configOut | Where-Object { -not [string]::IsNullOrWhiteSpace("$_") } | Select-Object -First 1
        if ($configExit -eq 0 -and -not [string]::IsNullOrWhiteSpace("$rawPrefix")) {
            return "$rawPrefix".Trim()
        }
    } catch {} finally {
        $ErrorActionPreference = $prevEap
    }
    return $null
}

function Remove-DirectoryForce {
    param([Parameter(Mandatory = $true)][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $existing = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $existing) { return }

    if ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        cmd /c "rmdir `"$Path`"" 2>$null
        return
    }

    try {
        Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.Attributes = 'Normal' } catch {}
        }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    } catch {}
    if (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue) {
        cmd /c "rmdir /s /q `"$Path`"" 2>$null
    }
}

function Get-AutoResizeInstallLocations {
    param([string]$PrimaryPrefix = $null)

    $rawDirs = @()
    if (-not [string]::IsNullOrWhiteSpace($PrimaryPrefix)) { $rawDirs += $PrimaryPrefix }
    if ($env:APPDATA) { $rawDirs += (Join-Path $env:APPDATA "npm") }
    if ($env:ProgramFiles) { $rawDirs += (Join-Path $env:ProgramFiles "nodejs") }
    if (${env:ProgramFiles(x86)}) { $rawDirs += (Join-Path ${env:ProgramFiles(x86)} "nodejs") }
    if ($env:NVM_SYMLINK) { $rawDirs += $env:NVM_SYMLINK }
    if ($env:NVM_HOME -and (Test-Path -LiteralPath $env:NVM_HOME)) {
        Get-ChildItem -LiteralPath $env:NVM_HOME -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $rawDirs += $_.FullName
        }
    }

    $pathEnvParts = @(
        ([System.Environment]::GetEnvironmentVariable("Path", "Machine") -split ';'),
        ([System.Environment]::GetEnvironmentVariable("Path", "User") -split ';'),
        ($env:Path -split ';')
    )
    foreach ($entry in $pathEnvParts) {
        if (-not [string]::IsNullOrWhiteSpace($entry)) {
            $rawDirs += $entry.Trim()
        }
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $locations = @()
    $shimNames = @("auto-resize", "auto_resize", "rs", "srs", "rss", "rsh", "rsi")
    $shimExts = @("", ".cmd", ".ps1", ".bat")

    foreach ($d in $rawDirs) {
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        $cleanDir = $d.Trim().Trim('"').TrimEnd('\')
        if ([string]::IsNullOrWhiteSpace($cleanDir)) { continue }
        if (-not $seen.Add($cleanDir)) { continue }
        if (-not (Test-Path -LiteralPath $cleanDir)) { continue }

        $pkgPath = Join-Path $cleanDir "node_modules\auto-resize-video"
        $hasPkg = [bool](Get-Item -LiteralPath $pkgPath -Force -ErrorAction SilentlyContinue)
        $hasMatchingShim = $false

        if (-not $hasPkg) {
            foreach ($name in $shimNames) {
                foreach ($ext in $shimExts) {
                    $shimFile = Join-Path $cleanDir "$name$ext"
                    $item = Get-Item -LiteralPath $shimFile -Force -ErrorAction SilentlyContinue
                    if ($null -eq $item -or $item.PSIsContainer) { continue }
                    $content = Get-Content -LiteralPath $shimFile -Raw -ErrorAction SilentlyContinue
                    if ($content -and ($content -match 'auto-resize-video')) {
                        $hasMatchingShim = $true
                        break
                    }
                }
                if ($hasMatchingShim) { break }
            }
        }

        if ($hasPkg -or $hasMatchingShim) {
            $locations += $cleanDir
        }
    }

    return $locations
}

function Remove-AutoResizeFromDirectory {
    param([Parameter(Mandatory = $true)][string]$Directory)
    if ([string]::IsNullOrWhiteSpace($Directory) -or -not (Test-Path -LiteralPath $Directory)) {
        return
    }

    $pkgDir = Join-Path $Directory "node_modules\auto-resize-video"
    $pkgItem = Get-Item -LiteralPath $pkgDir -Force -ErrorAction SilentlyContinue
    $hadPkg = ($null -ne $pkgItem)
    if ($hadPkg) {
        Write-Host "Cleaning previous auto-resize-video package in $Directory..." -ForegroundColor Gray
        Remove-DirectoryForce -Path $pkgDir
    }

    $shimNames = @("auto-resize", "auto_resize", "rs", "srs", "rss", "rsh", "rsi")
    $shimExts = @("", ".cmd", ".ps1", ".bat")
    foreach ($name in $shimNames) {
        foreach ($ext in $shimExts) {
            $shimFile = Join-Path $Directory "$name$ext"
            $item = Get-Item -LiteralPath $shimFile -Force -ErrorAction SilentlyContinue
            if ($null -eq $item -or $item.PSIsContainer) { continue }

            $shouldRemove = $hadPkg
            if (-not $shouldRemove) {
                $content = Get-Content -LiteralPath $shimFile -Raw -ErrorAction SilentlyContinue
                if ($content -and ($content -match 'auto-resize-video')) {
                    $shouldRemove = $true
                }
            }

            if ($shouldRemove) {
                try {
                    $item.Attributes = 'Normal'
                    Remove-Item -LiteralPath $shimFile -Force -ErrorAction Stop
                } catch {
                    Write-Host "Warning: Could not remove stale shim '$shimFile': $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
        }
    }
}

function Install-GitGlobally {
    param([bool]$IsAdmin = $false)

    Write-Host "Git was not found. Attempting to install Git as a global command..." -ForegroundColor Yellow

    # Method 1: Install via winget if available
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        try {
            Write-Host "Installing Git via winget..." -ForegroundColor Yellow
            $wingetScope = if ($IsAdmin) { "machine" } else { "user" }
            $wingetArgs = @(
                "install", "--id", "Git.Git", "-e", "--source", "winget",
                "--scope", $wingetScope, "--silent",
                "--accept-package-agreements", "--accept-source-agreements"
            )
            $wingetProc = Start-Process winget -ArgumentList $wingetArgs -Wait -PassThru -NoNewWindow
            if ($wingetProc.ExitCode -eq 0) {
                Refresh-SessionPath
                if (Test-GitAvailable -IsAdmin $IsAdmin) {
                    return $true
                }
            } else {
                Write-Host "winget Git install exited with code $($wingetProc.ExitCode). Trying direct official installer..." -ForegroundColor Yellow
            }
        } catch {
            Write-Host "winget Git install failed: $($_.Exception.Message). Trying direct official installer..." -ForegroundColor Yellow
        }
    }

    # Method 2: Download and silently install official Git for Windows (64-bit)
    $gitInstallerPath = Join-Path $env:TEMP "Git-64-bit-installer.exe"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $gitDownloadUrl = "https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.1/Git-2.56.1-64-bit.exe"
        try {
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/git-for-windows/git/releases/latest" -Headers @{ "User-Agent" = "auto-resize-installer" } -TimeoutSec 15
            $asset = $release.assets | Where-Object { $_.name -match '^Git-.*-64-bit\.exe$' } | Select-Object -First 1
            if ($asset -and $asset.browser_download_url) {
                $gitDownloadUrl = $asset.browser_download_url
            }
        } catch {
            Write-Host "Could not query latest Git release API; using pinned official Git installer..." -ForegroundColor Gray
        }

        Write-Host "Downloading official Git for Windows installer..." -ForegroundColor Yellow
        Invoke-WebRequest -Uri $gitDownloadUrl -OutFile $gitInstallerPath -UseBasicParsing

        Write-Host "Installing Git silently... Please wait..." -ForegroundColor Yellow
        $gitArgs = @(
            "/VERYSILENT", "/NORESTART", "/NOCANCEL", "/SP-",
            "/CLOSEAPPLICATIONS", "/RESTARTAPPLICATIONS", "/o:PathOption=Cmd"
        )
        $gitProc = Start-Process -FilePath $gitInstallerPath -ArgumentList $gitArgs -Wait -PassThru
        if ($gitProc.ExitCode -eq 0) {
            Refresh-SessionPath
            if (Test-GitAvailable -IsAdmin $IsAdmin) {
                return $true
            }
        } else {
            Write-Host "Official Git installer exited with code $($gitProc.ExitCode)." -ForegroundColor Yellow
        }
    } catch {
        Write-Host "Direct Git installation failed: $($_.Exception.Message)" -ForegroundColor Yellow
    } finally {
        if (Test-Path $gitInstallerPath) {
            Remove-Item $gitInstallerPath -Force -ErrorAction SilentlyContinue
        }
    }

    return $false
}

# 1. Elevate to Administrator when needed:
#    installing Node.js, installing Git globally, writing to protected npm prefix, or cleaning stale installs in protected PATH dirs.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$nodeInstalled = [bool](Get-Command node -ErrorAction SilentlyContinue)
$gitInstalled = Test-GitAvailable -IsAdmin $isAdmin

$npmPrefix = if ($nodeInstalled) { Get-GlobalNpmPrefix -NpmCommand "npm" } else { $null }
$prefixWritable = Test-DirectoryWritable -Directory $npmPrefix

$staleLocations = Get-AutoResizeInstallLocations -PrimaryPrefix $npmPrefix
$hasProtectedStaleLocation = $false
foreach ($loc in $staleLocations) {
    if (-not (Test-DirectoryWritable -Directory $loc)) {
        $hasProtectedStaleLocation = $true
        break
    }
}

$needsElevation = (-not $isAdmin) -and ((-not $nodeInstalled) -or (-not $gitInstalled) -or (-not $prefixWritable) -or $hasProtectedStaleLocation)
if ($needsElevation) {
    Write-Host "This installation needs Administrator rights (Node.js/Git install, protected npm prefix, or stale global cleanup)." -ForegroundColor Yellow
    Write-Host "Requesting elevation..." -ForegroundColor Yellow
    
    # Resolve script path. If run via iex, download latest installer to a temp file first.
    $scriptPath = $PSCommandPath
    if (-not $scriptPath) {
        $scriptPath = Join-Path $env:TEMP "install_auto_resize.ps1"
        Write-Host "Downloading installer to temporary file: $scriptPath" -ForegroundColor Gray
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $url = "https://raw.githubusercontent.com/pTSern/auto_resize/master/install.ps1?ts=" + [DateTime]::UtcNow.Ticks
        Invoke-WebRequest -Uri $url -Headers @{ "Cache-Control" = "no-cache" } -OutFile $scriptPath -UseBasicParsing
    }
    
    # Quote $scriptPath explicitly so spaces in paths (e.g. "Wild Boar PC") are preserved in Windows PowerShell 5.1
    Start-Process powershell -ArgumentList "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$scriptPath`"" -Verb RunAs
    Exit
}

$tempDir = $null
$originalLocation = (Get-Location).Path

# Wrap the installation process in a try/catch to display errors and keep the window open if something fails
try {
    Write-Host "====================================================" -ForegroundColor Cyan
    Write-Host " Starting Auto-Resize CLI Installation" -ForegroundColor Cyan
    Write-Host "====================================================" -ForegroundColor Cyan

    # 2. Check Node.js and install if missing
    $nodeInstalled = $false

    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $nodeVersion = node -v 2>$null
        $nodeExit = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($nodeExit -eq 0 -and $nodeVersion) {
            Write-Host "Found Node.js installed ($nodeVersion)" -ForegroundColor Green
            $nodeInstalled = $true
        }
    } catch {
        $ErrorActionPreference = "Stop"
    }

    if (-not $nodeInstalled) {
        Write-Host "Node.js was not found. Downloading and installing Node.js v20 silently..." -ForegroundColor Yellow
        $msiPath = Join-Path $env:TEMP "node-v20-x64.msi"
        
        # Download official Node.js installer
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri "https://nodejs.org/dist/v20.11.0/node-v20.11.0-x64.msi" -OutFile $msiPath -UseBasicParsing
        
        # Run MSI silently with quoted path to handle spaces in Temp path
        Write-Host "Installing Node.js... Please wait..." -ForegroundColor Yellow
        $process = Start-Process msiexec.exe -ArgumentList "/i", "`"$msiPath`"", "/qn", "/norestart" -Wait -PassThru
        if ($process.ExitCode -ne 0) {
            throw New-Object System.Exception("Node.js installation failed with exit code $($process.ExitCode)")
        }
        Write-Host "Node.js installed successfully!" -ForegroundColor Green
        
        # Clean up MSI
        if (Test-Path $msiPath) {
            Remove-Item $msiPath -Force -ErrorAction SilentlyContinue
        }
        
        # Refresh Path environment variable in this process
        Write-Host "Refreshing Environment Paths..." -ForegroundColor Gray
        Refresh-SessionPath
        $defaultNodeDir = Join-Path $env:ProgramFiles "nodejs"
        if (Test-Path $defaultNodeDir) {
            $nodePathScope = if ($isAdmin) { "Machine" } else { "User" }
            Ensure-DirectoryInPath -Directory $defaultNodeDir -Scope $nodePathScope
        }
    }

    # 3. Create the global configuration file with defaults on first install only.
    #    An update MUST keep the user's dimensions, replacer, blur and exposure settings.
    $configPath = Join-Path $env:USERPROFILE ".auto_resize_config.json"
    if (Test-Path $configPath) {
        Write-Host "Keeping existing configuration at $configPath" -ForegroundColor Gray
    } else {
        $configJson = @"
{
  "dimensions": [
    { "w": 1, "h": 1 },
    { "w": 16, "h": 9 }
  ]
}
"@

        Write-Host "Generating global configuration at $configPath..." -ForegroundColor Cyan
        [System.IO.File]::WriteAllText($configPath, $configJson)
        Write-Host "Global configuration created!" -ForegroundColor Green
    }

    # 4. Check Git (install globally if missing) and fetch repository from GitHub (ZIP fallback if Git fails)
    # Clean any legacy auto_resize_source dir and use a fresh unique temp dir so stale files can never persist
    $legacyTempDir = Join-Path $env:TEMP "auto_resize_source"
    Remove-DirectoryForce -Path $legacyTempDir

    $tempDir = Join-Path $env:TEMP ("auto_resize_source_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    $gitAvailable = Test-GitAvailable -IsAdmin $isAdmin
    if ($gitAvailable) {
        $gitVer = (@(& git --version 2>$null) | Select-Object -First 1)
        Write-Host "Found Git installed ($gitVer)" -ForegroundColor Green
    } else {
        $gitAvailable = Install-GitGlobally -IsAdmin $isAdmin
        if ($gitAvailable) {
            $gitVer = (@(& git --version 2>$null) | Select-Object -First 1)
            Write-Host "Git installed globally! ($gitVer)" -ForegroundColor Green
        } else {
            Write-Host "Warning: Global Git installation failed. Falling back to GitHub ZIP download..." -ForegroundColor Yellow
        }
    }

    $sourceReady = $false
    $commitSha = $null
    if ($gitAvailable) {
        Write-Host "Cloning latest repository via Git..." -ForegroundColor Cyan
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        & git clone --depth 1 https://github.com/pTSern/auto_resize.git "$tempDir"
        $cloneExit = $LASTEXITCODE
        if ($cloneExit -eq 0 -and (Test-Path (Join-Path $tempDir "package.json"))) {
            $commitSha = (@(& git -C "$tempDir" rev-parse --short HEAD 2>$null) | Select-Object -First 1)
            $sourceReady = $true
        } else {
            Write-Host "Warning: git clone failed (exit code $cloneExit). Falling back to ZIP download..." -ForegroundColor Yellow
            Remove-DirectoryForce -Path $tempDir
            New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
        }
        $ErrorActionPreference = $prevEap
    }

    if (-not $sourceReady) {
        Write-Host "Downloading ZIP archive from GitHub..." -ForegroundColor Cyan
        $zipPath = Join-Path $env:TEMP ("auto_resize_" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".zip")
        $cacheBust = [DateTime]::UtcNow.Ticks
        
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri "https://github.com/pTSern/auto_resize/archive/refs/heads/master.zip?ts=$cacheBust" -Headers @{ "Cache-Control" = "no-cache" } -OutFile $zipPath -UseBasicParsing
        } catch {
            Write-Host "Master branch not found, trying main branch ZIP..." -ForegroundColor Yellow
            Invoke-WebRequest -Uri "https://github.com/pTSern/auto_resize/archive/refs/heads/main.zip?ts=$cacheBust" -Headers @{ "Cache-Control" = "no-cache" } -OutFile $zipPath -UseBasicParsing
        }
        
        Write-Host "Extracting ZIP package..." -ForegroundColor Cyan
        Expand-Archive -Path $zipPath -DestinationPath $tempDir -Force
        Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
        
        # ZIP extraction creates a subfolder (e.g., auto_resize-master). Find it.
        $extractedFolder = Get-ChildItem -Path $tempDir -Directory | Select-Object -First 1
        if ($extractedFolder) {
            $tempDir = $extractedFolder.FullName
        }

        if (-not (Test-Path (Join-Path $tempDir "package.json"))) {
            throw New-Object System.Exception("Downloaded ZIP archive did not contain package.json in $tempDir")
        }
    }

    # 5. Build and Install globally
    Write-Host "Installing dependencies and building the project..." -ForegroundColor Cyan
    Set-Location "$tempDir"

    # Ensure npm command is resolved in the refreshed path
    $npmCmd = "npm"
    if (-not (Get-Command npm -ErrorAction SilentlyContinue)) {
        $npmPath = Join-Path $env:ProgramFiles "nodejs\npm.cmd"
        if (Test-Path $npmPath) {
            $npmCmd = $npmPath
        }
    }

    $isUpdate = [bool](Get-Command srs -ErrorAction SilentlyContinue)
    if ($isUpdate) {
        Write-Host "Existing installation found. Updating commands (rs, srs, rss, rsh, rsi)..." -ForegroundColor Cyan
    } else {
        Write-Host "No previous installation found. Installing commands (rs, srs, rss, rsh, rsi)..." -ForegroundColor Cyan
    }

    # Resolve global npm prefix before installing so we can clean stale symlinks/junctions/shims
    $shimDir = Get-GlobalNpmPrefix -NpmCommand $npmCmd
    if (-not $shimDir) {
        throw New-Object System.Exception("Could not resolve global npm prefix directory.")
    }

    $nodeCmd = "node"
    $nodeCmdInfo = Get-Command node -ErrorAction SilentlyContinue
    if ($nodeCmdInfo -and $nodeCmdInfo.Source) {
        $nodeCmd = $nodeCmdInfo.Source
    } else {
        $nodePath = Join-Path $env:ProgramFiles "nodejs\node.exe"
        if (Test-Path $nodePath) {
            $nodeCmd = $nodePath
        }
    }

    $tarballPath = $null
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        Write-Host "Running npm install..." -ForegroundColor Gray
        & $npmCmd install
        if ($LASTEXITCODE -ne 0) {
            throw New-Object System.Exception("npm install failed with exit code $LASTEXITCODE")
        }

        Write-Host "Running npm build..." -ForegroundColor Gray
        & $npmCmd run build
        if ($LASTEXITCODE -ne 0) {
            throw New-Object System.Exception("npm run build failed with exit code $LASTEXITCODE")
        }

        # Pack into a tarball and install from tarball instead of `npm install -g .`
        # This avoids Windows cross-drive / existing-directory symlink EISDIR (-4068) errors
        # and prevents the global install from breaking if %TEMP% is cleaned later.
        Write-Host "Packaging release archive (npm pack)..." -ForegroundColor Gray
        $packOut = @(& $npmCmd pack)
        if ($LASTEXITCODE -ne 0) {
            throw New-Object System.Exception("npm pack failed with exit code $LASTEXITCODE")
        }
        $tgzName = ($packOut | Where-Object { "$_".Trim() -match '\.tgz$' } | Select-Object -Last 1)
        if ($tgzName) {
            $tarballPath = Join-Path $tempDir "$tgzName".Trim()
        }
        if (-not $tarballPath -or -not (Test-Path $tarballPath)) {
            $latestTgz = Get-ChildItem -Path $tempDir -Filter "*.tgz" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($latestTgz) { $tarballPath = $latestTgz.FullName }
        }
        if (-not $tarballPath -or -not (Test-Path $tarballPath)) {
            throw New-Object System.Exception("npm pack did not produce a .tgz archive in $tempDir")
        }

        # Clean stale auto-resize-video packages, junctions, and shims across ALL discovered PATH/npm prefixes
        $allLocations = Get-AutoResizeInstallLocations -PrimaryPrefix $shimDir
        foreach ($loc in $allLocations) {
            Remove-AutoResizeFromDirectory -Directory $loc
        }

        # Run npm uninstall -g defensively to clear npm metadata before clean force install
        & $npmCmd uninstall -g auto-resize-video 2>$null | Out-Null

        Write-Host "Installing command globally in $shimDir..." -ForegroundColor Gray
        & $npmCmd install -g --force "$tarballPath"
        if ($LASTEXITCODE -ne 0) {
            throw New-Object System.Exception("npm install -g failed with exit code $LASTEXITCODE")
        }
    } finally {
        $ErrorActionPreference = $prevEap
        if ($tarballPath -and (Test-Path $tarballPath)) {
            Remove-Item -Path $tarballPath -Force -ErrorAction SilentlyContinue
        }
    }

    # Verify every advertised command shim was (re)written in the GLOBAL npm prefix
    if (-not (Test-Path $shimDir)) {
        throw New-Object System.Exception("Global npm prefix directory does not exist: '$shimDir'")
    }

    $expectedShims = @("auto-resize", "auto_resize", "rs", "srs", "rss", "rsh", "rsi")
    $missingShims = @($expectedShims | Where-Object { -not (Test-Path (Join-Path $shimDir "$($_).cmd")) })
    if ($missingShims.Count -gt 0) {
        throw New-Object System.Exception("Command shims were not installed: $($missingShims -join ', ') in $shimDir")
    }

    $installedPkgDir = Join-Path $shimDir "node_modules\auto-resize-video"
    $installedPkgItem = Get-Item -LiteralPath $installedPkgDir -Force -ErrorAction SilentlyContinue
    if (-not $installedPkgItem -or ($installedPkgItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw New-Object System.Exception("Global package directory missing or invalid reparse point at '$installedPkgDir'")
    }
    $installedSrsJs = Join-Path $installedPkgDir "dist\srs.js"
    if (-not (Test-Path -LiteralPath $installedSrsJs)) {
        throw New-Object System.Exception("Compiled entry '$installedSrsJs' missing after global install.")
    }

    # Generate explicit .bat fallback launchers in $shimDir (e.g. srs.bat for Win+R / CMD / Windows Search)
    Write-Host "Creating .bat launchers in $shimDir..." -ForegroundColor Gray
    $batMap = @{
        "auto-resize" = "dist\cli.js"
        "auto_resize" = "dist\cli.js"
        "rs"          = "dist\cli.js"
        "srs"         = "dist\srs.js"
        "rss"         = "dist\setting.js"
        "rsh"         = "dist\rsh.js"
        "rsi"         = "dist\rsi.js"
    }
    $nodeExeInPrefix = Join-Path $shimDir "node.exe"
    $fallbackNodeCmd = if (Test-Path -LiteralPath $nodeExeInPrefix) { $nodeExeInPrefix } elseif ($nodeCmd -ne "node") { $nodeCmd } else { "node" }
    foreach ($cmdName in $batMap.Keys) {
        $entryRel = $batMap[$cmdName]
        $batPath = Join-Path $shimDir "$cmdName.bat"
        $batLines = @(
            '@echo off',
            'setlocal',
            ('set "SCRIPT=%~dp0node_modules\auto-resize-video\' + $entryRel + '"'),
            'if exist "%~dp0node.exe" (',
            '  "%~dp0node.exe" "%SCRIPT%" %*',
            (') else if exist "' + $fallbackNodeCmd + '" ('),
            ('  "' + $fallbackNodeCmd + '" "%SCRIPT%" %*'),
            ') else (',
            '  node "%SCRIPT%" %*',
            ')',
            'endlocal & exit /b %ERRORLEVEL%'
        )
        [System.IO.File]::WriteAllText($batPath, ($batLines -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Host "Command shims & .bat launchers updated in $shimDir" -ForegroundColor Green

    # Ensure ffmpeg-static binary was downloaded (npm 11+ allow-scripts may skip ffmpeg-static's install.js)
    $ffmpegCandidateDirs = @(
        (Join-Path $shimDir "node_modules\auto-resize-video\node_modules\ffmpeg-static"),
        (Join-Path $shimDir "node_modules\ffmpeg-static")
    )
    $ffmpegStaticDir = $ffmpegCandidateDirs | Where-Object { Test-Path (Join-Path $_ "install.js") } | Select-Object -First 1
    if ($ffmpegStaticDir) {
        $ffmpegExe = Join-Path $ffmpegStaticDir "ffmpeg.exe"
        if (-not (Test-Path $ffmpegExe)) {
            Write-Host "ffmpeg.exe was skipped by npm script policy. Downloading ffmpeg binary..." -ForegroundColor Yellow
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            Push-Location $ffmpegStaticDir
            try {
                & $nodeCmd "install.js"
                $ffmpegExit = $LASTEXITCODE
            } finally {
                Pop-Location
                $ErrorActionPreference = $prevEap
            }
            if ($ffmpegExit -ne 0 -or -not (Test-Path $ffmpegExe)) {
                throw New-Object System.Exception("Failed to download ffmpeg.exe via ffmpeg-static/install.js (exit code $ffmpegExit)")
            }
            Write-Host "ffmpeg.exe downloaded successfully!" -ForegroundColor Green
        }
    }

    # Ensure the global npm shim directory is on PATH so commands work in every terminal
    $pathScope = if ($isAdmin -and ($shimDir -like "$env:ProgramFiles*")) { "Machine" } else { "User" }
    Ensure-DirectoryInPath -Directory $shimDir -Scope $pathScope
    Refresh-SessionPath

    Write-Host "Creating Start Menu shortcuts for Windows Search..." -ForegroundColor Gray
    try {
        $programsPath = [System.IO.Path]::Combine($env:APPDATA, "Microsoft\Windows\Start Menu\Programs")
        if (Test-Path $programsPath) {
            $wsh = New-Object -ComObject WScript.Shell
            $escapedShimDir = $shimDir.Replace("'", "''")
            
            # 1. Shortcut for srs (Select Resize)
            $srsShortcut = $wsh.CreateShortcut([System.IO.Path]::Combine($programsPath, "Select Resize (srs).lnk"))
            $srsShortcut.TargetPath = "powershell.exe"
            $srsShortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"& '$escapedShimDir\srs.bat'`""
            $srsShortcut.Description = "Open Select Resize Dialog Picker"
            $srsShortcut.WorkingDirectory = $env:USERPROFILE
            $srsShortcut.Save()
            
            # 2. Shortcut for rss (Resize Settings)
            $rssShortcut = $wsh.CreateShortcut([System.IO.Path]::Combine($programsPath, "Resize Settings (rss).lnk"))
            $rssShortcut.TargetPath = "powershell.exe"
            $rssShortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"& '$escapedShimDir\rss.bat'`""
            $rssShortcut.Description = "Manage Auto-Resize Target Resolutions"
            $rssShortcut.WorkingDirectory = $env:USERPROFILE
            $rssShortcut.Save()

            # 3. Shortcut for rsh (Resize Help)
            $rshShortcut = $wsh.CreateShortcut([System.IO.Path]::Combine($programsPath, "Resize Help (rsh).lnk"))
            $rshShortcut.TargetPath = "powershell.exe"
            $rshShortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -NoExit -Command `"& '$escapedShimDir\rsh.bat'`""
            $rshShortcut.Description = "Show Auto-Resize User Guide"
            $rshShortcut.WorkingDirectory = $env:USERPROFILE
            $rshShortcut.Save()

            # 4. Shortcut for rsi (Resize Install)
            $rsiShortcut = $wsh.CreateShortcut([System.IO.Path]::Combine($programsPath, "Resize Install (rsi).lnk"))
            $rsiShortcut.TargetPath = "powershell.exe"
            $rsiShortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -Command `"& '$escapedShimDir\rsi.bat'`""
            $rsiShortcut.Description = "Run Auto-Resize Installer / Updater"
            $rsiShortcut.WorkingDirectory = $env:USERPROFILE
            $rsiShortcut.Save()

            # 5. Shortcut for rs (Auto Resize)
            $rsShortcut = $wsh.CreateShortcut([System.IO.Path]::Combine($programsPath, "Auto Resize (rs).lnk"))
            $rsShortcut.TargetPath = "powershell.exe"
            $rsShortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -NoExit -Command `"& '$escapedShimDir\rs.bat'`""
            $rsShortcut.Description = "Run Auto-Resize Processing Engine"
            $rsShortcut.WorkingDirectory = $env:USERPROFILE
            $rsShortcut.Save()
        }
    } catch {
        Write-Host "Warning: Could not create Start Menu shortcuts: $_" -ForegroundColor Yellow
    }

    # Verify PATH resolution for srs so shadowing by another folder is caught immediately
    $resolvedSrsCmds = @(Get-Command srs -All -ErrorAction SilentlyContinue)
    $primarySrs = $resolvedSrsCmds | Select-Object -First 1
    if ($primarySrs -and $primarySrs.Source) {
        $primaryDir = (Split-Path $primarySrs.Source -Parent).TrimEnd('\')
        if ($primaryDir -ne $shimDir.TrimEnd('\')) {
            Write-Host "[WARNING] 'srs' currently resolves to '$($primarySrs.Source)' instead of '$shimDir'!" -ForegroundColor Red
            Write-Host "          Check your PATH or remove the older copy at '$($primarySrs.Source)'." -ForegroundColor Yellow
        }
    }

    $srsJsContent = Get-Content -LiteralPath $installedSrsJs -Raw -ErrorAction SilentlyContinue
    if (-not ($srsJsContent -match 'sleepAfterCountdown')) {
        Write-Host "[WARNING] Installed '$installedSrsJs' does not appear to contain auto-sleep support!" -ForegroundColor Yellow
    }

    $installedVersion = (Get-Content (Join-Path $installedPkgDir "package.json") -Raw | ConvertFrom-Json).version
    $versionLabel = if ($commitSha) { "v$installedVersion ($commitSha)" } else { "v$installedVersion" }
    Write-Host "====================================================" -ForegroundColor Green
    Write-Host " SUCCESS: Installation complete! $versionLabel" -ForegroundColor Green
    Write-Host " Installed in: $shimDir" -ForegroundColor Green
    Write-Host " Use it anywhere in your terminal or Windows Search:" -ForegroundColor Green
    Write-Host "   auto_resize <video_path> (Or 'rs' / 'rs.bat')" -ForegroundColor Yellow
    Write-Host "   srs / srs.bat (Open the File browser popup dialog)" -ForegroundColor Yellow
    Write-Host "   rss / rss.bat (Manage custom target dimensions)" -ForegroundColor Yellow
    Write-Host "   rsh / rsh.bat (View the Vietnamese user guide)" -ForegroundColor Yellow
    Write-Host "====================================================" -ForegroundColor Green

} catch {
    Write-Host "`n[FATAL ERROR] Installation failed!" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
} finally {
    try { Set-Location $originalLocation } catch {}
    if ($tempDir) {
        $parentTemp = Split-Path $tempDir -Parent
        if ($parentTemp -and (Split-Path $parentTemp -Leaf) -like "auto_resize_source_*") {
            Remove-DirectoryForce -Path $parentTemp
        } else {
            Remove-DirectoryForce -Path $tempDir
        }
    }
}

Write-Host "`nPress any key to close..." -ForegroundColor Gray
[void]$Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
