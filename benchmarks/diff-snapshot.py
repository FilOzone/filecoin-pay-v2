#!/usr/bin/env python3
"""Group the .filecoin-gas-snapshot diff by gas delta, largest magnitude first.

Arguments are forwarded to `git diff`, so `--cached`, `HEAD`, or a revision range all work.
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
import textwrap
from collections import defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SNAPSHOT = ".filecoin-gas-snapshot"
MEASUREMENT = re.compile(r"^([-+])(.*) \(gas: (\d+)\)$")


def sides(git_args: list[str]) -> tuple[dict[str, int], dict[str, int]]:
    """Gas by measurement for each side; unchanged measurements are absent from both."""
    diff = subprocess.run(
        ["git", "diff", "--no-color", "-U0", *git_args, "--", SNAPSHOT],
        cwd=REPO,
        capture_output=True,
        text=True,
    )
    if diff.returncode != 0:
        sys.exit(diff.stderr.strip() or f"git diff exited {diff.returncode}")

    old: dict[str, int] = {}
    new: dict[str, int] = {}
    for line in diff.stdout.splitlines():
        # the `--- a/`, `+++ b/` and `@@` headers carry no `(gas: n)`, so the regex drops them
        match = MEASUREMENT.match(line)
        if match:
            sign, name, gas = match.groups()
            (old if sign == "-" else new)[name] = int(gas)
    return old, new


def pair(old: dict[str, int], renames: list[str]) -> tuple[dict[str, str], set[str]]:
    """Key each renamed measurement by its new name, so its delta is reported rather than its two
    halves listed as added and removed.

    Applied together rather than one at a time, so that renames which permute a set of names do not
    depend on their order. Returns the old name of each, and any name a rename took over, which the
    change dropped under its old meaning and the report still has to account for.
    """
    moves: list[tuple[str, str]] = []
    for rename in renames:
        before, separator, after = rename.partition("=")
        if not separator:
            sys.exit(f"--rename takes OLD=NEW, not {rename!r}")
        if before not in old:
            sys.exit(f"--rename names {before!r}, which the diff does not remove")
        moves.append((before, after))

    taken = {before for before, _ in moves}
    displaced = {after for _, after in moves if after in old} - taken
    renamed = {after: old[before] for before, after in moves}
    kept = {name: gas for name, gas in old.items() if name not in taken and name not in displaced}
    old.clear()
    old.update(kept | renamed)
    return {after: before for before, after in moves}, displaced


def report(old: dict[str, int], new: dict[str, int], was: dict[str, str], displaced: set[str]) -> None:
    groups: dict[int, list[str]] = defaultdict(list)
    for name, gas in new.items():
        if name in old and (delta := gas - old[name]):
            groups[delta].append(f"{name} (was {was[name]})" if name in was else name)
    added = sorted(new.keys() - old.keys())
    removed = sorted((old.keys() - new.keys()) | displaced)

    if not (groups or added or removed):
        print("no measurement changes")
        return

    width = max((len(f"{delta:+,}") for delta in groups), default=len("delta"))
    columns = max(shutil.get_terminal_size((100, 24)).columns, width + 24)
    if groups:
        print(f"{'delta':>{width}}  measurements")
    for delta in sorted(groups, key=lambda d: (-abs(d), d)):
        print(
            textwrap.fill(
                ", ".join(sorted(groups[delta])),
                width=columns,
                initial_indent=f"{delta:>+{width},}  ",
                subsequent_indent=" " * (width + 2),
                break_long_words=False,
                break_on_hyphens=False,
            )
        )
    for label, names in (("added", added), ("removed", removed)):
        if names:
            print(f"\n{label}: {', '.join(names)}")


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    # no positional: one would absorb revisions instead of forwarding them to git diff
    parser.add_argument(
        "--rename",
        action="append",
        default=[],
        metavar="OLD=NEW",
        help="report a renamed measurement as a delta instead of as an addition and a removal",
    )
    arguments, git_args = parser.parse_known_args()
    old, new = sides(git_args)
    report(old, new, *pair(old, arguments.rename))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
