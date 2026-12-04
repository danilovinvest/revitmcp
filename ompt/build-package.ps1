<#
.SYNOPSIS
    Builds the self-contained OMPT Revit MCP deployment package.

.DESCRIPTION
    Produces dist/ompt-revit-mcp-<version>.zip, which installs on a workstation
    that has nothing but Revit: it bundles a portable node.exe, the compiled MCP
    server with its production node_modules, and the Revit add-in for each
    requested Revit version.

    Build machine requirements (Windows x64):
      - .NET 8 SDK                      (Revit 2025/2026 add-ins)
      - Visual Studio Build Tools with the ".NET desktop build tools" workload
        (MSBuild + .NET Framework 4.8 targeting pack, Revit 2020-2024 add-ins)
    Node.js is NOT required: the script downloads the portable Node.js it ships
    and builds the server with it, so the native better-sqlite3 binary matches
    the runtime exactly.

.PARAMETER RevitVersions
    Revit years to build the add-in for. Default: 2020-2026.

.PARAMETER NodeMajor
    Node.js major version to bundle (latest release of that line). Default: 22.

.EXAMPLE
    ./ompt/build-package.ps1 -RevitVersions 2024,2025
#>
[CmdletBinding()]
param(
    [ValidateSet('2020', '2021', '2022', '2023', '2024', '2025', '2026')]
    [string[]]$RevitVersions = @('2020', '2021', '2022', '2023', '2024', '2025', '2026'),

    [ValidateRange(20, 99)]
    [int]$NodeMajor = 22
)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 may default to TLS 1.0/1.1, which nodejs.org rejects.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar

$repoRoot = Split-Path -Parent $PSScriptRoot
$distRoot = Join-Path $repoRoot 'dist'
$workRoot = Join-Path $distRoot '.work'

function Invoke-Native {
    param([string]$FilePath, [string[]]$Arguments)
    & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "'$FilePath $($Arguments -join ' ')' failed with exit code $LASTEXITCODE"
    }
}

function Get-PortableNode {
    param([int]$Major, [string]$Destination)

    $index = Invoke-RestMethod 'https://nodejs.org/dist/index.json'
    $release = $index | Where-Object { $_.version -like "v$Major.*" -and $_.files -contains 'win-x64-zip' } |
        Select-Object -First 1
    if (-not $release) { throw "No Node.js v$Major release with a win-x64 zip found." }

    $version = $release.version
    $zipName = "node-$version-win-x64.zip"
    $baseUrl = "https://nodejs.org/dist/$version"
    $zipPath = Join-Path $workRoot $zipName

    Write-Host "Downloading Node.js $version"
    Invoke-WebRequest "$baseUrl/$zipName" -OutFile $zipPath

    $sums = (Invoke-WebRequest "$baseUrl/SHASUMS256.txt" -UseBasicParsing).Content
    $expected = ($sums -split "`n" | Where-Object { $_ -match "\s$([regex]::Escape($zipName))$" }) -replace '\s.*$', ''
    if (-not $expected) { throw "No checksum for $zipName in SHASUMS256.txt" }
    $actual = (Get-FileHash $zipPath -Algorithm SHA256).Hash
    if ($actual -ne $expected.Trim().ToUpper()) {
        throw "Checksum mismatch for $zipName (expected $expected, got $actual)"
    }

    Expand-Archive $zipPath -DestinationPath $workRoot -Force
    $extracted = Join-Path $workRoot "node-$version-win-x64"
    Move-Item $extracted $Destination
    return $version
}

