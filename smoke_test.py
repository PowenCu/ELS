import subprocess, json, sys, os

ELS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "zig-out", "bin", "els.exe")
if not os.path.exists(ELS):
    print("els.exe not found; run 'zig build' first", file=sys.stderr)
    sys.exit(1)

proc = subprocess.Popen([ELS], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

def send(obj):
    body = json.dumps(obj).encode()
    proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    proc.stdin.flush()

def read_exact(n):
    chunks = []
    remaining = n
    while remaining > 0:
        chunk = proc.stdout.read(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)

def read_msg():
    headers = {}
    while True:
        line = proc.stdout.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        k, _, v = line.partition(b":")
        headers[k.strip().lower()] = v.strip()
    length = int(headers[b"content-length"])
    body = read_exact(length)
    return json.loads(body)

try:
    send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"processId": None, "rootUri": None, "capabilities": {}}})
    resp = read_msg()
    print("initialize ->", resp["result"]["serverInfo"])
    assert resp["result"]["serverInfo"]["name"] == "els"

    send({"jsonrpc": "2.0", "method": "initialized", "params": {}})

    uri = "file:///C:/tmp/test.elba"
    text = "const x: int = 42;\nprintln(x);\n"
    send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": uri, "languageId": "elba", "version": 1, "text": text}}})
    diag = read_msg()
    print("didOpen diagnostics:", len(diag["params"]["diagnostics"]))
    assert len(diag["params"]["diagnostics"]) == 0, diag

    bad = 'const y: int = "hello";\n'
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 2}, "contentChanges": [{"text": bad}]}})
    diag2 = read_msg()
    print("didChange (type error) diagnostics:", len(diag2["params"]["diagnostics"]), diag2["params"]["diagnostics"])
    assert len(diag2["params"]["diagnostics"]) >= 1

    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 3}, "contentChanges": [{"text": text}]}})
    read_msg()

    send({"jsonrpc": "2.0", "id": 2, "method": "textDocument/hover", "params": {"textDocument": {"uri": uri}, "position": {"line": 0, "character": 7}}})
    hover = read_msg()
    print("hover ->", hover["result"]["contents"]["value"])
    assert "int" in hover["result"]["contents"]["value"]

    send({"jsonrpc": "2.0", "id": 3, "method": "textDocument/completion", "params": {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 0}}})
    comp = read_msg()
    comp_items = comp["result"]["items"] if isinstance(comp["result"], dict) else comp["result"]
    print("completion ->", len(comp_items), "items")
    assert len(comp_items) >= 5
    # Builtins carry documentation now.
    assert any("documentation" in it for it in comp_items), "expected documented completions"

    # Member completion after a dot offers struct fields.
    member_text = "struct Point { x: int; y: int; }\nconst p: Point = Point { x: 1; y: 2 };\nprintln(p.\n"
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 4}, "contentChanges": [{"text": member_text}]}})
    read_msg()
    send({"jsonrpc": "2.0", "id": 33, "method": "textDocument/completion", "params": {"textDocument": {"uri": uri}, "position": {"line": 2, "character": 10}}})
    mcomp = read_msg()
    m_items = mcomp["result"]["items"] if isinstance(mcomp["result"], dict) else mcomp["result"]
    labels = [it["label"] for it in m_items]
    print("member completion ->", labels)
    assert "x" in labels and "y" in labels

    # Signature help inside a call.
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 5}, "contentChanges": [{"text": text}]}})
    read_msg()
    send({"jsonrpc": "2.0", "id": 34, "method": "textDocument/signatureHelp", "params": {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 8}}})
    sig = read_msg()
    print("signatureHelp ->", sig["result"]["signatures"][0]["label"])
    assert "println" in sig["result"]["signatures"][0]["label"]

    send({"jsonrpc": "2.0", "id": 4, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": uri}}})
    syms = read_msg()
    print("documentSymbol ->", len(syms["result"]), "item(s)")
    assert len(syms["result"]) >= 1

    send({"jsonrpc": "2.0", "id": 5, "method": "textDocument/definition", "params": {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 8}}})
    defn = read_msg()
    print("definition ->", defn["result"])
    assert defn["result"] is not None

    # References: x appears twice (decl + use).
    send({"jsonrpc": "2.0", "id": 6, "method": "textDocument/references", "params": {"textDocument": {"uri": uri}, "position": {"line": 0, "character": 7}, "context": {"includeDeclaration": True}}})
    refs = read_msg()
    print("references ->", len(refs["result"]), "item(s)")
    assert len(refs["result"]) >= 2

    # Rename x -> total.
    send({"jsonrpc": "2.0", "id": 7, "method": "textDocument/rename", "params": {"textDocument": {"uri": uri}, "position": {"line": 0, "character": 7}, "newName": "total"}})
    ren = read_msg()
    edits = list(ren["result"]["changes"].values())[0]
    print("rename ->", len(edits), "edit(s)")
    assert len(edits) >= 2 and all(e["newText"] == "total" for e in edits)

    # Formatting returns edits (or null if already formatted).
    send({"jsonrpc": "2.0", "id": 8, "method": "textDocument/formatting", "params": {"textDocument": {"uri": uri}, "options": {"tabSize": 4, "insertSpaces": True}}})
    fmt = read_msg()
    print("formatting ->", "null" if fmt["result"] is None else f"{len(fmt['result'])} edit(s)")

    # Inlay hints include parameter names at call sites.
    send({"jsonrpc": "2.0", "id": 9, "method": "textDocument/inlayHint", "params": {"textDocument": {"uri": uri}, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 2, "character": 0}}}})
    hints = read_msg()
    print("inlayHint ->", len(hints["result"]) if hints["result"] else 0, "hint(s)")

    # Code actions on an undefined variable offer a declaration.
    undef_text = "println(missing);\n"
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 6}, "contentChanges": [{"text": undef_text}]}})
    read_msg()
    send({"jsonrpc": "2.0", "id": 10, "method": "textDocument/codeAction", "params": {"textDocument": {"uri": uri}, "range": {"start": {"line": 0, "character": 8}, "end": {"line": 0, "character": 15}}, "context": {"diagnostics": []}}})
    acts = read_msg()
    print("codeAction ->", len(acts["result"]) if acts["result"] else 0, "action(s)")
    assert acts["result"] and len(acts["result"]) >= 1
    # Restore valid text for shutdown cleanliness.
    send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": uri, "version": 7}, "contentChanges": [{"text": text}]}})
    read_msg()

    send({"jsonrpc": "2.0", "id": 99, "method": "shutdown", "params": None})
    read_msg()
    send({"jsonrpc": "2.0", "method": "exit"})
    proc.stdin.close()
    proc.wait(timeout=5)
    print("SMOKE TEST PASSED")
finally:
    if proc.poll() is None:
        proc.kill()
