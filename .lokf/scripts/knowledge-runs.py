#!/usr/bin/env python3
# The run record of the scheduled librarian: one file in .lokf/runs/ for each
# run, which says which software ran, on what, which checks ran and how the
# run ended. The schema is .lokf/schema/run-record.yaml. The `record` job of
# knowledge-librarian.yaml runs `write`, and a person or a check runs `check`.
#
#   write   builds the record from the RUN_* variables below, checks it
#           against the schema and writes it as .lokf/runs/<date>-<id>.yaml,
#           where <date> is the day it ends, in UTC. It prints the path. A
#           record the schema refuses is not written, and the script exits 1.
#   check   checks each record named, or every file in .lokf/runs/: it is
#           valid against the schema, and its name is its end date and id.
#
# What `write` reads. Each value comes from the workflow, which takes it from
# its own context, a job that ran no agent, or a step that ran before the
# agent. An empty value means unknown, and its field is left out:
#   RUN_ID, RUN_ATTEMPT        the forge's run id and attempt
#   RUN_TRIGGER                the event that started the run
#   RUN_STARTED_AT             when the run started, as YYYY-MM-DDTHH:MM:SSZ
#   RUN_COMMIT                 the commit of the default branch the run read
#   RUN_URL                    the address of the run on the forge
#   RUN_WORK_LIST, RUN_PATCH_FILE  sha256:<hex> digests
#   RUN_SKILL_SOURCE           `repository` when the skill ran from this
#                              repository's skills/, its version then being
#                              RUN_COMMIT; `package` when the workflow
#                              installed it from the ktl pin in .lokf/uv.lock
#   RUN_MODEL, RUN_HARNESS     the AGENT_MODEL and AGENT_CLI variables
#   RUN_REFRESH, RUN_APPLY, RUN_PUBLISH  the result of each job: success,
#                              failure, cancelled or skipped
#   RUN_QUIET                  `true` when nothing waited for the agent
#   RUN_AGENT_EXIT             the exit status of the agent's command; empty
#                              when the agent did not run
#   RUN_REFRESH_CHANGED, RUN_APPLY_CHANGED  `true` when that job's diff
#                              found a change to the bundle
#   RUN_CHECK_WRITE_SCOPE, RUN_CHECK_PEN, RUN_CHECK_LOKF_VALIDATE,
#   RUN_CHECK_CONVENTIONS, RUN_CHECK_PROVENANCE  the outcome of each check's
#                              step; one that is not success or failure did
#                              not run, and is left out
#   RUN_PULL_REQUEST           the number of the pull request the run opened
#
# A record is not a LOKF concept: no trust label reads it. Run it with the
# sidecar's environment, which holds LinkML's validator and PyYAML:
#   uv run --locked python scripts/knowledge-runs.py check
# from .lokf/.
from __future__ import annotations

import argparse
import os
import re
import sys
import tomllib
from datetime import datetime, timezone
from pathlib import Path

import yaml

SIDECAR = Path(__file__).resolve().parent.parent
SCHEMA = SIDECAR / "schema" / "run-record.yaml"
RUNS = SIDECAR / "runs"
TARGET = "LibrarianRun"

# Each check by its name in the record, and the variable that carries its
# step's outcome.
CHECKS = [
    ("write-scope", "RUN_CHECK_WRITE_SCOPE"),
    ("pen", "RUN_CHECK_PEN"),
    ("lokf-validate", "RUN_CHECK_LOKF_VALIDATE"),
    ("conventions", "RUN_CHECK_CONVENTIONS"),
    ("provenance", "RUN_CHECK_PROVENANCE"),
]
STAMP = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
NAME = re.compile(r"^([0-9]{4}-[0-9]{2}-[0-9]{2})-([0-9]+-[0-9]+)\.yaml$")
CONTROL = re.compile(r"[\x00-\x1f\x7f]")


def env(name: str) -> str:
    return os.environ.get(name, "").strip()


def agent_exit(values: dict[str, str]) -> int | None:
    """The exit status of the agent's command, or None when it did not run."""
    status = values.get("RUN_AGENT_EXIT", "")
    return int(status) if status.isdigit() else None


def outcome(values: dict[str, str]) -> str:
    """How the run ended, from the results of its jobs. `held` and `quiet`
    are the two ways the agent does not run, and `agent_failed` an agent
    that exited with an error; the rest follow the change through refresh,
    apply and publish, and any job that did not succeed where it should
    have makes the run `failed`."""
    refresh = values.get("RUN_REFRESH", "")
    if refresh == "skipped":
        return "held"
    if refresh != "success":
        return "agent_failed" if agent_exit(values) not in (None, 0) else "failed"
    if values.get("RUN_QUIET") == "true":
        return "quiet"
    if values.get("RUN_REFRESH_CHANGED") != "true":
        return "no_change"
    if values.get("RUN_APPLY") != "success":
        return "failed"
    if values.get("RUN_APPLY_CHANGED") != "true":
        return "no_change"
    if values.get("RUN_PUBLISH") != "success":
        return "failed"
    return "changed"


