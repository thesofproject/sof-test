#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-3-Clause

"""Parse the output of SOF firmware built with CONFIG_SOF_BOOT_TEST_STANDALONE

The Zephyr ztest summary block is the source of truth. Note that the log also
contains FATAL EXCEPTION messages from tests that deliberately fault user
threads, so those must NOT be treated as failures.

Exit status: 0 = all suites passed, 1 = failure, 2 = usage / unreadable file.
"""

import argparse
import re
import sys

SUITE_RE = re.compile(
    r"^SUITE\s+(?P<result>\w+)\s+-\s+[\d.]+%\s+\[(?P<name>[^\]]+)\]:\s+"
    r"pass\s*=\s*(?P<pass>\d+),\s*fail\s*=\s*(?P<fail>\d+),\s*"
    r"skip\s*=\s*(?P<skip>\d+),\s*total\s*=\s*(?P<total>\d+)"
)
PROJECT_RE = re.compile(r"^PROJECT EXECUTION (?P<result>\w+)")
START_RE = re.compile(r"^Running TESTSUITE (?P<name>\S+)")
SUMMARY_START = "TESTSUITE SUMMARY START"
SUMMARY_END = "TESTSUITE SUMMARY END"


def parse_args():
    """Parse the command line"""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("logfile", help="captured firmware / cavstool.py output")
    parser.add_argument(
        "-e",
        "--expect",
        default="",
        help="comma-separated list of suites that must be present in the summary",
    )
    return parser.parse_args()


def parse_log(lines):
    """Returns (suites, project_result, started, summary_seen)"""
    suites = {}
    project = None
    started = []
    in_summary = False
    summary_seen = False

    for line in lines:
        line = line.rstrip()
        if SUMMARY_START in line:
            in_summary = True
            summary_seen = True
            continue
        if SUMMARY_END in line:
            in_summary = False
            continue

        match = START_RE.match(line)
        if match:
            started.append(match.group("name"))
            continue

        match = PROJECT_RE.match(line)
        if match:
            project = match.group("result")
            continue

        if in_summary:
            match = SUITE_RE.match(line)
            if match:
                suites[match.group("name")] = {
                    "result": match.group("result"),
                    "pass": int(match.group("pass")),
                    "fail": int(match.group("fail")),
                    "skip": int(match.group("skip")),
                    "total": int(match.group("total")),
                }

    return suites, project, started, summary_seen


def main():
    """Print a per-suite table and decide pass or fail"""
    args = parse_args()
    try:
        with open(args.logfile, encoding="utf-8", errors="replace") as logfile:
            suites, project, started, summary_seen = parse_log(logfile)
    except OSError as err:
        print(f"ERROR: cannot read {args.logfile}: {err}", file=sys.stderr)
        return 2

    errors = []

    if not started:
        errors.append("no 'Running TESTSUITE' lines: firmware did not run the tests")
    if not summary_seen:
        errors.append(
            "no ztest summary block: tests did not finish (firmware crash or hang?)"
        )
    if project != "SUCCESSFUL":
        errors.append(f"PROJECT EXECUTION result is {project!r}, expected 'SUCCESSFUL'")

    if summary_seen:
        for name in started:
            if name not in suites:
                errors.append(f"suite {name} started but has no result in the summary")
    elif started:
        errors.append(f"last suite started: {started[-1]}")

    expected = [name for name in args.expect.split(",") if name]
    for name in expected:
        if name not in suites:
            errors.append(f"expected suite {name} is missing")

    total = {"pass": 0, "fail": 0, "skip": 0, "total": 0}
    print(f"{'suite':36} {'pass':>5} {'fail':>5} {'skip':>5} {'total':>5}")
    for name, res in sorted(suites.items()):
        for key in total:
            total[key] += res[key]
        print(
            f"{name:36} {res['pass']:5} {res['fail']:5} {res['skip']:5} {res['total']:5}"
        )
        if res["fail"] or res["result"] != "PASS":
            errors.append(f"suite {name} did not pass: {res}")
    print(
        f"{'TOTAL (' + str(len(suites)) + ' suites)':36} {total['pass']:5} "
        f"{total['fail']:5} {total['skip']:5} {total['total']:5}"
    )

    if not suites and summary_seen:
        errors.append("summary block has no suites")

    for err in errors:
        print(f"FAIL: {err}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
