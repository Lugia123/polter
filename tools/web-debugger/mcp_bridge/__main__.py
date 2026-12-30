"""Launch the offline Web Debugger MCP demo."""

import argparse
import sys

from session import Access, Caller, Sessions, Target

from . import serve


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--demo", action="store_true", required=True,
                        help="serve a built-in synthetic diagnostic")
    parser.parse_args()

    caller = Caller(1, "synthetic-terminal")
    target = Target("synthetic-browser", "synthetic-page", "synthetic-document")
    sessions = Sessions()
    generation = sessions.authorize(target=target, task=caller.task)
    lease = sessions.grant(generation, caller=caller, access=Access.READ, ttl_ms=300_000)
    serve(
        sys.stdin.buffer, sys.stdout.buffer,
        snapshot=(
            b'{"v":1,"event":"diagnostic","requestId":"p0-1",'
            b'"errors":[{"code":"HTTP_422"}],"dom":{"buttons":1},"breakpoint":false,'
            b'"service":{"match":"matched","status":422,"reason":"quantity_missing"}}'
        ),
        sessions=sessions, lease=lease, caller=caller, target=target,
    )


if __name__ == "__main__":
    main()
