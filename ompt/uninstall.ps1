<#
.SYNOPSIS
    Removes the OMPT Revit MCP bridge for the current user.

.DESCRIPTION
    Removes the add-in from every Revit version, the Claude Desktop / Claude Code
    entries and %LOCALAPPDATA%\OMPT\RevitMCP (including revit-data.db unless
    -KeepData is given).
#>
[CmdletBinding()]
param([switch]$KeepData)

$ErrorActionPreference = 'Stop'

$McpName = 'revit'
$InstallRoot = Join-Path $env:LOCALAPPDATA 'OMPT\RevitMCP'
$Utf8NoBom = New-Object System.Text.UTF8Encoding $false

function Write-Ok([string]$Message) { Write-Host "    OK  $Message" -ForegroundColor Green }

function Remove-AddIns {
    $addinsRoot = Join-Path $env:APPDATA 'Autodesk\Revit\Addins'
    if (-not (Test-Path $addinsRoot)) { return }
    foreach ($yearDir in Get-ChildItem $addinsRoot -Directory) {
        $manifest = Join-Path $yearDir.FullName 'mcp-servers-for-revit.addin'
        $plugin = Join-Path $yearDir.FullName 'revit_mcp_plugin'
        if (-not ((Test-Path $manifest) -or (Test-Path $plugin))) { continue }
        Remove-Item $manifest, $plugin -Recurse -Force -ErrorAction SilentlyContinue
        Write-Ok "Revit $($yearDir.Name) add-in removed"
    }
}

function Write-Warn([string]$Message) { Write-Host "    !!  $Message" -ForegroundColor Yellow }

function Remove-ClaudeDesktopEntry([string]$ConfigPath) {
    if (-not (Test-Path $ConfigPath)) { return }
    # Get-Content reads BOM-less UTF-8 as ANSI on Windows PowerShell 5.1.
    $config = [System.IO.File]::ReadAllText($ConfigPath, $Utf8NoBom) | ConvertFrom-Json
    if (-not ($config.mcpServers -and $config.mcpServers.PSObject.Properties[$McpName])) { return }
    # Only remove an entry this package created.
    if ("$($config.mcpServers.$McpName.command)" -notlike "$InstallRoot\*") {
        Write-Warn "'$McpName' in $ConfigPath does not point to $InstallRoot; left untouched."
        return
    }
    Copy-Item $ConfigPath "$ConfigPath.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"
    $config.mcpServers.PSObject.Properties.Remove($McpName)
    $tmp = "$ConfigPath.tmp"
    [System.IO.File]::WriteAllText($tmp, ($config | ConvertTo-Json -Depth 32), $Utf8NoBom)
    Move-Item $tmp $ConfigPath -Force
    Write-Ok "Claude Desktop entry removed from $ConfigPath"
}

function Remove-ClaudeEntries {
    $paths = @(Join-Path $env:APPDATA 'Claude\claude_desktop_config.json')
    $msix = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue
    foreach ($pkg in $msix) { $paths += Join-Path $pkg.FullName 'LocalCache\Roaming\Claude\claude_desktop_config.json' }
    foreach ($path in $paths) {
        try { Remove-ClaudeDesktopEntry $path }
        catch { Write-Warn "Could not update $path ($($_.Exception.Message)); remove the '$McpName' entry by hand." }
    }

    $claude = Get-Command claude -ErrorAction SilentlyContinue
    if ($claude) {
        $ErrorActionPreference = 'Continue'
        & $claude.Source mcp remove $McpName --scope user 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Ok 'Claude Code entry removed' }
    }
}

if (Get-Process -Name 'Revit' -ErrorAction SilentlyContinue) {
    throw 'Revit is running. Close every Revit window, then run the uninstaller again.'
}
$runtime = Get-Process -Name 'node' -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path -like "$InstallRoot\*" }
if ($runtime) {
    throw 'Claude is using the Revit MCP server. Quit Claude Desktop (tray icon > Quit) and Claude Code, then run the uninstaller again.'
}

Remove-AddIns
Remove-ClaudeEntries

if (Test-Path $InstallRoot) {
    if ($KeepData) {
        Get-ChildItem $InstallRoot -Exclude 'server' | Remove-Item -Recurse -Force
        Get-ChildItem (Join-Path $InstallRoot 'server') -Exclude 'revit-data.db' | Remove-Item -Recurse -Force
        Write-Ok "Runtime removed, data kept in $InstallRoot\server\revit-data.db"
    }
    else {
        Remove-Item $InstallRoot -Recurse -Force
        Write-Ok "$InstallRoot removed"
    }
}

Write-Host 'Uninstall complete. Restart Claude Desktop.' -ForegroundColor Green
