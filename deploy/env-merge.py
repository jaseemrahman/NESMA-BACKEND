#!/usr/bin/env python3
"""Merge KEY=VALUE lines from stdin into an existing .env file, in place.

Existing keys are replaced on their own line, new keys are appended, everything else
(comments, order, file owner and mode) is kept. Used by deploy/migrate-data.sh to carry
SMTP and other settings from the old server without writing them anywhere else.

    ... | python3 deploy/env-merge.py /var/www/nesma/app/.env
"""
import re
import sys

KEY = re.compile(r'^([A-Z][A-Z0-9_]*)=')

target = sys.argv[1]
incoming = {}
for line in sys.stdin.read().splitlines():
    m = KEY.match(line)
    if m:
        incoming[m.group(1)] = line

with open(target) as f:
    lines = f.read().splitlines()

out, done = [], set()
for line in lines:
    m = KEY.match(line)
    if m and m.group(1) in incoming:
        out.append(incoming[m.group(1)])
        done.add(m.group(1))
    else:
        out.append(line)
out += [v for k, v in incoming.items() if k not in done]

# rewrite in place (keeps owner and permissions of the existing file)
with open(target, 'r+') as f:
    f.seek(0)
    f.write('\n'.join(out) + '\n')
    f.truncate()

print(f'    .env: {len(incoming)} setting(s) imported: {", ".join(sorted(incoming)) or "none"}')
