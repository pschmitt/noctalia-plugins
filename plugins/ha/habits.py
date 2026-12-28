#!/usr/bin/env python3
"""Find out what the user does around the same time on most days.

It also finds things they do together, one shortly after the other.

Home Assistant's logbook says who changed an entity. Only changes made by
the user the token belongs to count; automations, wall switches, other people
and devices that change by themselves do not. The log is read in small steps
and only the new part of it, and what was found is kept in a file of its own,
because Home Assistant forgets after a few days (10 by default).

Usage: habits.py SERVER_FILE TOKEN_FILE DATA_FILE [--insecure] ENTITY_ID...
Output, one line per habit, separated by tabs:
`time`, entity, action, `all`, `weekday` or `weekend`, minute of the day, first
minute, last minute, days it happened, days looked at; or
`pair`, entity, action, the entity and action it goes with, times it happened,
times the other one happened.
"""

import datetime
import json
import os
import statistics
import sys
import time
import urllib.error
import urllib.parse

from ha_client import HomeAssistant

DAY = 24 * 3600
FIRST_READ_DAYS = 10
STEP = 12 * 3600
# Noctalia stops a helper after a minute; the rest is read next time.
TIME_LIMIT = 45
KEEP_DAYS = 56
LOOK_BACK_DAYS = 28
# A day of habits starts at 04:00, so a late evening stays one evening.
DAY_START = 4 * 60
# Changes this close together are one attempt; the last one counts.
SETTLE = 10 * 60
WINDOW = 90
MIN_TIMES = 4
# Two things done within this time belong together.
TOGETHER = 10 * 60
MIN_SHARE = 0.6
KINDS = {"all": range(7), "weekday": range(5), "weekend": range(5, 7)}

ON_OFF = {"on": "on", "off": "off"}
ACTIONS = {
    "light": ON_OFF,
    "switch": ON_OFF,
    "fan": ON_OFF,
    "input_boolean": ON_OFF,
    "cover": {"opening": "open", "open": "open", "closing": "close", "closed": "close"},
}


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
        if data.get("version") == 1:
            return data
    except (FileNotFoundError, ValueError):
        pass
    return {"version": 1, "since": None, "read_until": {}, "events": []}


