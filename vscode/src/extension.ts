import * as fs from "fs";
import * as path from "path";
import * as vscode from "vscode";
import {
  LanguageClient,
  LanguageClientOptions,
  ServerOptions,
  TransportKind,
} from "vscode-languageclient/node";

let client: LanguageClient | undefined;

function resolveServerPath(context: vscode.ExtensionContext): string {
  const configured = vscode.workspace
    .getConfiguration("elba")
    .get<string>("server.path", "");
  if (configured && configured.trim().length > 0) {
    return configured;
  }

  const exeName = process.platform === "win32" ? "els.exe" : "els";
  const candidates: string[] = [
    // Bundled next to the extension (when packaged with the server).
    path.join(context.extensionPath, "bin", exeName),
    // Development layout: ELS/vscode -> ELS/zig-out/bin/els
    path.join(context.extensionPath, "..", "zig-out", "bin", exeName),
    // Development layout: elba repo sibling (../ELS/zig-out/bin/els)
    path.join(context.extensionPath, "..", "..", "ELS", "zig-out", "bin", exeName),
  ];

  // Workspace-relative locations (works when the extension is installed
  // from a VSIX but the ELS repo is open as a workspace folder).
  for (const folder of vscode.workspace.workspaceFolders ?? []) {
    const root = folder.uri.fsPath;
    candidates.push(path.join(root, "zig-out", "bin", exeName));
    candidates.push(path.join(root, "ELS", "zig-out", "bin", exeName));
    candidates.push(path.join(root, "..", "ELS", "zig-out", "bin", exeName));
    candidates.push(path.join(root, "bin", exeName));
  }

  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) {
      return candidate;
    }
  }
  // Fall back to PATH lookup by the client.
  return exeName;
}

export function activate(context: vscode.ExtensionContext): void {
  const serverPath = resolveServerPath(context);
  const serverArgs = vscode.workspace
    .getConfiguration("elba")
    .get<string[]>("server.args", []);

  const serverOptions: ServerOptions = {
    run: {
      command: serverPath,
      args: serverArgs,
      transport: TransportKind.stdio,
    },
    debug: {
      command: serverPath,
      args: serverArgs,
      transport: TransportKind.stdio,
    },
  };

  const clientOptions: LanguageClientOptions = {
    documentSelector: [{ scheme: "file", language: "elba" }],
    synchronize: {
      fileEvents: vscode.workspace.createFileSystemWatcher("**/*.elba"),
    },
    outputChannelName: "Elba Language Server",
  };

  client = new LanguageClient(
    "elba",
    "Elba Language Server",
    serverOptions,
    clientOptions,
  );

  const restart = vscode.commands.registerCommand(
    "elba.restartServer",
    async () => {
      if (!client) {
        return;
      }
      await client.stop();
      await client.start();
      void vscode.window.showInformationMessage("Elba language server restarted.");
    },
  );
  context.subscriptions.push(restart);

  client.start().then(
    () => {
      // Server started successfully.
    },
    (err) => {
      void vscode.window.showErrorMessage(
        `Failed to start the Elba language server (${serverPath}): ${String(err)}`,
      );
    },
  );
  context.subscriptions.push(client);
}

export function deactivate(): Thenable<void> | undefined {
  if (!client) {
    return undefined;
  }
  return client.stop();
}
