#!/usr/bin/env python3
"""Proves that an upgrade keeps the portal: a file uploaded before it has to come back unchanged after it.

    upgrade_marker.py create FILE   log in as the owner, upload a marker file, save its id and content to FILE
    upgrade_marker.py check  FILE   the wizard is not pending, the same owner logs in, the marker is unchanged

The smoke tests cannot show this: on an empty database they would create a new portal and pass.
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "tests" / "smoke"))

from support import endpoints  # noqa: E402
from support.auth import owner_token  # noqa: E402
from support.client import Portal, expect_ok  # noqa: E402
from support.config import BASE_URL, PORTAL_READY_INTERVAL, PORTAL_READY_TIMEOUT  # noqa: E402
from support.constants import Field  # noqa: E402
from support.files import download_file, unique_content, upload_file  # noqa: E402
from support.readiness import wait_until_ready  # noqa: E402


def main(action, state):
    portal = Portal(BASE_URL)
    wait_until_ready(portal, PORTAL_READY_TIMEOUT, PORTAL_READY_INTERVAL)
    settings = expect_ok(portal.get(endpoints.SETTINGS), "read settings")
    if settings.get(Field.WIZARD_TOKEN):
        sys.exit("::error::the first-run wizard is pending: the portal does not exist")
    admin = portal.with_token(owner_token(portal, settings))

    if action == "create":
        content = unique_content("before the upgrade")
        uploaded = upload_file(admin, "upgrade-marker.txt", content)
        state.write_text(json.dumps({"id": uploaded[Field.ID], "content": content.hex()}))
        print(f"[OK] marker file {uploaded[Field.ID]} uploaded")
    else:
        saved = json.loads(state.read_text())
        if download_file(admin, saved["id"]) != bytes.fromhex(saved["content"]):
            sys.exit(f"::error::marker file {saved['id']} has changed during the upgrade")
        print(f"[OK] the portal survived the upgrade: same owner, marker file {saved['id']} is unchanged")


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("create", "check"):
        sys.exit(__doc__)
    main(sys.argv[1], Path(sys.argv[2]))
