<#
.SYNOPSIS
    Installs the OMPT Revit MCP bridge on a workstation (current user, no admin).

.DESCRIPTION
    Run from the extracted package folder (or via install.cmd). Requires nothing
    but Revit: Node.js and the MCP server are bundled.

      1. Copies node.exe + the MCP server to %LOCALAPPDATA%\OMPT\RevitMCP
      2. Installs the add-in for every installed Revit version found in the package
      3. Pre-enables the Revit commands (send_code_to_revit stays off by default)
      4. Registers the MCP server in Claude Desktop and, if present, Claude Code

    Safe to re-run: it upgrades in place and keeps the local revit-data.db.

.PARAMETER RevitVersions
    Force the Revit years to install for, instead of auto-detection.

.PARAMETER EnableCodeExecution
    Also enable send_code_to_revit, which lets the AI run arbitrary C# in Revit.

.PARAMETER SkipClaudeConfig
    Do not touch the Claude Desktop / Claude Code configuration.
#>
[CmdletBinding()]
param(
    [string[]]$RevitVersions,
    [switch]$EnableCodeExecution,
    [switch]$SkipClaudeConfig
)

$ErrorActionPreference = 'Stop'

$McpName = 'revit'
$CodeExecutionCommand = 'send_code_to_revit'
$PackageRoot = $PSScriptRoot
$InstallRoot = Join-Path $env:LOCALAPPDATA 'OMPT\RevitMCP'
$NodeExe = Join-Path $InstallRoot 'node\node.exe'
$ServerEntry = Join-Path $InstallRoot 'server\build\index.js'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message) { Write-Host "    OK  $Message" -ForegroundColor Green }
function Write-Warn([string]$Message) { Write-Host "    !!  $Message" -ForegroundColor Yellow }

function Read-JsonFile([string]$Path) {
    # Get-Content reads BOM-less UTF-8 as ANSI on Windows PowerShell 5.1.
    $raw = [System.IO.File]::ReadAllText($Path, $Utf8NoBom)
    if (-not $raw.Trim()) { return $null }
    return $raw | ConvertFrom-Json
}

function Write-JsonFile([string]$Path, $Object) {
    # Claude Desktop parses its config with JSON.parse, which rejects a UTF-8 BOM.
    $json = $Object | ConvertTo-Json -Depth 32
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, $Utf8NoBom)
    Move-Item $tmp $Path -Force
}

function Get-RuntimeProcesses {
    # node.exe processes started from our install folder (Claude Desktop / Claude Code).
    Get-Process -Name 'node' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path -like "$InstallRoot\*" }
}

function Assert-Prerequisites {
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'Windows 64-bit is required.' }
    foreach ($required in 'node\node.exe', 'server\build\index.js', 'addin') {
        if (-not (Test-Path (Join-Path $PackageRoot $required))) {
            throw "Incomplete package: '$required' is missing. Extract the whole zip first."
        }
    }
    if (Get-Process -Name 'Revit' -ErrorAction SilentlyContinue) {
        throw 'Revit is running. Close every Revit window, then run the installer again.'
    }
    if (Get-RuntimeProcesses) {
        throw 'Claude is using the Revit MCP server. Quit Claude Desktop (tray icon > Quit) and Claude Code, then run the installer again.'
    }
}

