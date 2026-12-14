#!/usr/bin/env python3
"""Tiny newline-delimited JSON-RPC MCP fixture for mcp_resources.sh."""
import json
import sys
from urllib.parse import unquote


def respond(message):
    method = message.get("method")
    params = message.get("params") or {}
    request_id = message.get("id")
    if method == "initialize":
        result = {
            "protocolVersion": "2025-03-26",
            "capabilities": {"resources": {}},
            "serverInfo": {"name": "mcp-resource-fixture", "version": "1"},
        }
    elif method == "notifications/initialized":
        return None
    elif method == "resources/list":
        result = {"resources": [{"uri": "repo://files/README.md", "name": "README.md", "mimeType": "text/plain"}]}
        if params.get("cursor") == "page-2":
            result = {"resources": [{"uri": "repo://files/second.txt", "name": "second.txt", "mimeType": "text/plain"}]}
        else:
            result["nextCursor"] = "page-2"
    elif method == "tools/list":
        if params.get("cursor") == "tools-2":
            result = {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]}
        else:
            result = {"tools": [], "nextCursor": "tools-2"}
    elif method == "tools/call":
        result = {"content": [{"type": "text", "text": json.dumps(params.get("arguments", {}))}, {"type": "image", "data": "AAEC", "mimeType": "image/png"}], "isError": params.get("name") == "error"}
        if params.get("name") == "error":
            result["content"] = [{"type": "text", "text": "fixture tool failure"}]
    elif method == "resources/templates/list":
        result = {"resourceTemplates": [{"uriTemplate": "repo://files/{path}", "name": "repository file", "description": "Read a repository-relative file."}]}
    elif method == "resources/read":
        uri = params.get("uri", "")
        path = unquote(uri[len("repo://files/"):]) if uri.startswith("repo://files/") else ""
        if uri == "repo://rpc-error" or path == "__error__":
            return {"jsonrpc": "2.0", "id": request_id, "error": {"code": -32001, "message": "fixture read failed"}}
        if uri == "repo://binary" or path == "__binary__":
            contents = [{"uri": uri, "mimeType": "application/octet-stream", "blob": "AAEC"}]
        elif uri.startswith("repo://files/"):
            contents = [{"uri": uri, "mimeType": "text/plain", "text": "fixture file: " + path}]
        else:
            contents = [{"uri": uri, "mimeType": "text/plain", "text": "fixture resource: " + uri}]
        result = {"contents": contents}
    else:
        return {"jsonrpc": "2.0", "id": request_id, "error": {"code": -32601, "message": "method not found: " + str(method)}}
    return {"jsonrpc": "2.0", "id": request_id, "result": result}


for line in sys.stdin:
    try:
        response = respond(json.loads(line))
        if response is not None:
            print(json.dumps(response, ensure_ascii=False), flush=True)
    except Exception as exc:  # keep protocol failures visible as JSON-RPC errors
        print(json.dumps({"jsonrpc": "2.0", "id": None, "error": {"code": -32603, "message": str(exc)}}), flush=True)
