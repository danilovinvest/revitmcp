# Upstream

This repository vendors [mcp-servers-for-revit](https://github.com/mcp-servers-for-revit/mcp-servers-for-revit)
(MIT, see `LICENSE`) for internal OMPT deployment.

| Field | Value |
|---|---|
| Upstream repo | https://github.com/mcp-servers-for-revit/mcp-servers-for-revit |
| Imported commit | `86cf7057785f2423fc0d0892c9a5d9c93deb1aa3` (2026-04-05) |
| Imported on | 2026-12-04 |

OMPT-specific changes live in `ompt/` and in commits after the import commit.

To pull a newer upstream version:

```bash
git remote add upstream https://github.com/mcp-servers-for-revit/mcp-servers-for-revit.git  # once
git fetch upstream
git diff 86cf705 upstream/main | git apply -3   # apply upstream changes since the import
```

Then update the "Imported commit" row above.
