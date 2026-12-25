# asonas/skills

Self-authored agent skills, published as the `asonas` plugin for Claude Code and Codex. Each skill lives in `skills/<name>/` with `SKILL.md` and any required references or scripts.

## Install

Claude Code:

```sh
claude plugin marketplace add asonas/skills
claude plugin install asonas@asonas-skills
```

Codex:

```sh
codex plugin marketplace add asonas/skills
codex plugin add asonas@asonas-skills
```

Skills are invoked with the plugin prefix: `$asonas:today` or `$asonas:wrapup` in Codex, and `/asonas:today` or `/asonas:wrapup` in Claude Code.

## Source and distribution

Edit skill sources here and publish reviewed changes to `main`; installed plugins pick them up on the next marketplace update. Do not edit installed copies in the plugin caches. Bundled scripts are referenced from the skill directory (`<skill-dir>`), never from a fixed install path, because the cache location differs between agents.

## Work dispatch: yarukoto, oyakata and task-lead

Three skills work together to turn to-do items into reviewed commits.

```
asonas / Muse / any Rex pane / agents --yarukoto add--> <vault>/yarukoto/<id>.md
                                         \--one-line notice--> oyakata (parent session, /loop)
oyakata --muse-task start--> task-lead (Claude lead, tab in the parent's Rex session) --rex split--> Codex coder
task-lead --muse-task notify--> oyakata --> results written back to the item
```

- `yarukoto` keeps tasks, habits and read-later items as Markdown files with YAML frontmatter in the Vault. Every caller uses the same script, which owns IDs, the schema and locking. Items added from inside an agent start as proposals. The parent session places each one on a value x required-judgment matrix and either accepts it or asks asonas.
- `owner: asonas` marks tasks for asonas to do personally; oyakata leaves them to asonas. `yarukoto things-sync` syncs these tasks with Things 3 only for this machine's assigned areas.
- `oyakata` is a Claude Code session that asonas runs through `/loop`. Each call is one round: it hands repository tasks to leads, answers read-only tasks itself, and records results on the items. Notices make a long loop interval sufficient.
- All of it runs in Rex. Start the parent with `rex new oyakata -c ~ -- claude "/loop 30m /asonas:oyakata"` and open the `oyakata` session. Each lead is a tab in that session, labeled with the title the parent gave it and with its coders as panes, so the sidebar lists the leads under `oyakata`. Without a running parent, a lead gets a Rex session of its own.
- Notices go to an inbox file that the parent waits on, not to its pane, so they cannot be mixed into text asonas is typing.
- Items reach every machine through Obsidian Sync, so any machine may add them, and item IDs carry the machine name.
- Items belong to an area, `work` or `personal`, and each area has one `oyakata` on the machine that holds its repositories, registered with `yarukoto parent --claim --area`. Two parents of one area would pick up the same task before Sync shows the other's claim.
- Callers do not pick the area. It comes from the repository owner listed in the vault's `yarukoto/yarukoto-config.md`; otherwise the item is `unsorted` and the personal parent, which runs on an always-on machine, sorts it.
- `task-lead` is the unattended lead started by `muse-task`. It has Codex implement in a new worktree, verifies the result and makes signed commits, then reports through a result file.
- `yarukoto intake`, run hourly by `yarukoto watch`, proposes new requests for asonas from Jira, Slack and esa. A read-only Claude finds them, and the script drops links it did not really read and merges what an open item already covers. Because other people wrote the text, oyakata never accepts these without asking asonas.
- `yarukoto flags` compares items with the leads that are really running, so a stalled or orphaned task does not depend on the parent's memory. `yarukoto asks` numbers the questions waiting for asonas and keeps each number until it is answered. The board shows the same questions in their own lane and only reads the numbers.
- asonas may talk to a lead directly in its terminal. The lead runs `muse-task take`, and the parent can neither message nor close it until `muse-task release`. Leads record what they are doing with `muse-task report`.
- `yarukoto talk` opens one pane beside the parent that asks the waiting questions one at a time, starting from the item records rather than the parent's conversation. asonas answers in plain words. After each answer the pane closes that topic, previews the next one and stops; the next question appears only after asonas says to go on. A Claude Code hook records every message as typed, and the model can only point at the message that is the answer, so an answer never contains the model's wording. The parent's terminal shows only the number of waiting questions.
- To choose one question, run `yarukoto talk quick` yourself in a separate Rex terminal on the Mac running that area's parent. In Rex Settings > Interface > Quick Terminal, set Host to This Mac and record a shortcut. Start the picker once, then use the shortcut to hide and show it. Use `j`/`k` to move, `/` to search and Enter to discuss the selected question. The conversation stays on that topic. `/exit` returns to the picker and `q` exits to the shell.
- An item alone grants no permission to merge into main, push or write to external services. These require asonas's direct instruction in the parent terminal or a one-time permit for a supported operation. A hook in either consultation pane shows the scope and records an immediate affirmative reply in a local ledger. A program running as the same user could still edit the ledger or type into the pane.
- In addition to push and pull request permits, the parent can prepare a main merge with `yarukoto talk propose-merge`. It pins the commits through a specific SHA and shows the checks, exclusions and impact. The user can approve a local merge or include a push if offered. Only the parent can consume the permit. `talk use` rechecks the item, checkout, source tip, GitHub origin and expected merge tree. The parent then performs the approved Git operations.
- `yarukoto` and `muse-task` are called by these short names, from skills and from shells outside the plugin such as Muse over SSH. `mise run agents:update` writes both to `~/.local/bin`; they run the installed plugin. On a machine without that task, link the scripts from this clone, for example `ln -s ~/ghq/github.com/asonas/skills/skills/yarukoto/scripts/yarukoto ~/.local/bin/yarukoto`.
- `meet-notes-sync` saves Google Meet "Notes by Gemini" documents into the Vault from a weekday LaunchAgent, archives the mails it saved, and adds proposals for asonas's own follow-ups. Proposals start as `proposed` like any agent addition.
- `people-graph` writes one Vault note per coworker, team and recurring meeting from Calendar, Slack and esa on weekday mornings, linked so Obsidian's Graph View shows asonas's work relationships. It writes only facts and never touches text outside its generated block.

