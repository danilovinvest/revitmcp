# OMPT deployment

Scripts that turn this repository into a single zip that installs on any
workstation with Revit, without Node.js, npm, .NET SDK or admin rights.

## What a workstation gets

| Component | Location |
|---|---|
| Portable `node.exe` + compiled MCP server (prod `node_modules`) | `%LOCALAPPDATA%\OMPT\RevitMCP\` |
| Revit add-in + command set, per installed Revit year | `%APPDATA%\Autodesk\Revit\Addins\<year>\` |
| Pre-enabled command registry (`send_code_to_revit` off) | `...\revit_mcp_plugin\Commands\commandRegistry.json` |
| MCP entry `revit` | Claude Desktop config (classic and MSIX paths) and Claude Code user scope, if `claude` is on `PATH` |

Revit itself ships the runtimes the add-in needs (.NET Framework 4.8 for
2020-2024, .NET 8 for 2025-2026).

## Building the package

On a Windows x64 machine with the .NET 8 SDK and Visual Studio Build Tools
(".NET desktop build tools" workload; only needed for Revit 2020-2024):

```powershell
./ompt/build-package.ps1                          # all Revit versions
./ompt/build-package.ps1 -RevitVersions 2024,2025 # only the ones OMPT uses
```

Output: `dist/ompt-revit-mcp-<version>-<commit>.zip`. The script downloads the
latest Node.js 22 release, checks its SHA-256 against `SHASUMS256.txt`, and
builds the server with that exact Node so `better-sqlite3`'s native binary
matches the bundled runtime.

Without a Windows machine, use the `OMPT package` workflow: a manual run attaches
the zip to the run as an artifact; pushing an `ompt-v*` tag also publishes it as
a GitHub Release (direct download, no nested zip).

## Deploying

Copy the zip to the workstation (or a network share), extract it, double-click
`install.cmd`. End-user instructions are in `LISEZMOI.txt` (French).

Re-running the installer upgrades in place and keeps `server\revit-data.db`.

## OMPT changes to upstream

- `plugin/Core/SocketService.cs`: the plugin socket listens on `127.0.0.1`
  instead of every interface. Upstream exposes port 8080 to the LAN, which,
  combined with `send_code_to_revit`, lets any host on the network run code
  inside Revit.
- `plugin/Core/Application.cs`: the MCP service starts on Revit's
  `ApplicationInitialized` event; the **Revit MCP Switch** button still toggles it.
- `.github/workflows/release.yml` removed (it publishes to the public npm
  package); replaced by `ompt-package.yml`.

## Known limits

- The add-in is unsigned: Revit asks once per workstation to "Always Load".
- Port 8080 is hard-coded on both sides.
- `install.ps1` / `uninstall.ps1` have not been run on a real workstation yet
  from this repo; test on one machine before rolling out.
