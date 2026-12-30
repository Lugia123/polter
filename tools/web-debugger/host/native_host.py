"""One-shot Native Messaging host for the Web Debugger P0 fixture."""

import argparse
import json
import os
from pathlib import Path
import re
import select
import stat
import struct
import sys


HEADER = struct.Struct("=I")
MAX_FRAME = 4096
MAX_LOG = 1024 * 1024
REQUEST_ID = re.compile(r"p0-[0-9]{1,12}")
EXTENSION_ORIGIN = re.compile(r"chrome-extension://[a-p]{32}/")
ERROR_CODES = {"HTTP_422", "JS_ERROR"}


class InvalidFrame(ValueError):
    pass


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key] = value
    return result


def invalid_constant(_value):
    raise ValueError("non-JSON constant")


def decode(data):
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique_object,
                      parse_constant=invalid_constant)


def read_exact(stream, size):
    data = bytearray()
    while len(data) < size:
        chunk = stream.read(size - len(data))
        if not chunk:
            raise InvalidFrame("truncated_frame")
        data.extend(chunk)
    return data


def receive(stream, chrome):
    size, = HEADER.unpack(read_exact(stream, HEADER.size))
    if not 0 < size <= MAX_FRAME:
        raise InvalidFrame("frame_size")
    payload = read_exact(stream, size)
    # A live Chrome pipe can stay open until it receives the reply.
    if (not chrome or select.select([stream], [], [], 0)[0]) and stream.read(1):
        raise InvalidFrame("trailing_input")
    try:
        report = decode(payload)
    except (ValueError, RecursionError):
        raise InvalidFrame("invalid_json") from None
    if not isinstance(report, dict) or report.keys() != {
        "v", "type", "requestId", "errors", "dom", "breakpoint",
    }:
        raise InvalidFrame("report_schema")
    request_id = report["requestId"]
    if (type(report["v"]) is not int or report["v"] != 1
            or report["type"] != "report"
            or not isinstance(request_id, str) or not REQUEST_ID.fullmatch(request_id)
            or type(report["breakpoint"]) is not bool):
        raise InvalidFrame("report_schema")
    dom = report["dom"]
    if (not isinstance(dom, dict) or dom.keys() != {"buttons"}
            or type(dom["buttons"]) is not int or dom["buttons"] < 0):
        raise InvalidFrame("report_schema")
    errors = report["errors"]
    if not isinstance(errors, list):
        raise InvalidFrame("report_schema")
    for error in errors:
        if (not isinstance(error, dict) or error.keys() != {"code"}
                or not isinstance(error["code"], str) or error["code"] not in ERROR_CODES):
            raise InvalidFrame("report_schema")
    return report


def correlate(log_path, request_id):
    try:
        fd = os.open(log_path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
        with os.fdopen(fd, "rb") as log:
            if not stat.S_ISREG(os.fstat(log.fileno()).st_mode):
                return {"match": "unavailable"}
            data = log.read(MAX_LOG + 1)
    except OSError:
        return {"match": "unavailable"}
    if len(data) > MAX_LOG:
        return {"match": "unavailable"}

    match = None
    for line in data.split(b"\n"):
        try:
            row = decode(line)
        except (ValueError, RecursionError):
            continue
        if not isinstance(row, dict) or row.get("requestId") != request_id:
            continue
        if match is not None:
            return {"match": "ambiguous"}
        match = row

    if match is None:
        return {"match": "missing"}
    if type(match.get("status")) is not int or match["status"] != 422:
        return {"match": "invalid"}
    reason = "quantity_missing" if match.get("reason") == "quantity_missing" else "redacted"
    return {"match": "matched", "status": 422, "reason": reason}


def emit_diagnostic(event):
    print(json.dumps(event, separators=(",", ":")), file=sys.stderr, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--service-log", type=Path, required=True)
    parser.add_argument("--extension-origin")
    parser.add_argument("caller_origin", nargs="?")
    args = parser.parse_args()
    chrome = args.extension_origin is not None
    if (chrome and not EXTENSION_ORIGIN.fullmatch(args.extension_origin)
            or args.caller_origin != args.extension_origin):
        emit_diagnostic({"v": 1, "event": "rejected", "reason": "caller_origin"})
        return 1

    try:
        # No read-ahead so readiness describes all bytes following the frame.
        with os.fdopen(os.dup(sys.stdin.fileno()), "rb", buffering=0) as stream:
            report = receive(stream, chrome)
    except InvalidFrame as error:
        emit_diagnostic({"v": 1, "event": "rejected", "reason": str(error)})
        return 1

    request_id = report["requestId"]
    emit_diagnostic({
        "v": 1,
        "event": "diagnostic",
        "requestId": request_id,
        "errors": report["errors"],
        "dom": report["dom"],
        "breakpoint": report["breakpoint"],
        "service": correlate(args.service_log, request_id),
    })
    reply = json.dumps({"v": 1, "ok": True, "requestId": request_id},
                       separators=(",", ":")).encode("utf-8")
    sys.stdout.buffer.write(HEADER.pack(len(reply)) + reply)
    sys.stdout.buffer.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
