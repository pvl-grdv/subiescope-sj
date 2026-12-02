"""Locate user-supplied research inputs."""
# SPDX-License-Identifier: GPL-3.0-or-later

import os
from pathlib import Path


def archive_root() -> Path:
    configured = os.environ.get("SUBARUKIT_DATA_ROOT")
    if configured:
        return Path(configured).expanduser().resolve()
    return Path.cwd()
