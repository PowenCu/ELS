# ELS — Elba Language Server

Language server for the [Elba](https://github.com/PowenCu/elba) programming language.

This folder is the second root of the `elba.code-workspace` multi-root workspace
(`elba` + `ELS`). The server is implemented in Zig and reuses the Elba compiler
frontend (lexer/parser/typechecker) via the `elba_frontend` module exported by
the `elba` package — no frontend code is duplicated here.

## Layout

```
ELS/
├── src/
│   └── main.zig        # LSP server (stdio JSON-RPC transport)
├── vscode/             # VS Code extension client
│   ├── package.json
│   ├── src/extension.ts
│   ├── syntaxes/elba.tmLanguage.json
│   └── snippets/elba.json
├── build.zig
├── build.zig.zon       # depends on ../elba (path dependency)
└── smoke_test.py       # end-to-end LSP smoke test over stdio
```

## Features

- **Diagnostics** on open/change/save: lexical errors (invalid characters,
  unterminated strings), parse errors with ranges, and **all** type errors
  (checking continues past the first failure) with precise messages
  (e.g. `Variable 'y' declared as 'int' but initialized with 'str'`) and
  diagnostic codes (`type-mismatch`, `undefined-variable`, …).
- **Hover**: rich markdown with fenced signatures, inferred types, and
  documentation — doc comments (`//` blocks above a declaration) for user
  code, built-in documentation for all compiler builtins.
- **Completion** (context-aware):
  - expressions: keywords, builtins (with documentation), in-scope names,
    and snippets
  - after `.`: fields/methods of the receiver's struct type
  - in type position (`:`, `->`, `[`, `<`, `|`, `is`, `as`): primitive
    types, `Result`/`Future`, structs, and aliases
  - in import strings (`take "..."`): `.elba` files in the directory plus
    the `std/` modules
- **Signature help**: active parameter highlighting inside function and
  builtin calls, with documentation.
- **Go to definition** for variables, functions, structs, fields, methods.
- **Document symbols** outline for top-level declarations.

Transport is Content-Length framed JSON-RPC 2.0 over stdin/stdout; all
logging goes to stderr. The server suppresses frontend diagnostic printing
(`typechecker.suppress_diagnostics`) so stdout stays clean for the protocol.

## Build

```powershell
zig build
zig build test
```

Produces `zig-out/bin/els.exe` (Windows) or `zig-out/bin/els`.

## Smoke test

```powershell
python smoke_test.py
```

Drives the server over stdio: initialize, didOpen/didChange diagnostics,
hover, completion, document symbols, definition, shutdown/exit.

## VS Code extension

See [vscode/README.md](vscode/README.md). In short:

```powershell
cd vscode
npm install
npm run compile
```

Then press `F5` in VS Code, or `npm run package` to build a `.vsix`.
The extension auto-detects the server at `../zig-out/bin/els` in this
development layout; set `elba.server.path` to override.
