"""Serve a single Native Host diagnostic from a trusted launch binding."""

import argparse
import json
import os
import stat
import sys

from mcp_bridge import MAX_LINE, REQUEST_ID, serve
from session import Access, Caller, Sessions, Target


MAX_LEASE_MS = 300_000


class LaunchParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's default diagnostics can echo paths or binding values.
        self.exit(2, "host_bridge: invalid launch arguments\n")


def read_snapshot(args):
    fd = args.snapshot_fd
    if fd is None:
        fd = os.open(args.snapshot_file, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    elif fd < 3:
        raise ValueError

    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode) or os.lseek(fd, 0, os.SEEK_CUR) != 0:
            raise ValueError
        with os.fdopen(fd, "rb", closefd=False) as stream:
            snapshot = stream.read(MAX_LINE + 1)
    finally:
        os.close(fd)

    if not snapshot or len(snapshot) > MAX_LINE or b"\n" in snapshot.removesuffix(b"\n"):
        raise ValueError
    row = json.loads(snapshot.decode("utf-8"))
    if not isinstance(row, dict) or row.get("requestId") != args.request_id:
        raise ValueError
    # serve checks the full Host schema, including duplicate keys, on these
    # same bytes before accepting any MCP traffic.
    return snapshot


def main(argv=None):
    parser = LaunchParser(description=__doc__, allow_abbrev=False)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--snapshot-file", help="dedicated local regular file")
    source.add_argument("--snapshot-fd", type=int, help="inherited regular file FD (3 or higher)")
    parser.add_argument("--request-id", required=True)
    parser.add_argument("--task", type=int, required=True)
    parser.add_argument("--terminal", required=True)
    parser.add_argument("--browser", required=True)
    parser.add_argument("--page", required=True)
    parser.add_argument("--document", required=True)
    parser.add_argument("--ttl-ms", type=int, required=True, help="read lease, 1–300000 ms")
    args = parser.parse_args(argv)

    try:
        if not REQUEST_ID.fullmatch(args.request_id) or not 1 <= args.ttl_ms <= MAX_LEASE_MS:
            raise ValueError
        caller = Caller(args.task, args.terminal)
        target = Target(args.browser, args.page, args.document)
        snapshot = read_snapshot(args)
    except (OSError, ValueError, OverflowError, RecursionError):
        print("host_bridge: invalid snapshot source or launch binding", file=sys.stderr)
        return 2

    sessions = Sessions()
    generation = sessions.authorize(target=target, task=caller.task)
    lease = sessions.grant(generation, caller=caller, access=Access.READ, ttl_ms=args.ttl_ms)
    try:
        serve(sys.stdin.buffer, sys.stdout.buffer, snapshot=snapshot,
              sessions=sessions, lease=lease, caller=caller, target=target)
    except ValueError:
        print("host_bridge: invalid diagnostic snapshot", file=sys.stderr)
        return 2
    finally:
        sessions.revoke(generation)
    return 0


if __name__ == "__main__":
    sys.exit(main())
