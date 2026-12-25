#!/usr/bin/env python3
"""Start N example servers on 127.0.0.1 for the app's tests, and print them on one line as
`port:code:pin,port:code:pin,...`: each one's port, a pairing code good once, and its key's pin.
After them comes one more server that pairs devices as users, listed twice: with its user1 code,
then with its user2 code. They run until this program is stopped.

The servers share one key, since making a key takes a while in pure Python. Each keeps its own
devices and codes, and its code lasts an hour, longer than any test run.

    python3 tools/serve-examples.py 5

References: example/README.md
"""
import shutil
import sys
import tempfile
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "example"))

import server  # noqa: E402

CODE_LIFE_S = 3600


def main() -> int:
    count = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    folders = [tempfile.TemporaryDirectory(prefix="example-server-") for _ in range(count)]
    paths = [Path(f.name) for f in folders]
    folders.append(tempfile.TemporaryDirectory(prefix="example-server-users-"))
    users_path = Path(folders[-1].name)

    def start(path: Path, users: list[str] | None = None) -> server.ExampleServer:
        return server.ExampleServer("127.0.0.1", "127.0.0.1", 0, path, wait_s=5, code_life_s=CODE_LIFE_S,
                                    users=users).start()

    servers = [start(paths[0])]
    for path in paths[1:] + [users_path]:
        shutil.copy2(paths[0] / "key.pem", path / "key.pem")
    servers += [start(path) for path in paths[1:]]
    with_users = start(users_path, ["user1", "user2"])
    listed = [f"{s.port}:{s.new_code()}:{s.pin}" for s in servers]
    listed += [f"{with_users.port}:{with_users.new_code(user)}:{with_users.pin}" for user in ("user1", "user2")]
    print(",".join(listed), flush=True)
    threading.Event().wait()
    return 0


if __name__ == "__main__":
    sys.exit(main())
