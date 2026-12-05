# skills

Agent skills and plugins for Claude Code and Codex.

## ask-me

Agents often end a turn with "please confirm these 4 points", and you answer by typing. `ask-me` sends the agent back to ask those points with its question tool, so you click through a form instead.

A Stop hook reads the last message of each turn. When the end of the message holds a decision list, the hook blocks the stop once and tells the agent to use `AskUserQuestion` (Claude Code) or `request_user_input` (Codex). A `/ask-me` skill clears open decisions on demand, for anything the hook missed.

### Install

Claude Code:

```sh
claude plugin marketplace add ko1ynnky/skills
claude plugin install ask-me@ko1ynnky
```

Codex:

```sh
codex plugin marketplace add ko1ynnky/skills
codex plugin add ask-me@ko1ynnky
```

Codex does not run a plugin's hooks until you trust them. Run `/hooks` after installing, and again after an update that changes the hook, because Codex withdraws trust when the script changes.

Skill only, for any agent that reads skills:

```sh
npx skills add ko1ynnky/skills -s ask-me
```

This route installs the skill and no hook, so nothing runs automatically. Use a plugin route to get the hook.

The hook needs `python3` on your `PATH`. It has no other dependencies.

### What the hook does

It looks at the last 15 non-empty lines, ignoring code, blockquotes and table contents, and blocks when it finds one of these:

- Two or more question lines.
- An ask such as "please confirm" or 確認してほしい点, beside a list or a table.
- A which-one question right after a list.
- An ask that counts its points, such as "3 points to confirm".

It passes a lone question such as "Shall I proceed?", plain reports, next-step lists, and requests to act such as "tell me when the deploy finishes".

It does nothing in non-interactive runs, so `claude -p`, the Agent SDK, `claude mcp serve`, the GitHub Action, `codex exec` and Codex subagents keep their output. The hook never blocks twice in a row, so the agent can always end its turn. The detector reads Japanese and English.

### Tests

```sh
python3 -m unittest discover -s plugins/ask-me/hooks
```

## find-session-id

Each agent's own picker shows only its own recent sessions. `find-session-id` searches Claude Code, Cursor and Codex transcripts at once, and prints the matching session IDs with the command to resume each one. Ask the agent for a past session by topic, or run `/find-session-id`.

### Install

Claude Code:

```sh
claude plugin marketplace add ko1ynnky/skills
claude plugin install find-session-id@ko1ynnky
```

Codex:

```sh
codex plugin marketplace add ko1ynnky/skills
codex plugin add find-session-id@ko1ynnky
```

Any agent that reads skills:

```sh
npx skills add ko1ynnky/skills -s find-session-id
```

The script needs `python3` on your `PATH`. It has no other dependencies, and it only reads your local transcripts.

### Tests

```sh
python3 -m unittest discover -s plugins/find-session-id/skills/find-session-id/scripts
```

## devin-tmux

The Devin CLI is interactive, and an agent's terminal tool cannot type into a program that is already running. So agents tend to restart Devin with `--prompt-file` for every instruction, and in such a turn Devin rejects every operation that needs your confirmation. `devin-tmux` keeps Devin running inside tmux instead. The agent sends follow-up instructions, waits for the turn to end or for a permission prompt, answers the prompt and reads the screen, all without restarting Devin. You can watch the same screen, or attach with `tmux attach -t devin-<name>` and type into it yourself.

This is an unofficial helper. It is not affiliated with or endorsed by Cognition, the maker of Devin. It detects the end of a turn from lines in the Devin CLI's local log, and a permission prompt from the menu on its screen. Neither is a documented interface, so a new Devin CLI version may break it.

### Install

Claude Code:

```sh
claude plugin marketplace add ko1ynnky/skills
claude plugin install devin-tmux@ko1ynnky
```

Codex:

```sh
codex plugin marketplace add ko1ynnky/skills
codex plugin add devin-tmux@ko1ynnky
```

Any agent that reads skills:

```sh
npx skills add ko1ynnky/skills -s devin-tmux
```

It needs `bash`, `tmux`, `python3` and the Devin CLI (`devin`) on your `PATH`. The instructions you send are kept under `~/.local/state/devin-tmux/<name>/` until `stop` removes them.

Devin's own tokens are free on a free model, but the agent driving it reads its whole conversation again every time it is woken up, so the skill keeps those wake-ups few and short. When a turn ends, `wait` hands the agent Devin's last message, read from Devin's local session database, instead of the screen. When a prompt appears, it hands over the full command and the menu.

Run `scripts/devin-tmux.sh setup` once. It changes your Devin settings, keeping what is already there, and leaves a copy of the old file next to it:

- registers `scripts/approve-safe-commands.py` as a Devin `PermissionRequest` hook. The hook approves shell commands that only read, test, lint or type-check, and leaves every other command to the prompt. For the commands it leaves to the prompt, it records the full command under `~/.local/state/devin-tmux/pending/`.
- adds a base deny list to `~/.config/devin/config.json` (pushes, `git -C`, history rewrites, staging everything, `gh pr create`/`merge`, `gh api`).
- adds rules for writing commands the hook can approve to `~/.codeium/windsurf/memories/global_rules.md`.

## 日本語

`ask-me` は、ターンの最後に「次の 4 点を確認してください」と文章で残された判断を、質問ツールで聞き直させるプラグインです。回答を手で打たず、フォームで選べるようになります。

Stop フックが各ターンの最後のメッセージを読み、末尾に判断のリストがあれば、一度だけ停止を止めて `AskUserQuestion`（Claude Code）か `request_user_input`（Codex）で聞くよう指示します。フックが見逃したものは `/ask-me` スキルでまとめて解消できます。

インストールは上の Install の手順です。次の 2 点に注意してください。

- `npx skills` で入るのはスキルだけです。フックは入らないので、自動では動きません。フックにはプラグインでのインストールが要ります。
- Codex では、インストール後に `/hooks` でフックを信頼してください。信頼するまでフックは動きません。スクリプトが変わる更新の後も、信頼し直しが要ります。

`claude -p` や `codex exec` などの非対話の実行では、フックは何もしません。

`find-session-id` は、Claude Code、Cursor、Codex の過去のセッションをまとめてキーワード検索し、再開用のセッション ID を返します。インストールは上の find-session-id の手順です。読むのは手元の履歴だけです。

`devin-tmux` は、Devin CLI を tmux の中で動かし続けるスキルです。エージェントは Devin を起動し直さずに、続きの指示を送り、ターンの終わりや許可待ちを待ち、許可に答えられます。`--prompt-file` で起動し直す方法と違い、確認が要る操作も自動で却下されません。Cognition の公式ツールではありません。ターンの終わりは Devin CLI のログの行で、許可待ちは画面のメニューで判定しているため、Devin CLI の更新で動かなくなることがあります。インストールは上の devin-tmux の手順です。`bash`、`tmux`、`devin` が要ります。付属の `scripts/approve-safe-commands.py` を Devin の `PermissionRequest` フックに登録すると、読み取り・テスト・lint・型チェックだけのコマンドは確認なしで通り、それ以外は従来どおり確認になります（`python3` が要ります）。

## License

MIT
