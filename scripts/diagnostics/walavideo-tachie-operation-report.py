#!/usr/bin/env python3
"""Summarize a tachie editor operation log (Debug builds write it) as Markdown.

The log holds layer/folder names and structure only, never image content.
Usage: walavideo-tachie-operation-report.py [log.jsonl] [--idle SECONDS]
Without a path, the newest log in the app container is used.
"""
import argparse
import collections
import json
import re
import statistics
from pathlib import Path

LOG_DIR = Path.home() / 'Library/Containers/dev.walavideo.walavideo/Data/Library/Application Support/walavideo-tachie-operation-log'
TOKENS = [('display mode', re.compile(r'^[*!]')), ('cooperation', re.compile(r':common:\(')),
          ('lip/blink', re.compile(r':(lip|blink)')), ('flip', re.compile(r':flipx?y?\+?'))]


def load(path):
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def changed_tokens(before, after):
    kinds = []
    for name, pattern in TOKENS:
        if [m.group(0) for m in pattern.finditer(before)] != [m.group(0) for m in pattern.finditer(after)]:
            kinds.append(name)
    return kinds or ['plain name']


def summary(event):
    kind = event['event']
    if kind == 'edit':
        changes = event.get('changes', {})
        parts = []
        for key in ('renamed', 'visibility', 'moved', 'reordered', 'added', 'removed'):
            if key in changes:
                items = changes[key]
                names = [i.get('to') or i.get('name') or i.get('parent', '') for i in items][:3]
                parts.append(f"{key} {len(items)} ({', '.join(map(str, names))}{'…' if len(items) > 3 else ''})")
        return f"{event.get('operation')}: " + '; '.join(parts)
    if kind == 'select':
        names = event.get('names', [])
        return f"{len(names)} selected ({', '.join(names[:3])}{'…' if len(names) > 3 else ''})"
    if kind == 'playbackVisibility':
        return f"clicked {event.get('clicked')}"
    keys = [k for k in event if k not in ('event', 't', 'time', 'editor', 'input', 'tree')]
    return ', '.join(f'{k}={event[k]}' for k in keys)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('log', nargs='?', type=Path)
    parser.add_argument('--idle', type=float, default=10, help='seconds counted as a pause')
    args = parser.parse_args()
    path = args.log or max(LOG_DIR.glob('walavideo-tachie-operations-*.jsonl'), key=lambda p: p.stat().st_mtime)
    events = load(path)
    if not events:
        print('empty log')
        return
    out = [f'# Tachie operation report: {path.name}', '']
    duration = events[-1]['t'] - events[0]['t']
    out += [f"- Period: {events[0]['time']} – {events[-1]['time']} ({duration / 60:.1f} min, {len(events)} events)"]
    for load_event in (e for e in events if e['event'] == 'load'):
        out += [f"- Loaded {load_event['file']} at {load_event['t']:.1f}s: {len(load_event['tree'])} layers/folders"]
    out += ['']

    out += ['## Events', '', '| event | count |', '|---|---|']
    for kind, count in collections.Counter(e['event'] for e in events).most_common():
        out += [f'| {kind} | {count} |']
    edits = [e for e in events if e['event'] == 'edit']
    out += ['', '## Edits by operation and input', '', '| operation | count | input |', '|---|---|---|']
    by_operation = collections.defaultdict(collections.Counter)
    for e in edits:
        by_operation[e['operation']][e.get('input', '-')] += 1
    for operation, inputs in sorted(by_operation.items(), key=lambda kv: -sum(kv[1].values())):
        out += [f"| {operation} | {sum(inputs.values())} | {', '.join(f'{k} {v}' for k, v in inputs.most_common())} |"]

    renames = [r for e in edits for r in e.get('changes', {}).get('renamed', [])]
    if renames:
        out += ['', '## Renamed tokens', '', '| changed part | count |', '|---|---|']
        for kind, count in collections.Counter(k for r in renames for k in changed_tokens(r['from'], r['to'])).most_common():
            out += [f'| {kind} | {count} |']

    out += ['', '## Durations (ms)', '', '| event | count | median | p90 | max |', '|---|---|---|---|---|']
    for kind in ('previewRendered', 'mergeComposed', 'export'):
        values = sorted(e['milliseconds'] for e in events if e['event'] == kind)
        if values:
            p90 = values[min(len(values) - 1, int(len(values) * 0.9))]
            out += [f'| {kind} | {len(values)} | {statistics.median(values):.0f} | {p90:.0f} | {values[-1]:.0f} |']

    actions = [e for e in events if e['event'] != 'previewRendered']
    out += ['', f'## Pauses longer than {args.idle:.0f}s', '', '| at | pause | before | after |', '|---|---|---|---|']
    for previous, current in zip(actions, actions[1:]):
        gap = current['t'] - previous['t']
        if gap >= args.idle:
            out += [f"| {current['t']:.0f}s | {gap:.0f}s | {previous['event']}: {summary(previous)} | {current['event']}: {summary(current)} |"]

    out += ['', '## Runs of the same operation (3 or more)', '']
    run = []
    for e in actions + [None]:
        key = e and (e['event'], e.get('operation'))
        if run and key == (run[0]['event'], run[0].get('operation')):
            run.append(e)
            continue
        if len(run) >= 3:
            out += [f"- {run[0]['t']:.0f}s–{run[-1]['t']:.0f}s: {run[0]['event']} {run[0].get('operation') or ''} ×{len(run)}"]
        run = [e] if e else []

    out += ['', '## Timeline', '']
    for e in actions:
        out += [f"- {e['t']:8.1f}s [{e.get('input', '-')}] {e['event']}: {summary(e)}"]
    print('\n'.join(out))


if __name__ == '__main__':
    main()
