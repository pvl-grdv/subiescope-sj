# SPDX-License-Identifier: GPL-3.0-or-later
import sys

if sys.version_info < (3, 10):
    print("SubaruKit requires Python 3.10 or newer; install a current Python 3 on this Mac.", file=sys.stderr)
    raise SystemExit(2)

from .cli import main

if __name__ == "__main__":
    raise SystemExit(main())
