#!/usr/bin/env python3
"""Bring the user's Devin settings to what devin-tmux expects. Safe to run again: it only adds what is missing.

  python3 setup-devin-config.py <path of approve-safe-commands.py> [--dry-run]

- ~/.config/devin/config.json: registers the approve hook, and adds a base deny list. Rules already there,
  the user's own allow and deny rules included, are kept. A copy of the old file is left next to it.
- ~/.codeium/windsurf/memories/global_rules.md: adds the rules for writing commands that the hook can approve,
  between markers, replacing an older copy of the same block.

Devin reads both when it starts, so restart running sessions (devin-tmux.sh restart <name>).
Project-specific rules (a database container, a deploy command) belong in the project's own allow and deny
lists or the user's config, not in this base list.
"""
import json
import os
import sys
import time

# What an agent driving Devin must never let it run without a person: publishing, rewriting history, staging
# files nobody named, and git -C, which lets git push slip past the git push rule (rules match word by word)
BASE_DENY = [
    "Exec(git push)", "Exec(git -C)", "Exec(git rebase)", "Exec(git reset --hard)", "Exec(git clean)",
    "Exec(git stash)", "Exec(git add -A)", "Exec(git add --all)", "Exec(git add .)", "Exec(git add -u)",
    "Exec(gh pr create)", "Exec(gh pr merge)", "Exec(gh api)",
]

RULES_START = "<!-- devin-tmux: command rules -->"
RULES_END = "<!-- /devin-tmux -->"
RULES = f"""{RULES_START}
## Commands (so that they run without a permission prompt)

- Read files with the read tool, `rg` or `sed -n`, not with `python3 -`, `node -e` or `perl -e` scripts.
- Write and change files with the edit tool, not with `cat >`, `tee` or `sed -i`.
- Keep each command to one line. Leave out `$(...)`, backquotes, heredocs and multi-line scripts.
- Run each check as its own command (`yarn lint`, then the tests). To keep a long output, redirect it to one
  file right in /tmp, such as `> /tmp/lint.log 2>&1`, and read the end of it afterwards.
- Stage files by name (`git add path/a path/b`). Never `git add -A`, `git add .` or `git add -u`.
- Run git in the work folder itself. Never `git -C`, and never `cd` out of the work folder.
{RULES_END}
"""


def config_dir():
    return os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")


def merge_config(config, hook_path):
    changes = []
    perms = config.setdefault("permissions", {})
    deny = perms.setdefault("deny", [])
    for rule in BASE_DENY:
        if rule not in deny:
            deny.append(rule)
            changes.append(f"deny {rule}")
    command = f"python3 {hook_path}"
    entries = config.setdefault("hooks", {}).setdefault("PermissionRequest", [])
    ours = [h for e in entries for h in e.get("hooks", []) if "approve-safe-commands.py" in h.get("command", "")]
    if not ours:
        entries.append({"matcher": "exec", "hooks": [{"type": "command", "command": command, "timeout": 10}]})
        changes.append(f"hook {command}")
    for h in ours:
        if h.get("command") != command:
            changes.append(f"hook {h.get('command')} -> {command}")
            h["command"] = command
    return changes


def merge_rules(text):
    if RULES_START in text and RULES_END in text:
        head, rest = text.split(RULES_START, 1)
        tail = rest.split(RULES_END, 1)[1].lstrip("\n")
        new = head + RULES + ("\n" + tail if tail else "")
    else:
        new = text + ("\n" if text and not text.endswith("\n") else "") + ("\n" if text else "") + RULES
    return new


def write(path, text, dry_run):
    if dry_run:
        return
    if os.path.exists(path):
        backup = f"{path}.bak-{time.strftime('%Y%m%d%H%M%S')}"
        with open(path) as src, open(backup, "w") as dst:
            dst.write(src.read())
        print(f"kept the old file as {backup}")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".tmp", "w") as f:
        f.write(text)
    os.replace(path + ".tmp", path)


def main():
    args = [a for a in sys.argv[1:] if a != "--dry-run"]
    dry_run = "--dry-run" in sys.argv[1:]
    if len(args) != 1 or not os.path.isfile(args[0]):
        sys.exit("usage: setup-devin-config.py <path of approve-safe-commands.py> [--dry-run]")
    hook_path = os.path.abspath(args[0])  # not realpath: a symlinked install keeps working after an update

    path = os.path.join(config_dir(), "devin", "config.json")
    try:
        with open(path) as f:
            config = json.load(f)
    except FileNotFoundError:
        config = {}
    except ValueError as e:
        sys.exit(f"{path} is not valid JSON ({e}); fix it first, nothing was changed")
    changes = merge_config(config, hook_path)
    if changes:
        write(path, json.dumps(config, ensure_ascii=False, indent=2) + "\n", dry_run)
    print(f"{path}: " + ("; ".join(changes) if changes else "already set up"))

    rules_path = os.path.expanduser("~/.codeium/windsurf/memories/global_rules.md")
    try:
        with open(rules_path) as f:
            old = f.read()
    except FileNotFoundError:
        old = ""
    new = merge_rules(old)
    if new != old:
        write(rules_path, new, dry_run)
    print(f"{rules_path}: " + ("updated the command rules" if new != old else "already set up"))
    if dry_run:
        print("dry run: nothing was written")
    elif changes or new != old:
        print("Devin reads these when it starts: run devin-tmux.sh restart <name> for each running session")


if __name__ == "__main__":
    main()
