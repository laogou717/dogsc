#!/usr/bin/env python3
from __future__ import annotations
import argparse
import io
import os
import re
import sys
import tokenize
from pathlib import Path

EXCLUDED_DIRS = {
    ".git",
    ".build",
    ".swiftpm",
    "graphify-out",
    ".tmp",
    "DerivedData",
    "node_modules",
}

TARGET_EXTENSIONS = {
    ".swift",
    ".c",
    ".h",
    ".js",
    ".mjs",
    ".sh",
    ".yml",
    ".strings",
    ".py",
}


def iter_target_files(root: Path):
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d not in EXCLUDED_DIRS)
        for name in sorted(filenames):
            path = Path(dirpath) / name
            if path.suffix in TARGET_EXTENSIONS:
                yield path


def count_hashes_before(src: str, idx: int) -> int:
    count = 0
    pos = idx - 1
    while pos >= 0 and src[pos] == "#":
        count += 1
        pos -= 1
    return count


def strip_swift(src: str, is_package_swift: bool) -> tuple[str, int]:
    header = ""
    rest = src
    if is_package_swift:
        nl = src.find("\n")
        first_line = src if nl == -1 else src[: nl + 1]
        if re.match(r"^//\s*swift-tools-version:\s*\S+", first_line):
            header = first_line
            rest = "" if nl == -1 else src[nl + 1 :]

    out = []
    comment_count = 0
    n = len(rest)
    i = 0
    stack = []

    def in_code():
        return not stack or stack[-1][0] == "interp"

    while i < n:
        ch = rest[i]
        if in_code():
            if ch == '"':
                hashes = 0
                j = len(out) - 1
                while j >= 0 and out[j] == "#":
                    hashes += 1
                    j -= 1
                triple = rest[i : i + 3] == '"""'
                if triple:
                    out.append('"""')
                    i += 3
                else:
                    out.append('"')
                    i += 1
                stack.append(("str", hashes, triple))
                continue
            if ch == "/" and i + 1 < n and rest[i + 1] == "/":
                comment_count += 1
                line_start_idx = len(out) - 1
                only_ws = True
                while line_start_idx >= 0 and out[line_start_idx] != "\n":
                    if out[line_start_idx] not in (" ", "\t"):
                        only_ws = False
                        break
                    line_start_idx -= 1
                if only_ws:
                    del out[line_start_idx + 1 :]
                else:
                    while out and out[-1] in (" ", "\t"):
                        out.pop()
                while i < n and rest[i] != "\n":
                    i += 1
                if only_ws and i < n and rest[i] == "\n":
                    i += 1
                continue
            if ch == "/" and i + 1 < n and rest[i + 1] == "*":
                comment_count += 1
                line_start_idx = len(out) - 1
                only_ws = True
                while line_start_idx >= 0 and out[line_start_idx] != "\n":
                    if out[line_start_idx] not in (" ", "\t"):
                        only_ws = False
                        break
                    line_start_idx -= 1
                depth = 1
                i += 2
                saw_nl = False
                while i < n and depth > 0:
                    if rest[i] == "/" and i + 1 < n and rest[i + 1] == "*":
                        depth += 1
                        i += 2
                    elif rest[i] == "*" and i + 1 < n and rest[i + 1] == "/":
                        depth -= 1
                        i += 2
                    else:
                        if rest[i] == "\n":
                            saw_nl = True
                        i += 1
                rest_of_line_ws = False
                if only_ws:
                    k = i
                    while k < n and rest[k] in (" ", "\t"):
                        k += 1
                    if k == n or rest[k] == "\n":
                        rest_of_line_ws = True
                        del out[line_start_idx + 1 :]
                        i = k + 1 if k < n and rest[k] == "\n" else k
                if not rest_of_line_ws:
                    if saw_nl:
                        out.append("\n")
                    else:
                        prev_c = out[-1] if out else ""
                        next_c = rest[i] if i < n else ""
                        if prev_c and next_c and (prev_c.isalnum() or prev_c == "_") and (next_c.isalnum() or next_c == "_"):
                            out.append(" ")
                        elif prev_c in (" ", "\t") and next_c in (" ", "\t"):
                            i += 0
                continue
            if stack and stack[-1][0] == "interp":
                if ch == "(":
                    stack[-1][1] += 1
                elif ch == ")":
                    stack[-1][1] -= 1
                    if stack[-1][1] == 0:
                        stack.pop()
            out.append(ch)
            i += 1
        else:
            _, hashes, triple = stack[-1]
            if ch == "\\":
                if rest[i + 1 : i + 1 + hashes] == "#" * hashes:
                    after = i + 1 + hashes
                    if after < n and rest[after] == "(":
                        out.append(rest[i : after + 1])
                        i = after + 1
                        stack.append(["interp", 1])
                        continue
                    if after < n:
                        out.append(rest[i : after + 1])
                        i = after + 1
                        continue
                out.append(ch)
                i += 1
                continue
            if triple:
                if rest[i : i + 3] == '"""' and rest[i + 3 : i + 3 + hashes] == "#" * hashes:
                    out.append(rest[i : i + 3 + hashes])
                    i += 3 + hashes
                    stack.pop()
                    continue
            else:
                if ch == '"' and rest[i + 1 : i + 1 + hashes] == "#" * hashes:
                    out.append(rest[i : i + 1 + hashes])
                    i += 1 + hashes
                    stack.pop()
                    continue
            out.append(ch)
            i += 1

    return header + "".join(out), comment_count