def ktl_version(lock: Path) -> str:
    """The ktl package's version in the sidecar's lock, or empty."""
    try:
        data = tomllib.loads(lock.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return ""
    for package in data.get("package", []):
        if package.get("name") == "ktl":
            return str(package.get("version", ""))
    return ""


def one_line(label: str, value: str) -> str:
    """A repository variable quoted as text: one line, no control character,
    at most 500 characters. Anything else is refused, not repaired."""
    if CONTROL.search(value) or len(value) > 500:
        raise ValueError(f"{label} is not one line of at most 500 printable characters")
    return value


def build(values: dict[str, str], now: datetime, lock: Path) -> dict:
    run_id = f"{values.get('RUN_ID', '')}-{values.get('RUN_ATTEMPT', '') or '1'}"
    record: dict = {
        "id": run_id,
        "workflow": "knowledge-librarian",
        "trigger": values.get("RUN_TRIGGER", ""),
    }
    started = values.get("RUN_STARTED_AT", "")
    if STAMP.match(started):
        record["started_at"] = started
    record["ended_at"] = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    stamped = values.get("RUN_STAMPED_AT", "")
    if STAMP.match(stamped):
        record["stamped_at"] = stamped
    record["commit"] = values.get("RUN_COMMIT", "")
    for field, name in (("work_list", "RUN_WORK_LIST"), ("patch_file", "RUN_PATCH_FILE")):
        if values.get(name):
            record[field] = values[name]

    agents: list[dict] = []
    skill = {"role": "skill", "name": "ktl-librarian"}
    source = values.get("RUN_SKILL_SOURCE", "")
    version = values.get("RUN_COMMIT", "") if source == "repository" else ktl_version(lock) if source == "package" else ""
    if version:
        skill["version"] = version
    agents.append(skill)
    if values.get("RUN_MODEL"):
        agents.append({"role": "model", "name": one_line("AGENT_MODEL", values["RUN_MODEL"])})
    if values.get("RUN_HARNESS"):
        agents.append({"role": "harness", "name": one_line("AGENT_CLI", values["RUN_HARNESS"])})
    record["agents"] = agents
    status = agent_exit(values)
    if status is not None:
        record["agent_exit"] = status

    checks = [{"name": name, "result": values[var]} for name, var in CHECKS if values.get(var) in ("success", "failure")]
    if checks:
        record["checks"] = checks
    record["outcome"] = outcome(values)
    pull = values.get("RUN_PULL_REQUEST", "")
    if pull:
        record["pull_request"] = int(pull) if pull.isdigit() else pull
    record["url"] = values.get("RUN_URL", "")
    return record


def problems(record: object) -> list[str]:
    """What the schema refuses in a record, as LinkML's validator says it."""
    from linkml.validator import validate

    report = validate(record, str(SCHEMA), TARGET)
    return [result.message for result in report.results]


def name_for(record: dict) -> str:
    return f"{record['ended_at'][:10]}-{record['id']}.yaml"


def write(runs: Path, lock: Path) -> int:
    values = {key: env(key) for key in os.environ if key.startswith("RUN_")}
    try:
        record = build(values, datetime.now(timezone.utc), lock)
    except ValueError as error:
        print(f"knowledge-runs: {error}, so no record was written", file=sys.stderr)
        return 1
    found = problems(record)
    if found:
        print("knowledge-runs: the schema refuses this record, so it was not written:", file=sys.stderr)
        for message in found:
            print(f"  {message}", file=sys.stderr)
        return 1
    runs.mkdir(parents=True, exist_ok=True)
    path = runs / name_for(record)
    if path.exists():
        print(f"knowledge-runs: {path.name} exists, and a record is never edited", file=sys.stderr)
        return 1
    path.write_text(yaml.safe_dump(record, sort_keys=False, allow_unicode=True), encoding="utf-8")
    print(path)
    return 0


def check(paths: list[Path]) -> int:
    if not paths:
        print("knowledge-runs: no records to check")
        return 0
    failed = 0
    for path in paths:
        try:
            record = yaml.safe_load(path.read_text(encoding="utf-8"))
        except (OSError, yaml.YAMLError) as error:
            print(f"{path}: not readable YAML: {error}", file=sys.stderr)
            failed += 1
            continue
        found = problems(record)
        if not found and isinstance(record, dict):
            match = NAME.match(path.name)
            if not match or match.group(2) != str(record.get("id")) or match.group(1) != str(record.get("ended_at", ""))[:10]:
                found = [f"the file is named {path.name}, and its end date and id make {name_for(record)}"]
        for message in found:
            print(f"{path}: {message}", file=sys.stderr)
        failed += bool(found)
    if failed:
        print(f"knowledge-runs: {failed} of {len(paths)} records refused", file=sys.stderr)
        return 1
    print(f"knowledge-runs: {len(paths)} records valid")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Write or check the scheduled librarian's run records.")
    parser.add_argument("--runs", type=Path, default=RUNS, help="the folder of records (default: .lokf/runs)")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("write", help="write this run's record from the RUN_* variables")
    checker = sub.add_parser("check", help="check records against the schema")
    checker.add_argument("paths", nargs="*", type=Path)
    args = parser.parse_args(argv)
    if args.command == "write":
        return write(args.runs, SIDECAR / "uv.lock")
    paths = args.paths or sorted(args.runs.glob("*.yaml"))
    return check(paths)


if __name__ == "__main__":
    sys.exit(main())