function Get-MSBuildPath {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path $vswhere)) {
        throw 'vswhere.exe not found: install Visual Studio Build Tools (needed for Revit 2020-2024).'
    }
    $msbuild = & $vswhere -latest -products * -requires Microsoft.Component.MSBuild `
        -find 'MSBuild\**\Bin\MSBuild.exe' | Select-Object -First 1
    if (-not $msbuild) { throw 'MSBuild not found via vswhere.' }
    return $msbuild
}

function Build-Server {
    param([string]$NodeDir, [string]$Destination)

    # Build in a copy so the developer's server/node_modules is not pruned.
    $serverSrc = Join-Path $workRoot 'server-build'
    New-Item -ItemType Directory -Path $serverSrc | Out-Null
    foreach ($item in 'src', 'package.json', 'package-lock.json', 'tsconfig.json') {
        Copy-Item (Join-Path $repoRoot "server\$item") $serverSrc -Recurse
    }
    $npm = Join-Path $NodeDir 'npm.cmd'
    $savedPath = $env:PATH
    # Native module install scripts call `node` from PATH: make it the bundled one.
    $env:PATH = "$NodeDir;$env:PATH"
    Push-Location $serverSrc
    try {
        Invoke-Native $npm @('ci', '--no-audit', '--no-fund')
        Invoke-Native $npm @('run', 'build')
        Invoke-Native $npm @('prune', '--omit=dev', '--no-audit', '--no-fund')
        & (Join-Path $NodeDir 'node.exe') -e "require('better-sqlite3')(':memory:').close()"
        if ($LASTEXITCODE -ne 0) { throw 'better-sqlite3 does not load with the bundled Node.js.' }
    }
    finally {
        Pop-Location
        $env:PATH = $savedPath
    }

    New-Item -ItemType Directory -Path $Destination | Out-Null
    foreach ($item in 'build', 'node_modules', 'package.json', 'package-lock.json') {
        Copy-Item (Join-Path $serverSrc $item) $Destination -Recurse
    }
}

function Build-AddIn {
    param([string]$Year, [string]$Destination)

    $config = "Release R$($Year.Substring(2))"
    Write-Host "Building Revit $Year add-in ($config)"
    # Stale DLLs from a previous local build would otherwise end up in the zip.
    $output = Join-Path $repoRoot "plugin\bin\AddIn $Year $config"
    if (Test-Path $output) { Remove-Item $output -Recurse -Force }
    # Build the two projects directly rather than the solution: the solution also
    # contains the integration test project, which needs the .NET 10 SDK.
    foreach ($project in 'plugin\RevitMCPPlugin.csproj', 'commandset\RevitMCPCommandSet.csproj') {
        $path = Join-Path $repoRoot $project
        if ([int]$Year -ge 2025) {
            Invoke-Native 'dotnet' @('build', $path, '-c', $config, '-v:minimal')
        }
        else {
            Invoke-Native (Get-MSBuildPath) @($path, "-p:Configuration=$config", '-restore', '-v:minimal')
        }
    }

    if (-not (Test-Path (Join-Path $output 'revit_mcp_plugin\RevitMCPPlugin.dll'))) {
        throw "Add-in output missing for Revit $Year in '$output'"
    }
    $target = Join-Path $Destination $Year
    New-Item -ItemType Directory -Path $target | Out-Null
    Copy-Item (Join-Path $output '*') $target -Recurse
    # Debug symbols are not needed on workstations.
    Get-ChildItem $target -Recurse -Filter '*.pdb' | Remove-Item
}

# --- main ---------------------------------------------------------------------

$version = (Get-Content (Join-Path $repoRoot 'server\package.json') -Raw | ConvertFrom-Json).version
$commit = 'nogit'
if (Get-Command git -ErrorAction SilentlyContinue) {
    $rev = git -C $repoRoot rev-parse --short HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $rev) { $commit = "$rev".Trim() }
}
$packageName = "ompt-revit-mcp-$version-$commit"
$stage = Join-Path $distRoot $packageName

if (Test-Path $workRoot) { Remove-Item $workRoot -Recurse -Force }
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path $workRoot, $stage | Out-Null

$nodeDir = Join-Path $workRoot 'node'
$nodeVersion = Get-PortableNode -Major $NodeMajor -Destination $nodeDir

Build-Server -NodeDir $nodeDir -Destination (Join-Path $stage 'server')
New-Item -ItemType Directory -Path (Join-Path $stage 'node') | Out-Null
Copy-Item (Join-Path $nodeDir 'node.exe') (Join-Path $stage 'node')
Copy-Item (Join-Path $nodeDir 'LICENSE') (Join-Path $stage 'node\LICENSE')

$addinRoot = Join-Path $stage 'addin'
New-Item -ItemType Directory -Path $addinRoot | Out-Null
foreach ($year in $RevitVersions) { Build-AddIn -Year $year -Destination $addinRoot }

foreach ($file in 'install.ps1', 'install.cmd', 'uninstall.ps1', 'uninstall.cmd', 'LISEZMOI.txt') {
    Copy-Item (Join-Path $PSScriptRoot $file) $stage
}
Copy-Item (Join-Path $repoRoot 'LICENSE') $stage

@{
    version       = $version
    commit        = $commit
    node          = $nodeVersion
    revitVersions = $RevitVersions
    builtAt       = (Get-Date).ToString('s')
} | ConvertTo-Json | Set-Content (Join-Path $stage 'package-info.json') -Encoding ASCII

$zip = Join-Path $distRoot "$packageName.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip
Remove-Item $workRoot -Recurse -Force

Write-Host ''
Write-Host "Package ready: $zip" -ForegroundColor Green
