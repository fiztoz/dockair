"""Application routes, delivered by Compose Watch ``sync``.

This is the next revision of ``src/routes.py``: it stores and returns the
``tag`` column added by ``0002_add_note_tag.sql``. Copy that migration into
``migrations/`` first, then copy this file over ``src/routes.py``.
"""

import json

VERSION = "v3"
LIST_KEY = "notes:list:" + VERSION
LIST_SECONDS = 60


def handle(method, path, payload, db, cache):
    if path != "/notes":
        return 404, {"error": "not found"}
    if method == "GET":
        cached = cache.command("GET", LIST_KEY)
        if cached is not None:
            return 200, {"version": VERSION, "cached": True, "notes": json.loads(cached)}
        notes = [
            {"id": int(note_id), "body": body, "tag": tag}
            for note_id, body, tag in db.execute("SELECT id, body, tag FROM notes ORDER BY id")
        ]
        cache.command("SET", LIST_KEY, json.dumps(notes), "EX", LIST_SECONDS)
        return 200, {"version": VERSION, "cached": False, "notes": notes}
    body = str(payload.get("body", "")).strip()
    tag = str(payload.get("tag", "general")).strip() or "general"
    if not body:
        return 400, {"error": "body is required"}
    ((note_id,),) = db.execute("INSERT INTO notes (body, tag) VALUES ($1, $2) RETURNING id", [body, tag])
    cache.command("DEL", LIST_KEY)
    created = cache.command("INCR", "notes:created")
    return 201, {"version": VERSION, "id": int(note_id), "body": body, "tag": tag, "created": created}