The decision records behind this setup are private and live in the Vault.

## Work map

`work-map` grows a JSON Canvas in the Vault that maps people, teams, features and terms at work, from Kikimimi meeting summaries. The agent running the skill writes a proposal, and the `bin/work-map` command of the private context-board repository checks it, previews it and writes only the operations asonas accepts. Settings, including where context-board is checked out, live in `~/.config/work-map/config.json`; the skill holds no paths.

## Private runtime data

Skills may contain personal workflow conventions, but must not contain conversation exports, internal project records, search results, or real benchmark questions. Keep those in the local Vault. Wiki inspection records use `.agent-state/wiki-update/`; search benchmark data uses `.agent-state/vault-rag/`.

## Tests

```sh
mise exec -- ruby test/apple_interface_guidelines_scripts_test.rb
bash test/apple_interface_guidelines_skill_test.sh
bash test/task_lead_muse_task_test.sh
mise exec -- ruby test/vault_state_test.rb
mise exec -- ruby test/meet_notes_sync_test.rb
mise exec -- ruby test/yarukoto_test.rb
mise exec -- ruby test/yarukoto_board_test.rb
mise exec -- ruby test/yarukoto_board_question_test.rb
mise exec -- ruby test/yarukoto_watch_test.rb
mise exec -- ruby test/yarukoto_talk_test.rb
mise exec -- ruby test/yarukoto_merge_git_test.rb
mise exec -- ruby test/yarukoto_quick_picker_test.rb
```

Tests use synthetic fixtures and temporary directories, not the personal Vault. Validate skill metadata and inspect references before publishing, and check the manifests with `claude plugin validate .`.
