# Elba for VS Code

Language support for [Elba](https://github.com/PowenCu/elba): syntax
highlighting, diagnostics, hover, completion, go-to-definition, and
document symbols, powered by the ELS language server.

## Features

- **Diagnostics** — lex, parse, and all type errors as you type (on open,
  edit, and save), with precise messages and codes in the editor.
- **Hover** — rich markdown signatures, inferred types, doc comments for
  your declarations, and documentation for every builtin.
- **Completion** — context-aware: keywords, builtins (documented), in-scope
  names, and snippets in expressions; struct fields/methods after `.`;
  types in type position; module paths inside `take "..."` imports.
- **Signature help** — active parameter shown while typing call arguments.
- **Go to definition** — jump to declarations of variables, functions,
  structs, fields, and methods.
- **Document symbols** — outline of top-level declarations.
- **Syntax highlighting** and snippets for `.elba` files.

## Requirements

The extension launches the `els` language server binary. Packaged builds
bundle `bin/els` (Windows: `bin/els.exe`) inside the VSIX, so no separate
install is needed. It looks for the server in this order:

1. `elba.server.path` setting (if set)
2. `bin/els` next to the extension (bundled builds)
3. `../zig-out/bin/els` (development layout in this repo)
4. Workspace-relative `zig-out/bin/els` / `ELS/zig-out/bin/els`
5. `els` on your `PATH`

To refresh the bundled binary after rebuilding the server:

```powershell
# from the ELS folder
zig build
Copy-Item zig-out\bin\els.exe vscode\bin\els.exe
```

## Build the server

```powershell
# from the ELS folder (sibling of the elba repo)
zig build
```

This produces `zig-out/bin/els.exe` (Windows) or `zig-out/bin/els`.

## Build the extension

```powershell
npm install
npm run compile
```

Then press `F5` in VS Code to launch an Extension Development Host, or
package a `.vsix`:

```powershell
npm run package
```

## Settings

- `elba.server.path` — path to the `els` executable (empty = auto-detect)
- `elba.server.args` — extra arguments for the server
- `elba.trace.server` — LSP trace level (`off` / `messages` / `verbose`)

## Command

- **Elba: Restart Language Server** — restart the ELS server.
