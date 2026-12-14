import json, subprocess, pathlib, os
exe = pathlib.Path("zig-out/bin") / ("koko-mcp.exe" if os.name == "nt" else "koko-mcp")
messages = [
    {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}},
    {"jsonrpc":"2.0","method":"notifications/initialized"},
    {"jsonrpc":"2.0","id":2,"method":"tools/list"},
    {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hello"}}},
]
p = subprocess.run([str(exe.resolve())], input="".join(json.dumps(m)+"\n" for m in messages), text=True, capture_output=True, timeout=15, check=True)
replies = [json.loads(line) for line in p.stdout.splitlines()]
assert [r["id"] for r in replies] == [1,2,3], replies
assert replies[1]["result"]["tools"][0]["name"] == "echo"
assert replies[2]["result"]["content"][0]["text"] == "hello"
print("STDIO smoke passed")
