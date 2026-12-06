"""Rough Swift syntax sanity check: balanced brackets outside strings and comments.

There is no Swift compiler on this machine, so the CI simulator job is the real gate. This
catches the class of mistake that would otherwise cost a full round trip: an edit that ate a
brace, a stray paren in an interpolated expression, an unterminated string.

    python scripts/check-braces.py [files...]
"""

import io
import sys
from pathlib import Path

OPENERS = {"(": ")", "[": "]", "{": "}"}
CLOSERS = {v: k for k, v in OPENERS.items()}
ESCAPE = chr(92)


def check(path: Path) -> bool:
    source = io.open(path, encoding="utf-8").read()
    stack: list[tuple[str, int]] = []
    i, line, size = 0, 1, len(source)
    ok = True

    while i < size:
        char = source[i]

        if char == "\n":
            line += 1
            i += 1
            continue

        # Line comment.
        if char == "/" and source[i + 1 : i + 2] == "/":
            while i < size and source[i] != "\n":
                i += 1
            continue

        # Block comment (Swift allows nesting).
        if char == "/" and source[i + 1 : i + 2] == "*":
            depth, i = 1, i + 2
            while i < size and depth:
                if source[i : i + 2] == "/*":
                    depth, i = depth + 1, i + 2
                elif source[i : i + 2] == "*/":
                    depth, i = depth - 1, i + 2
                else:
                    line += source[i] == "\n"
                    i += 1
            continue

        # Triple-quoted string.
        if source[i : i + 3] == '"""':
            i += 3
            while i < size and source[i : i + 3] != '"""':
                line += source[i] == "\n"
                i += 1
            i += 3
            continue

        # Ordinary string.
        if char == '"':
            i += 1
            while i < size and source[i] != '"':
                if source[i] == ESCAPE:
                    i += 2
                    continue
                line += source[i] == "\n"
                i += 1
            i += 1
            continue

        if char in OPENERS:
            stack.append((char, line))
        elif char in CLOSERS:
            if not stack or stack[-1][0] != CLOSERS[char]:
                print(f"{path}:{line}: unmatched {char!r}, open={stack[-1] if stack else None}")
                ok = False
            else:
                stack.pop()
        i += 1

    if stack:
        print(f"{path}: unclosed {stack[-3:]}")
        ok = False
    elif ok:
        print(f"{path}: balanced")
    return ok


def main(argv: list[str]) -> int:
    targets = [Path(a) for a in argv[1:]]
    if not targets:
        root = Path(__file__).resolve().parent.parent
        targets = sorted(root.glob("TVRemote/**/*.swift")) + sorted(root.glob("TVRemoteTests/**/*.swift"))
    return 0 if all(check(p) for p in targets) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
