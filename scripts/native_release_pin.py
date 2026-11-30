#!/usr/bin/env python3
"""Read and validate the native release provenance used for packaging."""

import re
import sys
from pathlib import Path


def main():
    if len(sys.argv) != 3:
        raise ValueError('expected SOURCE.md and an optional release override')
    text = Path(sys.argv[1]).read_text(encoding='utf-8')
    releases = re.findall(r'^- Native release: `(v[0-9]+\.[0-9]+\.[0-9]+)`\s*$', text, re.MULTILINE)
    commits = re.findall(r'^- Native commit: `([0-9a-f]{40})`\s*$', text, re.MULTILINE)
    if len(releases) != 1 or len(commits) != 1:
        raise ValueError('SOURCE.md must declare exactly one native release and commit')
    if sys.argv[2] and sys.argv[2] != releases[0]:
        raise ValueError('native release override does not match SOURCE.md')
    print(releases[0], commits[0])


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
