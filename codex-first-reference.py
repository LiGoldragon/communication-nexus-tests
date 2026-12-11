"""Drive the production Codex First binary in a throwaway shell-free app server.

This uses the native MCP tool-call RPC, not a model turn or a shell command
inside the harness. It never reads the live configuration or its credentials.
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


def encode(value):
    return json.dumps(value, ensure_ascii=False)


def call(process, request_id, method, params):
    process.stdin.write(encode({
        "jsonrpc": "2.0", "id": request_id, "method": method, "params": params,
    }) + "\n")
    process.stdin.flush()
    for line in process.stdout:
        message = json.loads(line)
        if message.get("id") != request_id:
            continue
        if "error" in message:
            raise RuntimeError(f"{method}: {message['error']}")
        return message["result"]
    raise RuntimeError(f"app-server exited during {method}")


def time_limit(_signal, _frame):
    raise TimeoutError("isolated Codex First did not answer the local MCP call")


def main():
    codex, mcp, tool_argument, request = sys.argv[1:]
    with tempfile.TemporaryDirectory(prefix="direction-codex-first-") as temporary:
        home = Path(temporary)
        config_home = os.environ["XDG_CONFIG_HOME"]
        runtime = os.environ["XDG_RUNTIME_DIR"]
        (home / "config.toml").write_text(
            'sandbox_mode = "read-only"\n'
            'approval_policy = "never"\n'
            '[features]\n'
            'shell_tool = false\n'
            'shell_snapshot = false\n'
            'multi_agent = false\n'
            '[features.multi_agent_v2]\n'
            'enabled = false\n'
            'disable_native_tools = true\n'
            '[mcp_servers.direction_matrix]\n'
            f'command = {encode(mcp)}\n'
            f'args = [{encode(tool_argument)}]\n'
            'enabled_tools = ["direction_matrix"]\n'
            '[mcp_servers.direction_matrix.env]\n'
            f'XDG_CONFIG_HOME = {encode(config_home)}\n'
            f'XDG_RUNTIME_DIR = {encode(runtime)}\n'
        )
        child_env = {
            "PATH": os.environ["PATH"],
            "HOME": temporary,
            "CODEX_HOME": temporary,
            "XDG_CONFIG_HOME": config_home,
            "XDG_RUNTIME_DIR": runtime,
            "TMPDIR": temporary,
        }
        with (home / "stderr").open("w+") as logs:
            process = subprocess.Popen(
                [codex, "app-server", "--listen", "stdio://"],
                cwd=home, env=child_env, stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=logs, text=True, encoding="utf-8",
            )
            signal.signal(signal.SIGALRM, time_limit)
            signal.alarm(35)
            try:
                call(process, 1, "initialize", {
                    "clientInfo": {"name": "direction-fixture", "version": "1"},
                    "capabilities": {"experimentalApi": True},
                })
                process.stdin.write('{"jsonrpc":"2.0","method":"initialized"}\n')
                process.stdin.flush()
                thread = call(process, 2, "thread/start", {
                    "cwd": temporary, "ephemeral": True,
                    "sandbox": "read-only", "approvalPolicy": "never",
                })
                response = call(process, 3, "mcpServer/tool/call", {
                    "threadId": thread["thread"]["id"], "server": "direction_matrix",
                    "tool": "direction_matrix", "arguments": {"request": request},
                })
                (text,) = [item["text"] for item in response["content"] if item["type"] == "text"]
                print(text)
            finally:
                signal.alarm(0)
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    main()
