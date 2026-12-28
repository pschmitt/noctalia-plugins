#!/usr/bin/env python3
"""Print the automations, scripts, scenes and groups that reference an entity.

Home Assistant only exposes its "related" search over the websocket API
(`search/related`), which Noctalia's Luau runtime cannot speak, so the service
runs this helper instead.

Usage: search-related.py SERVER_FILE TOKEN_FILE ENTITY_ID [--insecure]
Output: one `<type>\t<entity_id>` line per related entity.
"""

import sys

from ha_client import HomeAssistant

TYPES = ("automation", "script", "scene", "group")


def main(argv):
    if len(argv) < 4:
        print("usage: search-related.py SERVER_FILE TOKEN_FILE ENTITY_ID [--insecure]", file=sys.stderr)
        return 2
    entity_id = argv[3]
    ws = HomeAssistant(argv[1], argv[2], "--insecure" in argv[4:]).websocket()
    result = ws.call(1, {"type": "search/related", "item_type": "entity", "item_id": entity_id}) or {}
    for kind in TYPES:
        for related_id in sorted(result.get(kind) or []):
            if related_id != entity_id:
                print(f"{kind}\t{related_id}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except Exception as error:  # noqa: BLE001 -- surfaced to the panel verbatim
        print(error, file=sys.stderr)
        sys.exit(1)
