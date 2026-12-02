#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Public metadata-only probe. No authentication or downloads, no internal storage."""
import argparse
import json
import re
import urllib.error
import urllib.request

DEFAULT = "95441c38ae8c130e/2020-06-08--12-10-17"
ROUTE = re.compile(r"^[0-9a-f]{16}/(?:\d{4}-\d{2}-\d{2}--\d{2}-\d{2}-\d{2}|[0-9a-f]+--[0-9a-f]+)$")

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

def urls(route, segment):
    route = route.replace("|", "/")
    if not ROUTE.fullmatch(route) or not 0 <= segment <= 10000:
        raise ValueError("Expected device/route and nonnegative bounded segment")
    for name in ("rlog.bz2", "rlog.zst"):
        yield "https://commadataci.blob.core.windows.net/openpilotci/" + f"{route}/{segment}/{name}"
    yield "https://huggingface.co/datasets/commaai/commaCarSegments/resolve/main/segments/" + f"{route}/{segment}/rlog.zst"

def check(url):
    opener = urllib.request.build_opener(NoRedirect())
    try:
        with opener.open(urllib.request.Request(url, method="HEAD"), timeout=15) as r:
            return {"url": url, "status": r.status, "length": r.headers.get("Content-Length"),
                    "content_type": r.headers.get("Content-Type")}
    except urllib.error.HTTPError as exc:
        return {"url": url, "status": exc.code, "note": "redirect not followed" if 300 <= exc.code < 400 else "HTTP error"}
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return {"url": url, "error": str(exc)}

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--route", default=DEFAULT)
    ap.add_argument("--segment", type=int, default=0)
    args = ap.parse_args()
    print(json.dumps([check(u) for u in urls(args.route, args.segment)], indent=2))

if __name__ == "__main__":
    main()
