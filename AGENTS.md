# Instructions for agents

For how work is tracked (issues, labels, pull requests, releases), see [CONTRIBUTING.md](CONTRIBUTING.md).

## In every session

The person you work with often reads on a phone, between other things, with no context. They need to see at a glance where the work stands.

- A session works on one GitHub issue. Read the issue, its comments and any linked PR or review first, then do the research you need before proposing anything.
- Lead with the answer in plain words: what is wrong, what you found, and the fix you recommend, or the one choice you need from them. Leave out file paths, test names and history unless they ask.
- In an interactive session, make no edits until the person says go.
- Check a doubt before you raise it. For example, if CI runs the full test suite, green CI on the pushed head already proves the suite passed.
- Genuinely separate work you find becomes its own issue, not part of this PR.
- End every reply with exactly one status line, as the very last line:
  - `✅ PR #N ready to review`: pushed and marked ready for review on GitHub. CI and review run after that; you don't wait for them.
  - `✅ Nothing left here: <why, in a few words>`: merged, closed or handed off; the session can be closed.
  - `⏳ Not done: <what is left, in a few words>`
  - `❓ Waiting on you: <the one question>`

## Heavy work and the owner's computers

Only for computers that have the command `machines`. Skip this anywhere else.

- **Heavy build on the Mac mini** (Xcode, Swift, signing): put `mac-run --disk N --` in front. N is how many GB it needs while building. Builds run one after the other. When it refuses because the disk is too full, remove only this project's own old build output, and only as the managed build rule below allows.
- **Heavy command on a Linux computer** (keeps several cores busy for more than half a minute: builds, full test runs, renders): run `machines setup` there first and put the load balancer command it names in front, with `--cores N`. It runs on the freer computer, or waits until one is free. The results land where you started it.
- N is how many cores it will really use. Limit the command to the same number, for example `-j N`.
- Add `--here` when it needs a server, database, container or screen on this machine, and `--project <name>` when starting it over SSH outside a T3 thread.
- Run heavy commands in the background or with a long timeout. When the load balancer says there is no room soon, tell the owner in this thread what takes the room and ask what to do, then carry on with work that needs no heavy command.
- If nobody answers, leave the job in the queue. Never go around the load balancer or `mac-run`, stop someone else's job, or change the priority (`machines priority` is read-only for agents; only the owner changes it).
- **Need a simulator, phone, engine, model or other big tool?** Run `machines <name>` before you install one. It says which computer has it and how busy that is. "Unknown" or "not on the list" means ask the owner.
- A program seems frozen on a Linux computer? The heat guard may have stopped it. `machines setup` names the command that shows this. Only the owner releases it.
- A computer seems slow, hot or full? `machines health` shows what the owner's app shows, `machines health 6` the last 6 hours too.
- `machines macbook on` lets agents use the laptop, `off` ends it. Only when the owner asks for it.
- Heavy commands here, all on the Mac mini:
  - Managed build: `mac-run --disk 4 -- python3 scripts/bounded_build.py run`. Its old output is removed only the way [docs/BUILD-STORAGE.md](docs/BUILD-STORAGE.md) says, after the owner approves the exact plan, also when the disk is too full.
  - Ad-hoc Xcode build from the [README](README.md#build-from-source): put `mac-run --disk 10 --` in front of `xcodebuild`.
  - Full test runs: `mac-run --disk 10 -- bash scripts/test-cooperative.sh` and `mac-run --disk 10 -- python3 -m unittest discover -s scripts/tests -v`
