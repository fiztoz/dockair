"""Application routes, delivered by Compose Watch ``sync``.

Save an edit and the dev server starts a new worker with this code; the
container keeps running. Notes are stored in PostgreSQL. Redis caches the note
list per code version and counts created notes.
"""

import json

VERSION = "v1"
LIST_KEY = "notes:list:" + VERSION
LIST_SECONDS = 60


def handle(method, path, payload, db, cache):
    if path != "/notes":
        return 404, {"error": "not found"}
    if method == "GET":
        cached = cache.command("GET", LIST_KEY)
        if cached is not None:
            return 200, {"version": VERSION, "cached": True, "notes": json.loads(cached)}
        notes = [{"id": int(note_id), "body": body} for note_id, body in db.execute("SELECT id, body FROM notes ORDER BY id")]
        cache.command("SET", LIST_KEY, json.dumps(notes), "EX", LIST_SECONDS)
        return 200, {"version": VERSION, "cached": False, "notes": notes}
    body = str(payload.get("body", "")).strip()
    if not body:
        return 400, {"error": "body is required"}
    ((note_id,),) = db.execute("INSERT INTO notes (body) VALUES ($1) RETURNING id", [body])
    cache.command("DEL", LIST_KEY)
    created = cache.command("INCR", "notes:created")
    return 201, {"version": VERSION, "id": int(note_id), "body": body, "created": created}
