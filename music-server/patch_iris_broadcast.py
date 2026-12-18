#!/usr/bin/env python3
"""Make Iris's broadcast() survive a dead websocket.

Upstream Iris (3.70.0) keeps every browser connection in a dict and, when a
new one opens, broadcasts "connection_added" to all of them. If any entry is
a socket that closed without on_close removing it, write_message raises
WebSocketClosedError, the new connection's open() fails, and that connection
is left dead in the dict too. From then on no browser gets a working socket
and Iris sits on its welcome screen forever (found 2026-12-18: 1,144 errors
in two hours). The patch skips a dead socket and drops it from the dict.

Idempotent. Exits 1 if Iris's code no longer matches, so setup.sh says so.
Usage: python3 patch_iris_broadcast.py [path/to/mopidy_iris/core.py]
"""
import os
import sys

MARKER = "# server-config: drop dead websocket"

OLD_LOOP = """        for connection in self.connections.values():

            send_to_this_connection = True"""
NEW_LOOP = """        for connection in list(self.connections.values()):

            send_to_this_connection = True"""

OLD_SEND = """            if send_to_this_connection:
                connection["connection"].write_message(json_encode(message))"""
NEW_SEND = """            if send_to_this_connection:
                try:
                    connection["connection"].write_message(json_encode(message))
                except tornado.websocket.WebSocketClosedError:  """ + MARKER + """
                    self.connections.pop(connection["connection_id"], None)"""

IMPORT = "import tornado.web\n"
NEW_IMPORT = "import tornado.web\nimport tornado.websocket\n"


def main():
    if len(sys.argv) > 1:
        path = sys.argv[1]
    else:
        import mopidy_iris
        path = os.path.join(os.path.dirname(mopidy_iris.__file__), "core.py")

    with open(path) as f:
        src = f.read()

    if MARKER in src:
        print(f"  Iris broadcast patch already applied: {path}")
        return 0

    for needle in (OLD_LOOP, OLD_SEND, IMPORT):
        if src.count(needle) != 1:
            print(f"  WARNING: Iris code changed, broadcast patch not applied: {path}")
            return 1

    src = src.replace(OLD_LOOP, NEW_LOOP).replace(OLD_SEND, NEW_SEND)
    src = src.replace(IMPORT, NEW_IMPORT)
    compile(src, path, "exec")

    with open(path, "w") as f:
        f.write(src)
    print(f"  Patched Iris broadcast to drop dead websockets: {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
