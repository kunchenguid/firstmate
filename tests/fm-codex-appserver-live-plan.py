"""Scenario selection for the opt-in Codex app-server canary."""
import argparse
import json
import re
from pathlib import Path

SCENARIOS = ('scout-success', 'scout-failure', 'scout-interrupt', 'api-roundtrip',
             'supervised-isolation')


def parse_scenarios(args):
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument('--scenario', action='append', choices=SCENARIOS)
    options, unknown = parser.parse_known_args(args)
    if unknown:
        parser.error('unrecognized arguments: ' + ' '.join(unknown))
    if not options.scenario:
        return None
    return tuple(name for name in SCENARIOS if name in set(options.scenario))


def selected(name, scenarios):
    return scenarios is None or name in scenarios


def task_completed(status):
    return bool(re.search(r"(?m)^state: done(?:$| ·)", status))


def task_terminal(status):
    return bool(re.search(r"(?m)^state: (?:done|failed|cancelled)(?:$| ·)", status))


def write_evidence(path, record):
    path = Path(path)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
    temporary.replace(path)
