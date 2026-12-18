#!/usr/bin/env python3
"""Try a pin and reply over MCP, or watch for new pins in Reticle Dev."""
import argparse
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


class Client:
    def __init__(self, process):
        self.process = process
        self.sequence = 0

    def send(self, method, params, notify=False):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notify:
            self.sequence += 1
            message["id"] = self.sequence
        print(json.dumps(message), file=self.process.stdin, flush=True)
        if notify:
            return
        for line in self.process.stdout:
            response = json.loads(line)
            if "id" not in response:  # Server notification
                continue
            if response["id"] != self.sequence or "error" in response:
                raise RuntimeError(f"{method} failed. Check the Reticle MCP server version.")
            return response["result"]
        raise RuntimeError("Reticle closed the connection.")

    def call(self, name, **arguments):
        result = self.send("tools/call", {"name": name, "arguments": arguments})
        if result.get("isError"):
            raise RuntimeError(f"{name} failed. Check the pin in Reticle.")
        return json.loads(result["content"][-1]["text"])


def initialize(client):
    client.send("initialize", {
        "protocolVersion": "2025-03-26", "capabilities": {},
        "clientInfo": {"name": "reticle-watch-example", "version": "1.0"},
    })
    client.send("notifications/initialized", {}, notify=True)


def example(client, cli, env):
    """Send a pin through the real CLI and read the reply back from the store."""
    cursor = client.call("reticle_get_all_pending")["lastEventSeq"]
    image = Path(__file__).with_name("fieldwork.png")
    note = "Make the Invite button as tall as the email field."
    # Pixel coordinates start at the top left of the original screenshot.
    result = subprocess.run(
        [cli, "annotate", "--image", image, "--at", "1292,248", "--comment", note, "--json"],
        env=env, stdout=subprocess.PIPE, check=True, timeout=15,
    )
    saved = json.loads(result.stdout)["annotations"][0]

    # Passing the cursor also catches a pin saved just before the watch began.
    batch = client.call("reticle_watch_annotations", sinceSeq=cursor, timeoutSeconds=3)
    if [p["id"] for p in batch["annotations"]] != [saved["id"]]:
        raise RuntimeError("The watcher did not receive the sample pin.")
    pin = batch["annotations"][0]
    print(f"Pin #{pin['pinNumber']}   {pin['comment']}")

    question = "Should the button stay the same width?"
    client.call("reticle_reply", annotationId=pin["id"], body=question, needsClarification=True)
    updated = client.call("reticle_get_annotation", annotationId=pin["id"])["annotation"]
    if updated["status"] != "acknowledged" or not updated["thread"] or updated["thread"][-1]["body"] != question:
        raise RuntimeError("The reply was not saved on the sample pin.")
    print(f"Reply    {updated['thread'][-1]['body']}")
    print(f"Status   {pin['status']} → {updated['status']}")


def watch(client, app, interactive):
    # Establish a cursor before prompting. Ignore existing work, even if pending.
    cursor = client.call("reticle_get_all_pending", app=app)["lastEventSeq"]
    print(f"Watching {json.dumps(app)} for 30 seconds. Add a pin now.", flush=True)
    batch = client.call("reticle_watch_annotations", app=app, sinceSeq=cursor,
                        timeoutSeconds=30, settleSeconds=0.35)
    pins = [p for p in batch["annotations"] if p["status"] == "pending"]
    if not pins:
        print("No new pending pins. Run again to watch another batch.")
    for pin in pins:
        # Treat user-provided notes as text. Escape control characters and skip images.
        print(f"#{int(pin['pinNumber'])} {json.dumps(pin['comment'])}")
        if not interactive or input("Acknowledge this pin? [y/N] ").lower() != "y":
            continue
        client.call("reticle_acknowledge", annotationId=pin["id"])
        print("Acknowledged. Make and verify your changes before resolving.")
        summary = input("Resolution summary (Enter to leave open): ").strip()
        if summary:
            client.call("reticle_resolve", annotationId=pin["id"], summary=summary)
            print("Resolved.")


def find_server(requested):
    if requested is not None:
        server = requested.expanduser().resolve()
        if server.is_file() and os.access(server, os.X_OK):
            return server
        raise ValueError("Choose an executable file for --server.")

    build = Path(__file__).resolve().parents[1] / ".build"
    # SwiftPM's debug directory can be a link within .build.
    if not build.is_symlink():
        for relative in ("debug/reticle-mcp", "Reticle Dev.app/Contents/SharedSupport/bin/reticle-mcp"):
            server = (build / relative).resolve()
            if server.is_relative_to(build) and server.is_file() and os.access(server, os.X_OK):
                return server
    raise ValueError("Run 'make build' first or pass --server PATH.")


def server_environment(temp, dev_store, demo):
    # The server always gets explicit paths, even when supplied with --server.
    if dev_store:
        store = Path.home() / "Library/Application Support/Reticle Dev"
        clips = Path("/tmp/reticle-dev-clips")
        if store.is_symlink() or clips.is_symlink():
            raise ValueError("Refusing a symlink for the development store or clip directory.")
        print("Watching the Reticle Dev store.")
    else:
        store = temp / "store"
        clips = temp / "clips"
        if not demo:
            print("Temporary store. In another terminal, prefix your Reticle CLI command with")
            print(f"RETICLE_HOME={shlex.quote(str(store))} RETICLE_CLIP_DIR={shlex.quote(str(clips))}")
    return {
        "PATH": os.environ.get("PATH", os.defpath),
        "HOME": str(temp), "TMPDIR": str(temp),
        "RETICLE_HOME": str(store), "RETICLE_CLIP_DIR": str(clips),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--app", help="Part of an app name, bundle ID or session title")
    mode.add_argument("--demo", action="store_true", help="Create a sample pin and reply in a temporary store")
    parser.add_argument("--server", type=Path, metavar="PATH", help="Use this executable instead of the local build")
    parser.add_argument("--dev-store", action="store_true", help="Watch the persistent Reticle Dev store")
    parser.add_argument("--interactive", action="store_true", help="Offer to acknowledge and resolve each pin")
    args = parser.parse_args()
    if args.demo and (args.dev_store or args.interactive or args.server):
        parser.error("--demo uses only local builds and a temporary store.")
    if args.app is not None and not args.app.strip():
        parser.error("Choose an app or session.")
    server = find_server(args.server)
    with tempfile.TemporaryDirectory(prefix="reticle-watch-") as temp:
        env = server_environment(Path(temp).resolve(), args.dev_store, args.demo)
        with subprocess.Popen([server], text=True, encoding="utf-8", env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
            try:
                client = Client(process)
                initialize(client)
                if args.demo:
                    cli = server.with_name("reticle")
                    if cli.is_symlink() or not cli.is_file() or not os.access(cli, os.X_OK):
                        raise RuntimeError("Run 'make build' first.")
                    example(client, cli, env)
                else:
                    watch(client, args.app.strip(), args.interactive)
            finally:
                process.stdin.close()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, KeyError, ValueError, EOFError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