function Get-TargetRevitVersions {
    $packaged = Get-ChildItem (Join-Path $PackageRoot 'addin') -Directory | ForEach-Object { $_.Name }
    if ($RevitVersions) {
        # powershell.exe -File passes "2024,2025" as a single string.
        $RevitVersions = @($RevitVersions | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $missing = $RevitVersions | Where-Object { $packaged -notcontains $_ }
        if ($missing) { throw "Not in this package: Revit $($missing -join ', '). Available: $($packaged -join ', ')" }
        return $RevitVersions
    }
    $installed = $packaged | Where-Object {
        Test-Path (Join-Path $env:ProgramFiles "Autodesk\Revit $_\Revit.exe")
    }
    if (-not $installed) {
        throw "No supported Revit found in '$env:ProgramFiles\Autodesk'. Package supports: $($packaged -join ', '). Use -RevitVersions to force."
    }
    return @($installed)
}

function Install-Runtime {
    Write-Step "Installing Node.js and the MCP server to $InstallRoot"
    $nodeDir = Join-Path $InstallRoot 'node'
    $serverDir = Join-Path $InstallRoot 'server'
    if (Test-Path $nodeDir) { Remove-Item $nodeDir -Recurse -Force }
    if (Test-Path $serverDir) {
        # Keep the local database across upgrades.
        Get-ChildItem $serverDir -Exclude 'revit-data.db' | Remove-Item -Recurse -Force
    }
    New-Item -ItemType Directory -Path $serverDir -Force | Out-Null
    Copy-Item (Join-Path $PackageRoot 'node') $InstallRoot -Recurse
    Copy-Item (Join-Path $PackageRoot 'server\*') $serverDir -Recurse -Force
    foreach ($file in 'package-info.json', 'uninstall.ps1', 'uninstall.cmd') {
        $source = Join-Path $PackageRoot $file
        if (Test-Path $source) { Copy-Item $source $InstallRoot -Force }
    }
    # Files extracted from a downloaded zip carry Mark-of-the-Web.
    Get-ChildItem $InstallRoot -Recurse -File | Unblock-File

    $probe = "require('better-sqlite3')(':memory:').close(); console.log(process.version)"
    Push-Location (Join-Path $InstallRoot 'server')
    try { $nodeVersion = & $NodeExe -e $probe } finally { Pop-Location }
    if ($LASTEXITCODE -ne 0) { throw 'The bundled Node.js failed to load the MCP server dependencies.' }
    Write-Ok "Node.js $nodeVersion, server dependencies load"
}

function Get-PreviousEnabledState([string]$RegistryPath) {
    $state = @{}
    if (-not (Test-Path $RegistryPath)) { return $state }
    try {
        $previous = Read-JsonFile $RegistryPath
        foreach ($command in @($previous.commands)) { $state[$command.commandName] = [bool]$command.enabled }
    }
    catch { Write-Warn "Ignoring unreadable $RegistryPath" }
    return $state
}

function Test-CommandEnabled([string]$Name, [hashtable]$Previous) {
    if ($Name -eq $CodeExecutionCommand -and $EnableCodeExecution) { return $true }
    if ($Previous.ContainsKey($Name)) { return $Previous[$Name] }
    return ($Name -ne $CodeExecutionCommand)
}

function New-CommandRegistry([string]$CommandsDir, [string]$Year, [hashtable]$Previous) {
    $manifest = Read-JsonFile (Join-Path $CommandsDir 'RevitMCPCommandSet\command.json')
    $commands = foreach ($command in $manifest.commands) {
        [ordered]@{
            commandName            = $command.commandName
            assemblyPath           = "RevitMCPCommandSet\{VERSION}\$($command.assemblyPath)"
            enabled                = (Test-CommandEnabled $command.commandName $Previous)
            supportedRevitVersions = @($Year)
            developer              = $manifest.developer
            description            = $command.description
        }
    }
    $registry = [ordered]@{
        commands = @($commands)
        settings = [ordered]@{ logLevel = 'Info'; port = 8080 }
    }
    Write-JsonFile (Join-Path $CommandsDir 'commandRegistry.json') $registry
}

function Install-AddIn([string]$Year) {
    $addinsDir = Join-Path $env:APPDATA "Autodesk\Revit\Addins\$Year"
    $pluginDir = Join-Path $addinsDir 'revit_mcp_plugin'
    $registryPath = Join-Path $pluginDir 'Commands\commandRegistry.json'
    New-Item -ItemType Directory -Path $addinsDir -Force | Out-Null
    # Re-install keeps the user's enabled/disabled commands and the Logs folder.
    $previous = Get-PreviousEnabledState $registryPath
    if (Test-Path $pluginDir) {
        Get-ChildItem $pluginDir -Exclude 'Logs' | Remove-Item -Recurse -Force
    }

    Copy-Item (Join-Path $PackageRoot "addin\$Year\*") $addinsDir -Recurse -Force
    Get-ChildItem $pluginDir -Recurse -File | Unblock-File
    Unblock-File (Join-Path $addinsDir 'mcp-servers-for-revit.addin')

    New-CommandRegistry -CommandsDir (Join-Path $pluginDir 'Commands') -Year $Year -Previous $previous
    Write-Ok "Revit $Year add-in installed in $addinsDir"
}

function Get-ClaudeDesktopConfigPaths {
    $paths = @(Join-Path $env:APPDATA 'Claude\claude_desktop_config.json')
    # Microsoft Store (MSIX) builds of Claude Desktop use a virtualized AppData.
    $msix = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue
    foreach ($pkg in $msix) {
        $paths += Join-Path $pkg.FullName 'LocalCache\Roaming\Claude\claude_desktop_config.json'
    }
    return $paths
}

function Set-ClaudeDesktopConfig([string]$ConfigPath) {
    $config = New-Object PSObject
    if (Test-Path $ConfigPath) {
        $parsed = Read-JsonFile $ConfigPath
        if ($null -ne $parsed) { $config = $parsed }
        if ($config -isnot [System.Management.Automation.PSCustomObject]) { throw 'root is not a JSON object' }
        Copy-Item $ConfigPath "$ConfigPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
    }
    if (-not ($config.mcpServers -is [System.Management.Automation.PSCustomObject])) {
        if ($config.PSObject.Properties['mcpServers'] -and $null -ne $config.mcpServers) {
            throw "'mcpServers' is not a JSON object"
        }
        $config | Add-Member -NotePropertyName mcpServers -NotePropertyValue (New-Object PSObject) -Force
    }
    $entry = [ordered]@{ command = $NodeExe; args = @($ServerEntry) }
    $config.mcpServers | Add-Member -NotePropertyName $McpName -NotePropertyValue $entry -Force
    Write-JsonFile $ConfigPath $config
    Write-Ok "Claude Desktop: $ConfigPath"
}

function Set-ClaudeCodeConfig {
    $claude = Get-Command claude -ErrorAction SilentlyContinue
    if (-not $claude) { return }
    # Windows PowerShell turns native stderr into a terminating error under 'Stop'.
    $ErrorActionPreference = 'Continue'
    & $claude.Source mcp remove $McpName --scope user 2>&1 | Out-Null
    & $claude.Source mcp add $McpName --scope user -- $NodeExe $ServerEntry | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Ok 'Claude Code: user-scope MCP server added' }
    else { Write-Warn "Claude Code: 'claude mcp add' failed (exit $LASTEXITCODE)" }
}

