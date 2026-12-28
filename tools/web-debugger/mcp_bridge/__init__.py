"""Read a prebound Web Debugger diagnostic through MCP stdio."""

import json
import re

from session import Access, Denied


MAX_LINE = 8192
PROTOCOL_VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
REQUEST_ID = re.compile(r"p0-[0-9]{1,12}")
TOOLS = [
    {
        "name": name,
        "description": description,
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
        "annotations": {"readOnlyHint": True, "openWorldHint": False},
    }
    for name, description in (
        ("web_status", "Read the status of the bound synthetic snapshot."),
        ("web_diagnose", "Read the bound synthetic diagnostic."),
    )
]


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key] = value
    return result


def _invalid_constant(_value):
    raise ValueError("non-JSON constant")


def _decode(data):
    return json.loads(
        data.decode("utf-8"), object_pairs_hook=_unique_object,
        parse_constant=_invalid_constant,
    )


def _has_keys(value, *keys):
    return isinstance(value, dict) and value.keys() == set(keys)


def _snapshot(line):
    """Validate a single P0 native_host stderr diagnostic before serving it."""
    try:
        if len(line) > MAX_LINE or b"\n" in line.removesuffix(b"\n"):
            raise ValueError
        row = _decode(line)
        if not _has_keys(row, "v", "event", "requestId", "errors", "dom",
                         "breakpoint", "service"):
            raise ValueError
        if (type(row["v"]) is not int or row["v"] != 1
                or row["event"] != "diagnostic"
                or not isinstance(row["requestId"], str)
                or not REQUEST_ID.fullmatch(row["requestId"])
                or type(row["breakpoint"]) is not bool):
            raise ValueError

        errors, dom, service = row["errors"], row["dom"], row["service"]
        if not isinstance(errors, list) or any(
            not _has_keys(item, "code") or item["code"] not in ("HTTP_422", "JS_ERROR")
            for item in errors
        ):
            raise ValueError
        if (not _has_keys(dom, "buttons") or type(dom["buttons"]) is not int
                or dom["buttons"] < 0):
            raise ValueError
        if _has_keys(service, "match"):
            if service["match"] not in ("unavailable", "missing", "ambiguous", "invalid"):
                raise ValueError
        elif not (
            _has_keys(service, "match", "status", "reason")
            and service["match"] == "matched"
            and type(service["status"]) is int and service["status"] == 422
            and service["reason"] in ("quantity_missing", "redacted")
        ):
            raise ValueError
    except (ValueError, RecursionError):
        raise ValueError("invalid synthetic diagnostic snapshot") from None

    return {"errors": errors, "dom": dom, "breakpoint": row["breakpoint"],
            "service": service}


def _error(request_id, code, message):
    return {"jsonrpc": "2.0", "id": request_id,
            "error": {"code": code, "message": message}}


def _tool_result(text, *, error=False):
    return {"content": [{"type": "text", "text": text}], "isError": error}


def serve(stdin, stdout, *, snapshot, sessions, lease, caller, target):
    """Serve one binding over binary streams until EOF.

    The trusted caller supplies the snapshot bytes, active Sessions instance,
    lease, caller and verified target. It serializes revocation and delivery.
    """
    diagnostic = _snapshot(snapshot)
    initialized = False
    ready = False

    def call_tool(name):
        try:
            sessions.check(lease, caller=caller, target=target, access=Access.READ)
            data = {"state": "available"} if name == "web_status" else diagnostic
            result = _tool_result(json.dumps(data, separators=(",", ":")))
            sessions.check(lease, caller=caller, target=target, access=Access.READ)
        except Denied:
            return _tool_result("Access denied or lease expired.", error=True)
        return result

    def handle(request):
        nonlocal initialized, ready
        if (not isinstance(request, dict) or request.get("jsonrpc") != "2.0"
                or not isinstance(request.get("method"), str)):
            return _error(None, -32600, "Invalid Request")

        method = request["method"]
        params = request.get("params", {})
        if "id" not in request:
            if method == "notifications/initialized" and initialized and isinstance(params, dict):
                ready = True
            return None

        request_id = request["id"]
        if type(request_id) not in (int, str):
            return _error(None, -32600, "Invalid Request")
        if not isinstance(params, dict):
            return _error(request_id, -32602, "Invalid params")

        if method == "initialize" and not initialized:
            version = params.get("protocolVersion")
            if not isinstance(version, str):
                return _error(request_id, -32602, "Invalid params")
            initialized = True
            result = {
                "protocolVersion": version if version in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "polter-web-debugger", "version": "0.1.0"},
            }
        elif method == "ping":
            result = {}
        elif method in ("tools/list", "tools/call"):
            if not ready:
                return _error(request_id, -32000, "Server not initialized")
            if method == "tools/list":
                if params.keys() - {"_meta"}:
                    return _error(request_id, -32602, "Invalid params")
                result = {"tools": TOOLS}
            else:
                if (params.keys() - {"name", "arguments", "_meta"}
                        or params.get("name") not in ("web_status", "web_diagnose")
                        or params.get("arguments", {}) != {}):
                    return _error(request_id, -32602, "Invalid tool or arguments")
                result = call_tool(params["name"])
        else:
            return _error(request_id, -32601, "Method not found")
        return {"jsonrpc": "2.0", "id": request_id, "result": result}

    def send(response):
        stdout.write(json.dumps(response, separators=(",", ":")).encode("ascii") + b"\n")
        stdout.flush()

    while line := stdin.readline(MAX_LINE + 1):
        if len(line) > MAX_LINE:
            send(_error(None, -32700, "Message too large"))
            return
        try:
            request = _decode(line)
        except (ValueError, RecursionError):
            send(_error(None, -32700, "Parse error"))
            continue
        response = handle(request)
        if response is not None:
            send(response)
