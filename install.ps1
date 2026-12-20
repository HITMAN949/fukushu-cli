# fukushu install script for Windows (PowerShell 5.1+ or PowerShell 7)
#
# Usage (no admin needed):
#   irm https://raw.githubusercontent.com/HITMAN949/fukushu-cli/main/install.ps1 | iex
#
# Options (set before running):
#   $env:FUKUSHU_INSTALL_DIR = "C:\tools\fukushu"   # default: %LOCALAPPDATA%\Programs\fukushu\bin
#   $env:FUKUSHU_VERSION     = "v1.1.0"             # default: latest release
#   $env:FUKUSHU_NO_SCANNERS = "1"                  # install fukushu only
#   $env:FUKUSHU_NO_OLLAMA   = "1"                  # skip Ollama

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Repo = 'HITMAN949/fukushu-cli'
$InstallDir = if ($env:FUKUSHU_INSTALL_DIR) { $env:FUKUSHU_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs\fukushu\bin' }
$Headers = @{ 'User-Agent' = 'fukushu-installer'; 'Accept' = 'application/vnd.github+json' }
$TmpRoot = Join-Path ([IO.Path]::GetTempPath()) ("fukushu-install-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $TmpRoot, $InstallDir | Out-Null

function Write-Step([string]$msg) { Write-Host '[*] ' -ForegroundColor Blue -NoNewline; Write-Host "$msg... " -NoNewline }
function Write-Ok([string]$msg = 'Done') { Write-Host $msg -ForegroundColor Green }
function Write-Fail([string]$msg) { Write-Host "Failed ($msg)" -ForegroundColor Red }
function Write-Skip([string]$msg) { Write-Host $msg -ForegroundColor DarkGray }

Write-Host @'
    ______      __               __
   / ____/_  __/ /____  _______/ /_  __  __
  / /_  / / / / //_/ / / / ___/ __ \/ / / /
 / __/ / /_/ / ,< / /_/ (__  ) / / / /_/ /
/_/    \__,_/_/|_|\__,_/____/_/ /_/\__,_/
'@ -ForegroundColor Cyan
Write-Host "   Unified Security Scanner Ecosystem`n" -ForegroundColor Cyan

# --- Architecture -----------------------------------------------------------
$rawArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
switch ($rawArch) {
    'AMD64' { $Arch = 'x86_64' }
    'ARM64' { $Arch = 'arm64' }
    default { Write-Host "[!] Unsupported architecture: $rawArch" -ForegroundColor Red; exit 1 }
}
Write-Host '[+] ' -ForegroundColor Green -NoNewline; Write-Host "Detected Environment: Windows ($Arch)"

# --- Helpers ----------------------------------------------------------------
function Get-Release([string]$repo, [string]$tag) {
    $url = if ($tag) { "https://api.github.com/repos/$repo/releases/tags/$tag" } else { "https://api.github.com/repos/$repo/releases/latest" }
    Invoke-RestMethod -Uri $url -Headers $Headers
}

# Returns the first asset whose name matches any of the patterns, in order.
function Find-Asset($release, [string[]]$patterns) {
    foreach ($p in $patterns) {
        $a = $release.assets | Where-Object { $_.name -match $p } | Select-Object -First 1
        if ($a) { return $a }
    }
    throw "no Windows asset found in $($release.tag_name)"
}

function Save-Asset($asset) {
    $dest = Join-Path $TmpRoot $asset.name
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $dest -UseBasicParsing -Headers @{ 'User-Agent' = 'fukushu-installer' }
    return $dest
}

# Extracts a zip and copies the named exe (found anywhere inside) to $InstallDir.
function Install-FromZip([string]$zip, [string]$exe) {
    $out = Join-Path $TmpRoot ([IO.Path]::GetFileNameWithoutExtension($zip))
    Expand-Archive -Path $zip -DestinationPath $out -Force
    $found = Get-ChildItem -Path $out -Recurse -Filter $exe | Select-Object -First 1
    if (-not $found) { throw "$exe not found in archive" }
    Copy-Item $found.FullName (Join-Path $InstallDir $exe) -Force
}

function Test-Command([string]$name) { [bool](Get-Command $name -ErrorAction SilentlyContinue) }

# Runs a native command quietly and returns its exit code. Windows PowerShell
# 5.1 turns any stderr output into a terminating error when
# $ErrorActionPreference is Stop, so relax it while the command runs.
function Invoke-Quiet([string]$exe, [string[]]$arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & $exe @arguments *> $null; return $LASTEXITCODE } finally { $ErrorActionPreference = $old }
}

$ExtraPaths = @()

# --- fukushu ----------------------------------------------------------------
Write-Step 'Downloading Core Engine (fukushu)'
try {
    $rel = Get-Release $Repo $env:FUKUSHU_VERSION
    $asset = Find-Asset $rel @("^fukushu_Windows_$Arch\.zip$", '^fukushu_Windows_x86_64\.zip$')
    $zip = Save-Asset $asset

    # Verify the checksum published with the release.
    $sumAsset = $rel.assets | Where-Object { $_.name -eq 'checksums.txt' } | Select-Object -First 1
    if ($sumAsset) {
        $sums = Get-Content (Save-Asset $sumAsset)
        $line = $sums | Where-Object { $_ -match "\s$([regex]::Escape($asset.name))$" } | Select-Object -First 1
        if (-not $line) { throw "no checksum listed for $($asset.name)" }
        $expected = ($line -split '\s+')[0].ToLower()
        $actual = (Get-FileHash -Algorithm SHA256 -Path $zip).Hash.ToLower()
        if ($expected -ne $actual) { throw "checksum mismatch for $($asset.name)" }
    }

    Install-FromZip $zip 'fukushu.exe'
    Write-Ok "Done ($($rel.tag_name))"
} catch {
    Write-Fail $_.Exception.Message
    Write-Host '[!] fukushu itself could not be installed. Download it manually from:' -ForegroundColor Red
    Write-Host "    https://github.com/$Repo/releases" -ForegroundColor Red
    exit 1
}

# --- Scanners ---------------------------------------------------------------
# Windows on ARM runs x64 binaries through emulation, so x64 is the fallback.
$goArch = if ($Arch -eq 'arm64') { 'arm64' } else { 'amd64' }

if ($env:FUKUSHU_NO_SCANNERS -ne '1') {
    Write-Step 'Installing Gitleaks (Secrets)'
    try {
        $rel = Get-Release 'gitleaks/gitleaks'
        $a = Find-Asset $rel @("windows_$goArch\.zip$", 'windows_x64\.zip$')
        Install-FromZip (Save-Asset $a) 'gitleaks.exe'
        Write-Ok
    } catch { Write-Fail $_.Exception.Message }

    Write-Step 'Installing OSV-Scanner (Dependencies)'
    try {
        $rel = Get-Release 'google/osv-scanner'
        $a = Find-Asset $rel @("^osv-scanner_windows_$goArch\.exe$", '^osv-scanner_windows_amd64\.exe$')
        Copy-Item (Save-Asset $a) (Join-Path $InstallDir 'osv-scanner.exe') -Force
        Write-Ok
    } catch { Write-Fail $_.Exception.Message }

    Write-Step 'Installing Trivy (IaC & Containers)'
    try {
        $rel = Get-Release 'aquasecurity/trivy'
        $a = Find-Asset $rel @('windows-64bit\.zip$', "windows-$goArch\.zip$")
        Install-FromZip (Save-Asset $a) 'trivy.exe'
        Write-Ok
    } catch { Write-Fail $_.Exception.Message }

    Write-Step 'Installing golangci-lint (Go Linter)'
    try {
        $rel = Get-Release 'golangci/golangci-lint'
        $a = Find-Asset $rel @("windows-$goArch\.zip$", 'windows-amd64\.zip$')
        Install-FromZip (Save-Asset $a) 'golangci-lint.exe'
        Write-Ok
    } catch { Write-Fail $_.Exception.Message }

    # Python tools: prefer the py launcher, then python.
    $py = $null; $pyPre = @()
    if (Test-Command 'py') { $py = 'py'; $pyPre = @('-3') } elseif (Test-Command 'python') { $py = 'python' }

    foreach ($tool in @(@{ Name = 'Semgrep (SAST)'; Pkg = 'semgrep' }, @{ Name = 'Ruff (Python Linter)'; Pkg = 'ruff' })) {
        Write-Step "Installing $($tool.Name)"
        if (-not $py) { Write-Fail 'Python not found'; continue }
        $code = Invoke-Quiet $py ($pyPre + @('-m', 'pip', 'install', '--user', '--upgrade', '--quiet', $tool.Pkg))
        if ($code -eq 0) { Write-Ok } else { Write-Fail "pip exited with $code" }
    }
    if ($py) {
        # pip --user puts semgrep.exe and ruff.exe in a Scripts folder that is
        # often not on PATH.
        try {
            $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            $scripts = & $py @pyPre -c "import os,sysconfig;print(sysconfig.get_path('scripts', os.name + '_user'))" 2>$null
            $ErrorActionPreference = $old
            if ($scripts -and (Test-Path $scripts)) { $ExtraPaths += $scripts.Trim() }
        } catch { }
    }

    Write-Step 'Installing ESLint (JS/TS Linter)'
    if (Test-Command 'npm') {
        $code = Invoke-Quiet 'npm' @('install', '-g', 'eslint', '--silent')
        if ($code -eq 0) { Write-Ok } else { Write-Fail "npm exited with $code" }
    } else { Write-Fail 'npm not found' }
} else {
    Write-Host '[-] Skipping scanners (FUKUSHU_NO_SCANNERS=1)' -ForegroundColor DarkGray
}

# --- Ollama -----------------------------------------------------------------
if ($env:FUKUSHU_NO_OLLAMA -ne '1') {
    Write-Step 'Installing Ollama (Local AI Agent Provider)'
    if (Test-Command 'ollama') {
        Write-Ok 'Already installed'
    } elseif (Test-Command 'winget') {
        $code = Invoke-Quiet 'winget' @('install', '-e', '--id', 'Ollama.Ollama', '--silent', '--accept-source-agreements', '--accept-package-agreements')
        if ($code -eq 0) { Write-Ok } else { Write-Fail "winget exited with $code" }
    } else {
        Write-Skip 'Skipped (winget not found; get it from https://ollama.com/download)'
    }
}

# --- PATH -------------------------------------------------------------------
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$parts = @()
if ($userPath) { $parts = @($userPath -split ';' | Where-Object { $_ }) }
$added = @()
foreach ($dir in @($InstallDir) + $ExtraPaths) {
    if ($parts -notcontains $dir) { $parts += $dir; $added += $dir }
    if (($env:Path -split ';') -notcontains $dir) { $env:Path = "$env:Path;$dir" }
}
if ($added.Count -gt 0) {
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
    foreach ($dir in $added) { Write-Host '[+] ' -ForegroundColor Green -NoNewline; Write-Host "Added $dir to your user PATH" }
}

Remove-Item -Recurse -Force $TmpRoot -ErrorAction SilentlyContinue

Write-Host "`n[+] Installation Complete!" -ForegroundColor Green
Write-Host '    Open a new terminal, then run ' -NoNewline; Write-Host 'fukushu' -ForegroundColor Cyan -NoNewline; Write-Host ' to start (first run opens the AI setup).'
Write-Host '    Or run ' -NoNewline; Write-Host 'fukushu scan .' -ForegroundColor Cyan -NoNewline; Write-Host ' to scan the current folder.'