function Register-Clients {
    Write-Step 'Registering the MCP server in Claude'
    $desktopFound = $false
    foreach ($path in Get-ClaudeDesktopConfigPaths) {
        if (-not (Test-Path (Split-Path -Parent $path))) { continue }
        $desktopFound = $true
        try { Set-ClaudeDesktopConfig $path }
        catch { Write-Warn "Claude Desktop config not updated ($path): $($_.Exception.Message). Fix the file and re-run." }
    }
    if (-not $desktopFound) { Write-Warn 'Claude Desktop not found: install it, start it once, then re-run this installer.' }
    try { Set-ClaudeCodeConfig }
    catch { Write-Warn "Claude Code not configured: $($_.Exception.Message)" }
}

# --- main ---------------------------------------------------------------------

Assert-Prerequisites
$years = Get-TargetRevitVersions
Install-Runtime

Write-Step "Installing the Revit add-in for: $($years -join ', ')"
foreach ($year in $years) { Install-AddIn $year }
if ($EnableCodeExecution) { Write-Warn "$CodeExecutionCommand is ENABLED: the AI can run arbitrary C# in Revit." }

if ($SkipClaudeConfig) { Write-Warn 'Claude configuration skipped (-SkipClaudeConfig).' }
else { Register-Clients }

Write-Host ''
Write-Host 'Installation complete.' -ForegroundColor Green
Write-Host '  1. Restart Claude Desktop (quit it from the tray icon).'
Write-Host '  2. Start Revit; on the "unsigned add-in" prompt choose "Always Load".'
Write-Host '  3. Open a project, Add-Ins tab > "Revit MCP Plugin" > click "Revit MCP Switch".'
Write-Host '  4. Ask Claude: "say hello in Revit".'
