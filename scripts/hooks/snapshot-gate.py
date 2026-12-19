#!/usr/bin/env python3
"""Antigravity PreToolUse hook that enforces passing snapshot tests before git commit.

Also invoked by `ios/scripts/snapshot-tests.sh`:
  - `--print-fingerprint [REPO_DIR]`: prints the current working-tree fingerprint.
  - `--write-stamp [REPO_DIR] [--expected HASH]`: writes the pass stamp (only if the
    current working-tree fingerprint still matches `--expected` when provided).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
from collections.abc import Sequence
from pathlib import Path

RELEVANT_PATHS: tuple[str, ...] = (
    "ios/TriptychApp",
    "ios/TriptychCore",
    "ios/TriptychShareExtension",
    "ios/TriptychSnapshotTests",
    "ios/Triptych.xcodeproj",
    "ios/project.yml",
)

GOLDEN_PREFIX = "ios/TriptychSnapshotTests/__Snapshots__/"
STAMP_FILENAME = "snapshot-pass-stamp"

# Git global options that consume the next argument.
GIT_GLOBAL_OPTS_WITH_ARG = {
    "-C",
    "-c",
    "--git-dir",
    "--work-tree",
    "--namespace",
    "--super-prefix",
    "--config-env",
}

# `git commit` options that consume the next argument (excluding -S/-u which take optional attached args).
COMMIT_OPTS_WITH_ARG = {
    "-m",
    "-F",
    "-C",
    "-c",
    "-t",
    "--message",
    "--file",
    "--reuse-message",
    "--reedit-message",
    "--fixup",
    "--squash",
    "--template",
    "--author",
    "--date",
    "--cleanup",
    "--pathspec-from-file",
}

# Short `git commit` flags that consume the remainder of the token (or the next token).
COMMIT_SHORT_OPTS_WITH_ARG = {"m", "F", "C", "c", "t"}

# Leading shell wrappers that precede the actual command.
PREFIX_WRAPPERS = {"time", "command", "builtin", "exec", "nohup", "sudo"}
SUBSHELL_NAMES = {"sh", "bash", "zsh", "dash", "ksh"}


def run_git(repo_dir: str, args: Sequence[str], *, text: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args],
        cwd=repo_dir,
        capture_output=True,
        text=text,
        check=False,
    )


def resolve_repo_paths(start_dir: str) -> tuple[str, str] | None:
    """Return (repo_root, git_dir) for `start_dir`, or None if not inside a git repo."""
    if not start_dir or not os.path.isdir(start_dir):
        return None
    top = run_git(start_dir, ["rev-parse", "--show-toplevel"])
    if top.returncode != 0:
        return None
    repo_root = top.stdout.strip()
    gd = run_git(repo_root, ["rev-parse", "--git-dir"])
    if gd.returncode != 0:
        return None
    git_dir = gd.stdout.strip()
    if not os.path.isabs(git_dir):
        git_dir = os.path.normpath(os.path.join(repo_root, git_dir))
    return repo_root, git_dir


def is_triptych_repo(repo_root: str) -> bool:
    return os.path.isfile(os.path.join(repo_root, "ios", "scripts", "snapshot-tests.sh"))


def git_blob_sha1(path: str) -> str:
    """Compute the exact SHA-1 git stores for a regular file or symlink."""
    if os.path.islink(path):
        data = os.readlink(path).encode("utf-8", errors="surrogateescape")
    else:
        with open(path, "rb") as f:
            data = f.read()
    header = f"blob {len(data)}\0".encode("ascii")
    h = hashlib.sha1()
    h.update(header)
    h.update(data)
    return h.hexdigest()


def compute_working_tree_fingerprint(repo_root: str) -> str:
    """SHA-256 over sorted (path, git_blob_sha1) for all non-ignored files in RELEVANT_PATHS."""
    res = run_git(
        repo_root,
        [
            "ls-files",
            "-z",
            "--cached",
            "--others",
            "--exclude-standard",
            "--",
            *RELEVANT_PATHS,
        ],
        text=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"git ls-files failed: {res.stderr.decode(errors='replace').strip()}")

    paths = sorted({p.decode("utf-8", errors="surrogateescape") for p in res.stdout.split(b"\0") if p})
    digest = hashlib.sha256()
    for rel_path in paths:
        full_path = os.path.join(repo_root, rel_path)
        if not os.path.lexists(full_path) or (os.path.isdir(full_path) and not os.path.islink(full_path)):
            continue
        blob_sha = git_blob_sha1(full_path)
        digest.update(f"{rel_path}\0{blob_sha}\n".encode("utf-8", errors="surrogateescape"))
    return digest.hexdigest()


def compute_index_fingerprint(repo_root: str) -> str:
    """SHA-256 over sorted (path, staged_blob_sha1) for all indexed files in RELEVANT_PATHS."""
    res = run_git(
        repo_root,
        ["ls-files", "-s", "-z", "--", *RELEVANT_PATHS],
        text=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"git ls-files -s failed: {res.stderr.decode(errors='replace').strip()}")

    entries: list[tuple[str, str]] = []
    for raw in res.stdout.split(b"\0"):
        if not raw:
            continue
        meta_b, _, path_b = raw.partition(b"\t")
        if not path_b:
            continue
        parts = meta_b.decode("ascii", errors="replace").split()
        if len(parts) < 2:
            continue
        mode, blob_sha = parts[0], parts[1]
        if mode == "160000":  # Skip gitlink/submodule entries to match working-tree mode.
            continue
        rel_path = path_b.decode("utf-8", errors="surrogateescape")
        entries.append((rel_path, blob_sha))

    entries.sort(key=lambda item: item[0])
    digest = hashlib.sha256()
    for rel_path, blob_sha in entries:
        digest.update(f"{rel_path}\0{blob_sha}\n".encode("utf-8", errors="surrogateescape"))
    return digest.hexdigest()


def print_fingerprint(start_dir: str) -> int:
    resolved = resolve_repo_paths(start_dir)
    if not resolved:
        return 0
    repo_root, _ = resolved
    print(compute_working_tree_fingerprint(repo_root))
    return 0


def write_stamp(start_dir: str, expected_fp: str | None = None) -> int:
    resolved = resolve_repo_paths(start_dir)
    if not resolved:
        return 0
    repo_root, git_dir = resolved
    fp = compute_working_tree_fingerprint(repo_root)
    if expected_fp and fp != expected_fp:
        print("==> Working tree changed during snapshot run; skipping pass stamp.")
        return 0
    stamp_path = os.path.join(git_dir, STAMP_FILENAME)
    tmp_path = f"{stamp_path}.{os.getpid()}.tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(fp + "\n")
    os.replace(tmp_path, stamp_path)
    print(f"==> Recorded snapshot pass stamp ({fp[:12]})")
    return 0


def split_shell_segments(cmd: str, _depth: int = 0) -> list[list[str]]:
    """Split a shell command string into token lists per pipeline/chain/newline segment.

    Recursively expands `sh/bash/zsh -c "..."` and `eval "..."` so wrapped commands
    are inspected too.
    """
    if _depth > 4:
        return []

    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=";&|()\n")
        lex.whitespace = " \t\r"
        lex.commenters = ""
        lex.whitespace_split = True
        tokens = list(lex)
    except ValueError:
        segments: list[list[str]] = []
        for part in re.split(r"&&|\|\||[;|\n]", cmd):
            toks = part.strip().split()
            if toks:
                segments.append(toks)
        return segments

    raw_segments: list[list[str]] = []
    current: list[str] = []
    separators = {"&&", "||", ";", "|", "&", "\n", "(", ")", "{", "}"}
    for tok in tokens:
        if tok in separators or (tok and all(c in ";|&\n()" for c in tok)):
            if current:
                raw_segments.append(current)
                current = []
        else:
            current.append(tok)
    if current:
        raw_segments.append(current)

    expanded: list[list[str]] = []
    for seg in raw_segments:
        expanded.append(seg)
        _, rest = strip_wrappers(seg)
        if not rest:
            continue
        exe = os.path.basename(rest[0])
        if exe in SUBSHELL_NAMES:
            # Find `-c <script>` (or `-lc`, `-ec`, etc.)
            for idx, tok in enumerate(rest[1:], start=1):
                if tok == "--":
                    break
                if tok.startswith("-") and not tok.startswith("--") and "c" in tok[1:]:
                    if idx + 1 < len(rest):
                        expanded.extend(split_shell_segments(rest[idx + 1], _depth + 1))
                    break
        elif exe == "eval" and len(rest) >= 2:
            expanded.extend(split_shell_segments(" ".join(rest[1:]), _depth + 1))
    return expanded


def strip_wrappers(tokens: list[str]) -> tuple[list[str], list[str]]:
    """Strip leading VAR=VAL assignments, `env`, and shell prefix wrappers."""
    wrapper_opts_with_arg = {
        "env": {"-u", "-C", "-S", "--unset", "--chdir", "--split-string"},
        "sudo": {"-u", "-g", "-C", "-h", "-p", "-r", "-t", "-U"},
        "time": {"-f", "-o"},
    }
    env_assigns: list[str] = []
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if tok in ("(", "{", "!", "env") or tok in PREFIX_WRAPPERS:
            wrapper = tok
            i += 1
            opts_with_arg = wrapper_opts_with_arg.get(wrapper, set())
            while i < len(tokens) and tokens[i].startswith("-"):
                flag = tokens[i]
                i += 1
                if flag == "--":
                    break
                if flag in opts_with_arg and i < len(tokens):
                    i += 1
            continue
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            env_assigns.append(tok)
            i += 1
            continue
        break
    return env_assigns, tokens[i:]


def parse_git_command(tokens: list[str]) -> tuple[str | None, str, list[str]] | None:
    """If `tokens` invokes git, return (minus_C_dir, subcommand, subcommand_args)."""
    if not tokens:
        return None
    exe = os.path.basename(tokens[0])
    if exe != "git":
        return None

    git_c_dir: str | None = None
    i = 1
    while i < len(tokens):
        tok = tokens[i]
        if tok == "--":
            i += 1
            break
        if tok in GIT_GLOBAL_OPTS_WITH_ARG:
            if tok == "-C" and i + 1 < len(tokens):
                git_c_dir = tokens[i + 1] if git_c_dir is None else os.path.join(git_c_dir, tokens[i + 1])
            i += 2
            continue
        if tok.startswith("-C") and len(tok) > 2:
            val = tok[2:]
            git_c_dir = val if git_c_dir is None else os.path.join(git_c_dir, val)
            i += 1
            continue
        if tok.startswith("-"):
            i += 1
            continue
        return git_c_dir, tok, tokens[i + 1 :]
    return None


def path_is_relevant(pathspec: str, current_dir: str, repo_root: str | None) -> bool:
    if not pathspec or pathspec in (".", "./"):
        return True
    # Fail-safe on globs or git magic pathspecs like `:(top)ios/TriptychApp` or `:/ios/TriptychApp`.
    if any(ch in pathspec for ch in ("*", "?", "[")) or pathspec.startswith(":"):
        return True

    if repo_root:
        if os.path.isabs(pathspec):
            parent, base = os.path.split(os.path.normpath(pathspec))
            abs_p = (
                os.path.normpath(os.path.join(os.path.realpath(parent), base))
                if base
                else os.path.realpath(parent)
            )
        else:
            abs_p = os.path.normpath(os.path.join(os.path.realpath(current_dir), pathspec))
        try:
            rel = os.path.relpath(abs_p, os.path.realpath(repo_root))
        except ValueError:
            return True
    else:
        rel = os.path.normpath(pathspec)

    if rel in (".", "") or rel.startswith(".."):
        return rel in (".", "")
    for target in RELEVANT_PATHS:
        if (
            rel == target
            or rel.startswith((target + os.sep, target + "/"))
            or target.startswith((rel + os.sep, rel + "/"))
        ):
            return True
    return False


def git_add_may_stage_relevant(args: list[str], current_dir: str, repo_root: str | None) -> bool:
    """Return True if a `git add` invocation could stage files in RELEVANT_PATHS."""
    saw_path = False
    after_dd = False
    for tok in args:
        if not after_dd and tok == "--":
            after_dd = True
            continue
        if not after_dd and tok.startswith("-"):
            if tok in ("-A", "--all", "-u", "--update") or (
                not tok.startswith("--") and any(c in tok[1:] for c in ("A", "u"))
            ):
                return True
            continue
        saw_path = True
        if path_is_relevant(tok, current_dir, repo_root):
            return True
    return not saw_path


def commit_stages_working_tree(args: list[str]) -> bool:
    """Return True if `git commit` args include -a/--all or explicit pathspecs."""
    i = 0
    after_dd = False
    while i < len(args):
        tok = args[i]
        if after_dd:
            return True
        if tok == "--":
            after_dd = True
            i += 1
            continue
        if tok in ("-a", "--all"):
            return True
        if tok in COMMIT_OPTS_WITH_ARG:
            i += 2
            continue
        if tok.startswith("--"):
            i += 1
            continue
        if tok.startswith("-") and len(tok) > 1:
            short = tok[1:]
            for idx, ch in enumerate(short):
                if ch == "a":
                    return True
                if ch in COMMIT_SHORT_OPTS_WITH_ARG:
                    # Remainder of token is the option value; if at end, next token is the value.
                    if idx == len(short) - 1:
                        i += 1
                    break
                if ch in ("S", "u"):
                    # -S and -u take an optional attached value (remainder of token), never next token.
                    break
            i += 1
            continue
        # Positional argument (pathspec)
        return True
    return False


def emit(decision: str, reason: str = "") -> int:
    payload = {"decision": decision}
    if reason:
        payload["reason"] = reason
    sys.stdout.write(json.dumps(payload) + "\n")
    return 0


def check_stamp_tampering(segments: list[list[str]]) -> str | None:
    """Block direct shell writes to snapshot-pass-stamp or direct --write-stamp calls."""
    readonly_cmds = {"cat", "ls", "head", "tail", "stat", "test", "[", "git", "rg", "grep", "echo", "printf"}
    for seg in segments:
        _, rest = strip_wrappers(seg)
        if not rest:
            continue
        exe = os.path.basename(rest[0])
        if "--write-stamp" in rest and exe not in readonly_cmds:
            return (
                "Do not invoke '--write-stamp' directly. "
                "Run './ios/scripts/snapshot-tests.sh' to verify snapshots."
            )
        if any(STAMP_FILENAME in tok for tok in seg):
            has_redirect = any(">" in tok for tok in seg)
            if has_redirect or exe not in readonly_cmds:
                return (
                    "Do not modify snapshot-pass-stamp directly. "
                    "Run './ios/scripts/snapshot-tests.sh' to verify snapshots."
                )
    return None


def check_record_mode(segments: list[list[str]]) -> str | None:
    for seg in segments:
        env_assigns, rest = strip_wrappers(seg)
        # Check inline env assignments: TEST_RUNNER_SNAPSHOT_RECORD=1 ...
        for assign in env_assigns:
            name, _, val = assign.partition("=")
            if name == "TEST_RUNNER_SNAPSHOT_RECORD" and val.lower() not in ("", "0", "false", "no"):
                return (
                    "Recording new golden snapshots requires user approval. "
                    "Show the visual diff to the user first and ask before re-recording."
                )
        if not rest:
            continue
        exe = os.path.basename(rest[0])
        # Check `export TEST_RUNNER_SNAPSHOT_RECORD=1` / `declare -x TEST_RUNNER_SNAPSHOT_RECORD=1`
        if exe in ("export", "declare", "typeset"):
            for tok in rest[1:]:
                if "=" in tok:
                    name, _, val = tok.partition("=")
                    if name == "TEST_RUNNER_SNAPSHOT_RECORD" and val.lower() not in ("", "0", "false", "no"):
                        return (
                            "Recording new golden snapshots requires user approval. "
                            "Show the visual diff to the user first and ask before re-recording."
                        )
        # Check `ios/scripts/snapshot-tests.sh --record`
        if any("snapshot-tests.sh" in tok for tok in rest) and "--record" in rest:
            return (
                "Running ios/scripts/snapshot-tests.sh --record requires user approval. "
                "Show the visual diff to the user first and ask before re-recording."
            )
    return None


def changed_relevant_files_index(repo_root: str) -> tuple[list[str], list[str]]:
    res = run_git(repo_root, ["diff", "--cached", "--name-only", "-z", "--", *RELEVANT_PATHS], text=False)
    if res.returncode != 0:
        raise RuntimeError(f"git diff --cached failed: {res.stderr.decode(errors='replace').strip()}")
    files = [p.decode("utf-8", errors="surrogateescape") for p in res.stdout.split(b"\0") if p]
    goldens = [f for f in files if f.startswith(GOLDEN_PREFIX)]
    return files, goldens


def changed_relevant_files_worktree(repo_root: str) -> tuple[list[str], list[str]]:
    res = run_git(repo_root, ["status", "--porcelain", "-z", "--", *RELEVANT_PATHS], text=False)
    if res.returncode != 0:
        raise RuntimeError(f"git status failed: {res.stderr.decode(errors='replace').strip()}")
    files: list[str] = []
    entries = res.stdout.split(b"\0")
    i = 0
    while i < len(entries):
        raw = entries[i]
        i += 1
        if len(raw) < 4:
            continue
        status = raw[:2].decode("ascii", errors="replace")
        path = raw[3:].decode("utf-8", errors="surrogateescape")
        files.append(path)
        # In `-z` mode, renames/copies emit the original path as the next NUL-delimited entry.
        if "R" in status or "C" in status:
            i += 1
    goldens = [f for f in files if f.startswith(GOLDEN_PREFIX)]
    return files, goldens


def evaluate_command(cmd: str, initial_cwd: str) -> tuple[str, str]:
    if not cmd.strip():
        return "allow", ""

    segments = split_shell_segments(cmd)

    # 1. Block direct tampering with the pass stamp.
    tamper_reason = check_stamp_tampering(segments)
    if tamper_reason:
        return "deny", tamper_reason

    # 2. Gate --record / TEST_RUNNER_SNAPSHOT_RECORD so agents never silently overwrite goldens.
    record_reason = check_record_mode(segments)
    if record_reason:
        return "force_ask", record_reason

    # 3. Inspect any `git commit` in the command chain.
    current_dir = initial_cwd
    dir_unknown = False
    preceding_relevant_add = False

    def is_dynamic_path(p: str) -> bool:
        return any(ch in p for ch in ("$", "`")) or p == "-"

    for seg in segments:
        _, rest = strip_wrappers(seg)
        if not rest:
            continue

        if rest[0] == "cd" and len(rest) >= 2:
            raw_target = rest[1]
            if is_dynamic_path(raw_target):
                dir_unknown = True
            else:
                target = os.path.expanduser(raw_target)
                candidate = (
                    target if os.path.isabs(target) else os.path.normpath(os.path.join(current_dir, target))
                )
                if os.path.isdir(candidate):
                    current_dir = candidate
                    dir_unknown = False
                else:
                    dir_unknown = True
            continue

        parsed = parse_git_command(rest)
        if not parsed:
            continue
        git_c_dir, subcmd, subargs = parsed

        target_dir = current_dir
        target_unknown = dir_unknown
        if git_c_dir:
            if is_dynamic_path(git_c_dir):
                target_unknown = True
            else:
                candidate = (
                    git_c_dir
                    if os.path.isabs(git_c_dir)
                    else os.path.normpath(os.path.join(current_dir, git_c_dir))
                )
                if os.path.isdir(candidate):
                    target_dir = candidate
                    target_unknown = False
                else:
                    target_unknown = True

        if subcmd in ("add", "stage"):
            resolved_add = None if target_unknown else resolve_repo_paths(target_dir)
            if not resolved_add:
                resolved_add = resolve_repo_paths(initial_cwd)
            add_root = resolved_add[0] if resolved_add else None
            if git_add_may_stage_relevant(
                subargs, target_dir if not target_unknown else initial_cwd, add_root
            ):
                preceding_relevant_add = True
            continue

        if subcmd != "commit":
            continue

        resolved = None if target_unknown else resolve_repo_paths(target_dir)
        if not resolved:
            # Fail closed on dynamic/unresolvable cd or git -C targets by falling back to initial_cwd.
            resolved = resolve_repo_paths(initial_cwd)
            if not resolved:
                if target_unknown:
                    return (
                        "force_ask",
                        "Snapshot gate could not resolve the target directory for 'git commit'; "
                        "please review before running.",
                    )
                continue
        repo_root, git_dir = resolved
        if not is_triptych_repo(repo_root):
            continue

        try:
            use_worktree = preceding_relevant_add or commit_stages_working_tree(subargs)
            if use_worktree:
                changed, goldens = changed_relevant_files_worktree(repo_root)
            else:
                changed, goldens = changed_relevant_files_index(repo_root)

            if not changed:
                continue

            stamp_path = os.path.join(git_dir, STAMP_FILENAME)
            recorded_fp = ""
            if os.path.isfile(stamp_path):
                recorded_fp = Path(stamp_path).read_text(encoding="utf-8").strip()

            current_fp = (
                compute_working_tree_fingerprint(repo_root)
                if use_worktree
                else compute_index_fingerprint(repo_root)
            )
        except Exception as exc:
            return "deny", f"Snapshot gate could not verify git state: {exc}"

        if not recorded_fp or recorded_fp != current_fp:
            if recorded_fp and not use_worktree:
                try:
                    wt_fp = compute_working_tree_fingerprint(repo_root)
                except Exception:
                    wt_fp = ""
                if wt_fp == recorded_fp:
                    return (
                        "deny",
                        "Your working tree passed snapshot tests, but the staged index differs from the "
                        "working tree (partial staging or unstaged app edits). Stage all tested app changes "
                        "before committing, or re-run "
                        "'./ios/scripts/snapshot-tests.sh --result-dir .build/snapshot-results' "
                        "on the exact tree you intend to commit.",
                    )
            return (
                "deny",
                "Snapshot tests have not passed for the current app/snapshot changes. "
                "Run './ios/scripts/snapshot-tests.sh --result-dir .build/snapshot-results' "
                "before committing. "
                "If any snapshot test fails with a diff, stop and report the failure and diff artifacts "
                "to the user "
                "for inspection — do not run '--record' without asking.",
            )

        if goldens:
            preview = ", ".join(os.path.basename(g) for g in goldens[:5])
            if len(goldens) > 5:
                preview += f" (+{len(goldens) - 5} more)"
            return (
                "force_ask",
                f"This commit updates golden snapshot PNGs ({preview}). "
                "Confirm you have inspected the visual diff.",
            )

    return "allow", ""


def main(argv: Sequence[str]) -> int:
    # CLI helper modes (not PreToolUse hook mode): errors go to stderr with non-zero exit.
    if len(argv) >= 2 and argv[1] == "--print-fingerprint":
        target = argv[2] if len(argv) >= 3 else os.getcwd()
        return print_fingerprint(target)

    if len(argv) >= 2 and argv[1] == "--write-stamp":
        target = os.getcwd()
        expected: str | None = None
        i = 2
        while i < len(argv):
            if argv[i] == "--expected" and i + 1 < len(argv):
                expected = argv[i + 1]
                i += 2
            else:
                target = argv[i]
                i += 1
        return write_stamp(target, expected)

    cmd = ""
    try:
        raw = sys.stdin.read()
        if not raw.strip():
            return emit("allow")
        payload = json.loads(raw)

        tool_call = payload.get("toolCall") or {}
        if tool_call.get("name") != "run_command":
            return emit("allow")

        args = tool_call.get("args") or {}
        cmd = args.get("CommandLine") or ""
        cwd = payload.get("cwd") or os.getcwd()

        decision, reason = evaluate_command(cmd, cwd)
        return emit(decision, reason)
    except Exception as exc:
        sys.stderr.write(f"snapshot-gate error: {exc}\n")
        if ("git" in cmd and "commit" in cmd) or "--record" in cmd:
            return emit(
                "force_ask", f"Snapshot gate hit an internal error ({exc}); please review before running."
            )
        return emit("allow")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