def save(path, data):
    temporary = f"{path}.{os.getpid()}"
    with open(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as handle:
        json.dump(data, handle, separators=(",", ":"))
    os.replace(temporary, path)


def read_log(home, data, entities, user, path):
    """Read what is new, oldest first. Saves after every step."""
    now = time.time()
    deadline = time.monotonic() + TIME_LIMIT
    until = data["read_until"]
    for entity in entities:
        until.setdefault(entity, now - FIRST_READ_DAYS * DAY)
    while time.monotonic() < deadline:
        start = min(until[entity] for entity in entities)
        # A little behind, because the logbook is written with a delay.
        if start >= now - 60:
            break
        batch = [entity for entity in entities if until[entity] <= start + 1]
        later = [until[entity] for entity in entities if until[entity] > start + 1]
        end = min([start + STEP, now - 30, *later])
        begin = datetime.datetime.fromtimestamp(start, datetime.UTC).isoformat()
        query = urllib.parse.urlencode(
            {"entity": ",".join(batch), "end_time": datetime.datetime.fromtimestamp(end, datetime.UTC).isoformat()}
        )
        try:
            rows = json.loads(home.fetch(f"/api/logbook/{urllib.parse.quote(begin)}?{query}", timeout=12))
        except urllib.error.HTTPError as error:
            raise RuntimeError(f"Home Assistant refused the logbook (HTTP {error.code})") from error
        for row in rows:
            entity = row.get("entity_id") or ""
            action = ACTIONS.get(entity.split(".")[0], {}).get(row.get("state"))
            if action and row.get("context_user_id") == user:
                data["events"].append([int(datetime.datetime.fromisoformat(row["when"]).timestamp()), entity, action])
        for entity in batch:
            until[entity] = end
        data["since"] = min(data["since"] or start, start)
        data["events"] = [event for event in data["events"] if event[0] > now - KEEP_DAYS * DAY]
        save(path, data)


def settled(events):
    """The events of one entity without the ones that were changed again."""
    result = []
    for moment, action in sorted(events):
        if result and moment - result[-1][0] < SETTLE:
            result.pop()
        if not result or result[-1][1] != action or moment - result[-1][0] > 3600:
            result.append((moment, action))
    return result


def place(moment):
    """(day, minutes since the start of that day)"""
    local = datetime.datetime.fromtimestamp(moment)
    minutes = local.hour * 60 + local.minute - DAY_START
    day = local.date()
    if minutes < 0:
        minutes += 24 * 60
        day -= datetime.timedelta(days=1)
    return day, minutes


def best_window(points):
    """The time span of at most WINDOW minutes with the most different days."""
    points = sorted(points, key=lambda point: point[1])
    best = []
    for index, (_, start) in enumerate(points):
        days = {}
        for day, minute in points[index:]:
            if minute - start > WINDOW:
                break
            days.setdefault(day, minute)
        if len(days) > len(best):
            best = list(days.items())
    return best


def find_habits(data, entities, now):
    today = place(now)[0]
    first = max(place(data["since"] or now)[0], today - datetime.timedelta(days=LOOK_BACK_DAYS))
    # The first day was only seen in part, and today is not over.
    days = [first + datetime.timedelta(days=offset) for offset in range(1, (today - first).days)]
    by_entity = {}
    for moment, entity, action in data["events"]:
        by_entity.setdefault(entity, []).append((moment, action))
    for entity in entities:
        by_action = {}
        for moment, action in settled(by_entity.get(entity, [])):
            day, minute = place(moment)
            if first < day < today:
                by_action.setdefault(action, []).append((day, minute))
        for action, points in by_action.items():
            while points:
                window = best_window(points)
                if len(window) < MIN_TIMES:
                    break
                points = [point for point in points if point not in window]
                for kind, weekdays in KINDS.items():
                    seen = [minute for day, minute in window if day.weekday() in weekdays]
                    total = sum(day.weekday() in weekdays for day in days)
                    if len(seen) >= MIN_TIMES and len(seen) / total >= MIN_SHARE:
                        times = [round(statistics.median(seen)), min(seen), max(seen)]
                        yield entity, action, kind, *((minute + DAY_START) % 1440 for minute in times), len(seen), total
                        break


def find_pairs(data, entities, now):
    """What usually follows, or goes along with, something else the user does."""
    known = set(entities)
    oldest = now - LOOK_BACK_DAYS * DAY
    by_entity = {}
    for moment, entity, action in data["events"]:
        if entity in known and moment > oldest:
            by_entity.setdefault(entity, []).append((moment, action))
    actions = {}
    for entity, events in by_entity.items():
        for moment, action in settled(events):
            actions.setdefault((entity, action), []).append(moment)
    for first, moments in actions.items():
        for second, others in actions.items():
            if first[0] == second[0]:
                continue
            # A minute of slack: the order of two clicks is a coincidence.
            hits = [moment for moment in moments if any(-60 <= other - moment <= TOGETHER for other in others)]
            days = {place(moment)[0] for moment in hits}
            if len(days) >= MIN_TIMES and len(hits) / len(moments) >= MIN_SHARE:
                yield *second, *first, len(hits), len(moments)


def main(argv):
    options = {argument for argument in argv[1:] if argument.startswith("--")}
    rest = [argument for argument in argv[1:] if not argument.startswith("--")]
    if len(rest) < 4:
        print("usage: habits.py SERVER_FILE TOKEN_FILE DATA_FILE [--insecure] ENTITY_ID...", file=sys.stderr)
        return 2
    path = rest[2]
    entities = [entity for entity in rest[3:] if entity.split(".")[0] in ACTIONS]
    data = load(path)
    if entities:
        home = HomeAssistant(rest[0], rest[1], "--insecure" in options)
        ws = home.websocket()
        user = ws.call(1, {"type": "auth/current_user"})["id"]
        ws.sock.close()
        if data.get("user") != user:
            data = {**load(os.devnull), "user": user}
        read_log(home, data, entities, user, path)
    for habit in find_habits(data, entities, time.time()):
        print("time", *habit, sep="\t")
    for pair in find_pairs(data, entities, time.time()):
        print("pair", *pair, sep="\t")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except Exception as error:  # noqa: BLE001 -- logged by the service
        print(error, file=sys.stderr)
        sys.exit(1)
