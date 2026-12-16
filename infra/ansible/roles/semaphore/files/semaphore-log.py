#!/usr/bin/env python3
"""Print a Semaphore task's log from the server's SQLite DB (read-only).

Run on the Semaphore CT by `just semaphore-log [id] [filter]`. No id = the latest task.
The filter is a regex; matching lines are printed instead of the whole log.
"""
import re
import sqlite3
import sys

DB = "file:/opt/semaphore/database.sqlite?mode=ro"
ANSI = re.compile(r"\x1b\[[0-9;]*m")

task_id = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] else None
pattern = re.compile(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else None

db = sqlite3.connect(DB, uri=True)
query = (
    "select t.id, t.status, tpl.name, t.created from task t"
    " join project__template tpl on tpl.id = t.template_id"
)
row = (
    db.execute(query + " where t.id = ?", (int(task_id),)).fetchone()
    if task_id
    else db.execute(query + " order by t.id desc limit 1").fetchone()
)
if row is None:
    sys.exit(f"no task {task_id}" if task_id else "no tasks yet")

print(f"# task {row[0]} — {row[2].strip()} — {row[1]} — {row[3]}")
for (line,) in db.execute("select output from task__output where task_id = ? order by id", (row[0],)):
    line = ANSI.sub("", line)
    if pattern is None or pattern.search(line):
        print(line)