def strip_c_like(src: str, allow_single_quote: bool) -> tuple[str, int]:
    out = []
    comment_count = 0
    n = len(src)
    i = 0
    while i < n:
        ch = src[i]
        if ch == '"' or (allow_single_quote and ch == "'"):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = src[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(src[i])
                    i += 1
                elif c == quote:
                    break
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            comment_count += 1
            line_start_idx = len(out) - 1
            only_ws = True
            while line_start_idx >= 0 and out[line_start_idx] != "\n":
                if out[line_start_idx] not in (" ", "\t"):
                    only_ws = False
                    break
                line_start_idx -= 1
            if only_ws:
                del out[line_start_idx + 1 :]
            else:
                while out and out[-1] in (" ", "\t"):
                    out.pop()
            while i < n and src[i] != "\n":
                i += 1
            if only_ws and i < n and src[i] == "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            comment_count += 1
            line_start_idx = len(out) - 1
            only_ws = True
            while line_start_idx >= 0 and out[line_start_idx] != "\n":
                if out[line_start_idx] not in (" ", "\t"):
                    only_ws = False
                    break
                line_start_idx -= 1
            i += 2
            saw_nl = False
            while i < n:
                if src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    i += 2
                    break
                if src[i] == "\n":
                    saw_nl = True
                i += 1
            if only_ws:
                k = i
                while k < n and src[k] in (" ", "\t"):
                    k += 1
                if k == n or src[k] == "\n":
                    del out[line_start_idx + 1 :]
                    i = k + 1 if k < n and src[k] == "\n" else k
                    continue
            if saw_nl:
                out.append("\n")
            else:
                prev_c = out[-1] if out else ""
                next_c = src[i] if i < n else ""
                if prev_c and next_c and (prev_c.isalnum() or prev_c == "_") and (next_c.isalnum() or next_c == "_"):
                    out.append(" ")
            continue
        out.append(ch)
        i += 1
    return "".join(out), comment_count


REGEX_KEYWORDS = {
    "return",
    "throw",
    "case",
    "typeof",
    "void",
    "delete",
    "in",
    "instanceof",
    "new",
    "of",
    "yield",
    "await",
    "else",
    "do",
}


def can_start_js_regex(prev_token_kind: str, prev_token_val: str) -> bool:
    if prev_token_kind == "none":
        return True
    if prev_token_kind == "punct":
        return prev_token_val in (
            "(",
            "[",
            "{",
            ",",
            ";",
            ":",
            "?",
            "=",
            "!",
            "&",
            "|",
            "^",
            "~",
            "+",
            "-",
            "*",
            "/",
            "%",
            "<",
            ">",
        )
    if prev_token_kind == "word":
        return prev_token_val in REGEX_KEYWORDS
    return False


def strip_js(src: str) -> tuple[str, int]:
    header = ""
    rest = src
    if src.startswith("#!"):
        nl = src.find("\n")
        header = src if nl == -1 else src[: nl + 1]
        rest = "" if nl == -1 else src[nl + 1 :]

    out = []
    comment_count = 0
    n = len(rest)
    i = 0
    prev_kind = "none"
    prev_val = ""
    stack = []

    while i < n:
        ch = rest[i]
        if stack and stack[-1][0] == "tmpl":
            if ch == "\\" and i + 1 < n:
                out.append(rest[i : i + 2])
                i += 2
                continue
            if ch == "`":
                out.append(ch)
                i += 1
                stack.pop()
                prev_kind = "str"
                prev_val = "`"
                continue
            if ch == "$" and i + 1 < n and rest[i + 1] == "{":
                out.append("${")
                i += 2
                stack.append(["expr", 1])
                prev_kind = "punct"
                prev_val = "{"
                continue
            out.append(ch)
            i += 1
            continue

        if ch in ("'", '"'):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = rest[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(rest[i])
                    i += 1
                elif c == quote:
                    break
            prev_kind = "str"
            prev_val = quote
            continue

        if ch == "`":
            out.append(ch)
            i += 1
            stack.append(["tmpl", 0])
            continue

        if ch == "/" and i + 1 < n and rest[i + 1] == "/":
            comment_count += 1
            line_start_idx = len(out) - 1
            only_ws = True
            while line_start_idx >= 0 and out[line_start_idx] != "\n":
                if out[line_start_idx] not in (" ", "\t"):
                    only_ws = False
                    break
                line_start_idx -= 1
            if only_ws:
                del out[line_start_idx + 1 :]
            else:
                while out and out[-1] in (" ", "\t"):
                    out.pop()
            while i < n and rest[i] != "\n":
                i += 1
            if only_ws and i < n and rest[i] == "\n":
                i += 1
            continue

        if ch == "/" and i + 1 < n and rest[i + 1] == "*":
            comment_count += 1
            line_start_idx = len(out) - 1
            only_ws = True
            while line_start_idx >= 0 and out[line_start_idx] != "\n":
                if out[line_start_idx] not in (" ", "\t"):
                    only_ws = False
                    break
                line_start_idx -= 1
            i += 2
            saw_nl = False
            while i < n:
                if rest[i] == "*" and i + 1 < n and rest[i + 1] == "/":
                    i += 2
                    break
                if rest[i] == "\n":
                    saw_nl = True
                i += 1
            if only_ws:
                k = i
                while k < n and rest[k] in (" ", "\t"):
                    k += 1
                if k == n or rest[k] == "\n":
                    del out[line_start_idx + 1 :]
                    i = k + 1 if k < n and rest[k] == "\n" else k
                    continue
            if saw_nl:
                out.append("\n")
            continue

        if ch == "/" and can_start_js_regex(prev_kind, prev_val):
            out.append(ch)
            i += 1
            in_class = False
            while i < n:
                c = rest[i]
                out.append(c)
                i += 1
                if c == "\\" and i < n:
                    out.append(rest[i])
                    i += 1
                elif c == "[":
                    in_class = True
                elif c == "]":
                    in_class = False
                elif c == "/" and not in_class:
                    break
                elif c == "\n":
                    break
            while i < n and rest[i].isalpha():
                out.append(rest[i])
                i += 1
            prev_kind = "regex"
            prev_val = ""
            continue

        if stack and stack[-1][0] == "expr":
            if ch == "{":
                stack[-1][1] += 1
            elif ch == "}":
                stack[-1][1] -= 1
                if stack[-1][1] == 0:
                    out.append(ch)
                    i += 1
                    stack.pop()
                    continue

        if ch.isalpha() or ch in ("_", "$"):
            start = i
            while i < n and (rest[i].isalnum() or rest[i] in ("_", "$")):
                i += 1
            word = rest[start:i]
            out.append(word)
            prev_kind = "word"
            prev_val = word
            continue

        if ch.isdigit():
            start = i
            while i < n and (rest[i].isalnum() or rest[i] in (".", "_")):
                i += 1
            num = rest[start:i]
            out.append(num)
            prev_kind = "num"
            prev_val = num
            continue

        if ch in (" ", "\t", "\n", "\r"):
            out.append(ch)
            i += 1
            continue

        out.append(ch)
        prev_kind = "punct"
        prev_val = ch
        i += 1

    return header + "".join(out), comment_count


def strip_python(src: str) -> tuple[str, int]:
    header = ""
    rest = src
    if src.startswith("#!"):
        nl = src.find("\n")
        header = src if nl == -1 else src[: nl + 1]
        rest = "" if nl == -1 else src[nl + 1 :]

    comment_ranges = []
    reader = io.StringIO(rest).readline
    try:
        tokens = list(tokenize.generate_tokens(reader))
    except tokenize.TokenError:
        return src, 0
    for tok in tokens:
        if tok.type == tokenize.COMMENT:
            comment_ranges.append((tok.start, tok.end))
    if not comment_ranges:
        return src, 0

    lines = rest.splitlines(keepends=True)
    by_line = {}
    for (sl, sc), (el, ec) in comment_ranges:
        by_line.setdefault(sl, []).append((sc, ec))
    new_lines = []
    for idx, line in enumerate(lines, start=1):
        if idx not in by_line:
            new_lines.append(line)
            continue
        sc, _ = by_line[idx][0]
        prefix = line[:sc]
        if prefix.strip() == "":
            continue
        ending = "\n" if line.endswith("\n") else ""
        new_lines.append(prefix.rstrip(" \t") + ending)
    return header + "".join(new_lines), len(comment_ranges)


def strip_hash_line(line: str) -> tuple[str | None, int]:
    in_sq = False
    in_dq = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        if in_sq:
            if ch == "'":
                in_sq = False
            i += 1
            continue
        if in_dq:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_dq = False
            i += 1
            continue
        if ch == "\\":
            i += 2
            continue
        if ch == "'":
            in_sq = True
            i += 1
            continue
        if ch == '"':
            in_dq = True
            i += 1
            continue
        if ch == "#":
            if i == 0 or line[i - 1] in (" ", "\t"):
                prefix = line[:i]
                if prefix.strip() == "":
                    return None, 1
                ending = "\n" if line.endswith("\n") else ""
                return prefix.rstrip(" \t") + ending, 1
        i += 1
    return line, 0


def strip_shell(src: str) -> tuple[str, int]:
    lines = src.splitlines(keepends=True)
    out = []
    comment_count = 0
    heredoc_tag = None
    heredoc_strip_tabs = False
    heredoc_buf = []
    heredoc_is_python = False
    in_sq = False
    in_dq = False

    heredoc_re = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")

    for idx, line in enumerate(lines):
        if idx == 0 and line.startswith("#!"):
            out.append(line)
            continue

        if heredoc_tag is not None:
            cmp_line = line.lstrip("\t").rstrip("\r\n") if heredoc_strip_tabs else line.rstrip("\r\n")
            if cmp_line == heredoc_tag:
                body = "".join(heredoc_buf)
                if heredoc_is_python:
                    body, hc = strip_python(body)
                    comment_count += hc
                out.append(body)
                out.append(line)
                heredoc_tag = None
                heredoc_buf = []
                heredoc_is_python = False
                continue
            heredoc_buf.append(line)
            continue

        if not in_sq and not in_dq:
            cleaned, hc = strip_hash_line(line)
            comment_count += hc
            if cleaned is None:
                continue
            work = cleaned
        else:
            work = line

        i = 0
        while i < len(work):
            c = work[i]
            if in_sq:
                if c == "'":
                    in_sq = False
                i += 1
            elif in_dq:
                if c == "\\" and i + 1 < len(work):
                    i += 2
                elif c == '"':
                    in_dq = False
                    i += 1
                else:
                    i += 1
            else:
                if c == "\\" and i + 1 < len(work):
                    i += 2
                elif c == "'":
                    in_sq = True
                    i += 1
                elif c == '"':
                    in_dq = True
                    i += 1
                else:
                    i += 1

        out.append(work)

        if not in_sq and not in_dq:
            m = heredoc_re.search(work)
            if m:
                heredoc_strip_tabs = m.group(1) == "-"
                heredoc_tag = m.group(3)
                heredoc_buf = []
                heredoc_is_python = "python" in work or heredoc_tag in ("PYEOF", "PY")

    if heredoc_buf:
        out.extend(heredoc_buf)
    return "".join(out), comment_count


def strip_yaml(src: str) -> tuple[str, int]:
    lines = src.splitlines(keepends=True)
    out = []
    comment_count = 0
    heredoc_tag = None
    heredoc_indent = 0
    heredoc_buf = []
    heredoc_re = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")

    for line in lines:
        if heredoc_tag is not None:
            stripped = line.strip()
            if stripped == heredoc_tag:
                body = "".join(heredoc_buf)
                dedented_lines = []
                min_indent = None
                for bl in body.splitlines(keepends=True):
                    if bl.strip():
                        ind = len(bl) - len(bl.lstrip(" "))
                        min_indent = ind if min_indent is None else min(min_indent, ind)
                if min_indent is None:
                    min_indent = 0
                dedented = "".join(bl[min_indent:] if len(bl) >= min_indent else bl for bl in body.splitlines(keepends=True))
                stripped_py, hc = strip_python(dedented)
                comment_count += hc
                pad = " " * min_indent
                reindented = "".join((pad + bl if bl.strip() else bl) for bl in stripped_py.splitlines(keepends=True))
                out.append(reindented)
                out.append(line)
                heredoc_tag = None
                heredoc_buf = []
                continue
            heredoc_buf.append(line)
            continue

        cleaned, hc = strip_hash_line(line)
        comment_count += hc
        if cleaned is None:
            continue
        out.append(cleaned)
        m = heredoc_re.search(cleaned)
        if m and m.group(3) in ("PY", "PYEOF"):
            heredoc_tag = m.group(3)
            heredoc_buf = []

    if heredoc_buf:
        out.extend(heredoc_buf)
    return "".join(out), comment_count


def normalize_blank_lines(src: str) -> str:
    if not src:
        return src
    src = re.sub(r"\n{3,}", "\n\n", src)
    if src.startswith("\n"):
        src = src.lstrip("\n")
    if not src.endswith("\n"):
        src += "\n"
    return src


def process_file(path: Path, root: Path) -> tuple[str, str, int]:
    rel = path.relative_to(root).as_posix()
    src = path.read_text(encoding="utf-8")
    ext = path.suffix
    if ext == ".swift":
        cleaned, count = strip_swift(src, is_package_swift=(rel == "Package.swift"))
    elif ext in (".c", ".h"):
        cleaned, count = strip_c_like(src, allow_single_quote=True)
    elif ext == ".strings":
        cleaned, count = strip_c_like(src, allow_single_quote=False)
    elif ext in (".js", ".mjs"):
        cleaned, count = strip_js(src)
    elif ext == ".sh":
        cleaned, count = strip_shell(src)
    elif ext == ".yml":
        cleaned, count = strip_yaml(src)
    elif ext == ".py":
        cleaned, count = strip_python(src)
    else:
        return src, src, 0
    if count > 0:
        cleaned = normalize_blank_lines(cleaned)
    return src, cleaned, count


def main() -> int:
    parser = argparse.ArgumentParser()
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--check", action="store_true")
    group.add_argument("--strip", action="store_true")
    parser.add_argument("--root", default=".")
    args = parser.parse_args()

    root = Path(args.root).resolve()
    files_scanned = 0
    files_changed = 0
    total_comments = 0
    violations = []

    for path in iter_target_files(root):
        files_scanned += 1
        rel = path.relative_to(root).as_posix()
        orig, cleaned, count = process_file(path, root)
        if count > 0 or (args.strip and cleaned != orig):
            total_comments += count
            if args.strip:
                if cleaned != orig:
                    path.write_text(cleaned, encoding="utf-8")
                    files_changed += 1
            else:
                if count > 0:
                    violations.append((rel, count))

    if args.strip:
        print(f"Scanned {files_scanned} files, stripped {total_comments} comment(s) across {files_changed} file(s).")
        return 0

    if violations:
        print(f"FAIL: Found {total_comments} comment(s) in {len(violations)} of {files_scanned} file(s):")
        for rel, count in violations[:50]:
            print(f"  {rel}: {count} comment(s)")
        if len(violations) > 50:
            print(f"  ... and {len(violations) - 50} more file(s)")
        return 1

    print(f"OK: 0 comments found across {files_scanned} file(s).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
