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

## Work dispatch: yarukoto, oyakata, bantou and task-lead

These skills work together to turn to-do items into pull requests that are ready to look at, or into reviewed commits where a repository takes changes straight to `main`. The parent session runs either `oyakata` or `bantou`; below, `oyakata` stands for both unless `bantou` is named.

```
asonas / Muse / any Rex pane / agents --yarukoto add--> <vault>/yarukoto/<id>.md
                                         \--one-line notice--> oyakata (parent session)
launchd --yarukoto patrol, one-line notice--> oyakata
oyakata --muse-task start--> task-lead (Claude lead, tab in the Rex session "leaders") --rex split--> Codex coder (or the lead itself)
task-lead --push, draft PR--> GitHub --CI, Copilot review--> task-lead (fixes and replies)
task-lead --muse-task notify--> oyakata --> results written back to the item
```

In the repositories listed in its skill, `bantou` starts sessions with one role each instead of a lead:

```
bantou --muse-task start --role--> researcher | formalizer | executor or perf | lander (tabs in one Rex session per repository)
researcher --yarukoto add--> bantou (accepts, orders)
formalizer --spec.md--> executor or perf, lander
executor or perf <--SendMessage--> lander, researcher
executor or perf, lander --evidence run | mutate--> .git/evidence/<commit>
lander --evidence card, in its own tab--> asonas --"入れて"--> lander --> main
lander --evidence card that asks nothing, on trial--> main --> bantou --> asonas
```

- `yarukoto` keeps tasks, habits and read-later items as Markdown files with YAML frontmatter in the Vault. Every caller uses the same script, which owns IDs, the schema and locking. Items added from inside an agent start as proposals. The parent session places each one on a value x required-judgment matrix and either accepts it or asks asonas.
- `owner: asonas` marks tasks for asonas to do personally; oyakata leaves them to asonas. `yarukoto things-sync` syncs these tasks with Things 3 only for this machine's assigned areas.
- Start the parent once with `rex new oyakata -c ~ -- claude "/asonas:oyakata"`. Keep that Claude session and its background inbox reader running. It hands repository tasks to leads, answers read-only tasks itself and records results on the items. Each lead has a tab in the Rex session `leaders`, apart from the parent, and its coders run in panes. `muse-task start` creates that session if it is missing, and refuses to start a lead while several sessions have that name.
- `bantou` is the parent for a machine that only handles `personal`; start it with `claude "/asonas:bantou"` in the same way. It decides what already agreed behavior and designs settle, asks asonas about the rest, and gathers what is ready for `main` and what needs trying by hand into one report. Both parents share [one procedure](skills/yarukoto/references/parent.md) and keep only their differences in their own `SKILL.md`.
- In the repositories listed in its skill, `bantou` splits the work into [roles](skills/task-lead/references/roles.md), one session each: a researcher that recommends the next work, a formalizer that writes down what can happen and what has to come of it, an executor or a perf session that writes the change, and a lander that checks the evidence, takes asonas's answer in its own tab and brings the change into `main`. Their tabs open in a Rex session named after the repository's folder, not in `leaders`, so the sidebar shows which repository each of them works in. Only the parent's terminal starts, answers or closes a role. `muse-task start --role` refuses a second session for a place that is taken, and `unrecorded` in `muse-task ls` marks a start that was cut short and may have left a session running.
- A formalizer runs only for work whose result hangs on order, stored data, several devices or a combination of states, and before anything is built. The lander notes what the table prevented and what it missed, so that the trial can show whether the role is worth its tokens. A perf session takes the place of the executor whenever time, memory or battery tells if the work is done, which includes freezes, stutter and slow checks.
- [One table](skills/task-lead/references/walls.md) says which checks a change needs, by the way it can break: properties over generated input, real code driven through orders of events, model checking where a wrong order loses data and the real code cannot be tried in every order, and so on. Every role uses it. A defect that a lander reproduces comes back as a test in the same change, and the researcher looks for promises that no check watches. The same page says when asonas has to try a change by hand. `bantou` starts no more than three such items at a time across all repositories, and finishes other work with a note of what nobody has seen working.
- [`evidence`](skills/task-lead/scripts/evidence.rb) runs a check at a commit in a clean worktree and keeps the result for 30 days in `.git/evidence`. `evidence mutate` finds out whether the tests notice when the change breaks: it puts the old code back under the new tests, then plants small bugs in the changed lines, one at a time. A bug counts as caught only when a test failed, and one that a check missed stays on record until another check in the repository catches it. It edits only a linked worktree with a detached HEAD and takes every bug out again. Outside a sandbox it runs them where they can write only to that worktree and to temporary folders and caches; inside one, such as Claude Code's, that sandbox's limits apply.
- What asonas reads before a change enters `main` is a card that `evidence card` prints from the lander's few lines, the records and GitHub. It opens with one of three verdicts: ready, needs a decision, or not yet. The last one comes with how the change gets fixed, what happens next, and whether asonas has to do something for a change ahead of it. `evidence card` refuses to say that a change is ready unless the lander itself ran every check that it had planned with `evidence plan` at the present tip, that tip contains the present `main`, no check on GitHub failed or is still running, every signature is good, and a reason is given for each gap. Checks that the lander gave up are shown with the reason. `evidence verify` compares all this with the card that asonas saw, right before the change goes in.
- On trial, ten changes to `asonas/Noren` may enter `main` before asonas has seen the card. The lander writes why nobody has to be asked when a change is ready and touches neither sign-in, permissions, the user's data, the way data is stored nor a release; the card then says that the change goes in. It still asks when a commit holds what may be private, even if a later commit takes it out: a path in the home folder, the name of this Mac, an address in a private network, a mail address that is new to `main`, a secret, or a file that cannot be read as text. `evidence unasked` lists these changes and says which of them asonas has not been told about, and `evidence unasked --stop` ends the trial with the first one that went wrong or that asonas wanted to be asked about. The trial runs only while `autoMode.allow` in `~/.claude/settings.json` holds the exact words that `evidence unasked` prints, which no agent may write there. Each checkout counts its own changes, so the words belong to one Mac and not to settings that several Macs share. Taking them out makes the next card ask again.
- Roles message each other with Claude Code's `SendMessage`. A hook lets a role write only to those that `muse-task peers` lists, at most six messages for each item, and keeps the text in `~/.local/state/muse-task/messages`. If the hook fails, nothing is sent. While asonas talks with a role directly, messages reach it only if it is the lander, which may be about to land. Messages are questions and facts, never permission. All roles but the lander start with an auto mode rule that forbids updating the remote `main`, merging a pull request and marking a draft as ready, even when asonas asks for it there.
- `priority` orders the open items of one repository: one `now` and two `next`. The parent sets it, but cannot change what asonas set without recording asonas's answer.
- The `yarukoto patrol` LaunchAgent drives the regular rounds. Every half hour it checks local work and queues one notice when something new needs attention. Preview with `yarukoto patrol --dry-run`. See the [installation instructions](skills/yarukoto/SKILL.md#定期実行). On a machine without the agent, `/loop 30m /asonas:oyakata` can drive the rounds instead.
- Notices go to an inbox file that the parent waits on, not to its pane, so they cannot be mixed into text asonas is typing.
- Items reach every machine through Obsidian Sync, so any machine may add them, and item IDs carry the machine name.
- Items belong to an area, `work` or `personal`, and each area has one `oyakata` on the machine that holds its repositories, registered with `yarukoto parent --claim --area`. Two parents of one area would pick up the same task before Sync shows the other's claim.
- Callers do not pick the area. It comes from the repository owner listed in the vault's `yarukoto/yarukoto-config.md`; otherwise the item is `unsorted` and the personal parent, which runs on an always-on machine, sorts it.
- `task-lead` is the unattended lead started by `muse-task`. It has Codex implement in a new worktree, verifies the result and makes signed commits, then reports through a result file.
- In repositories that use pull requests, the lead also pushes its own branch, opens a draft PR, waits for CI and the Copilot review with `gh event listen`, and fixes or answers what they raise. None of this needs approval each time. asonas sees the PR only after CI passes, every Copilot comment has an answer and oyakata has checked it. Once asonas has looked and said OK, the lead takes the PR out of draft, provided its head is still the commit asonas saw. oyakata tells asonas when a person approves it, and asonas merges it. The lead stays until the PR is merged or closed.
- To have leads on one machine write the code themselves instead of starting Codex, put `{"coder": "claude"}` in `~/.config/muse-task/config.json` there. Without the file, or with `"codex"`, leads use the Codex coder. The setting applies to leads started afterwards; an unreadable file or unknown value stops `muse-task start`.
- `yarukoto intake`, run hourly by `yarukoto watch`, proposes new requests for asonas from Jira, Slack and esa. A read-only Claude finds them, and the script drops links it did not really read and merges what an open item already covers. Because other people wrote the text, oyakata never accepts these without asking asonas.
- `yarukoto flags` compares items with the leads that are really running, so a stalled or orphaned task does not depend on the parent's memory. A role that stopped at a confirmation or an error is reported even when another role leads the item, and a hook tells the parent within seconds when a confirmation opens in a tab that asonas is not using. `yarukoto asks` numbers the questions waiting for asonas and keeps each number until it is answered. The board shows the same questions in their own lane and only reads the numbers.
- asonas may talk to a lead directly in its terminal. The lead runs `muse-task take`, and the parent can neither message nor close it until `muse-task release`. Leads record what they are doing with `muse-task report`.
- What asonas decides with a lead directly goes on the lead's item with `muse-task report --talk`, and the parent is told even while the lead is taken. `muse-task start` passes hooks to that Claude session only, through `--settings`; they notice text that neither `start` nor `say` sent and remind the lead once if it stops without a record. These records are history, not approvals.
- Discuss questions and approve operations directly in the parent terminal. The parent acknowledges the decision, says who will act next and reports completion separately. `yarukoto asks --count` counts the same numbered questions as `yarukoto asks`, including proposals the parent has put to asonas and excluding leads taken over by asonas.
- Existing `yarukoto talk quick` launchers open a searchable list. Enter focuses the registered parent pane within its Rex session. No text is sent and no other Claude session starts. `yarukoto talk result` keeps historical replies readable.
- Merging into or pushing to main, asking people for review, answering their comments, force pushes, deploys and other external writes require a direct instruction from asonas in the parent terminal. In the repositories that `bantou` splits into roles, the instruction to merge goes to the lander in its own tab instead, apart from the trial above. asonas normally merges pull requests personally; the parent merges one only when asonas names it and asks, and leads never do. Historical permits and inbox messages grant no authority. The parent can check the commit range with `yarukoto merge-preview` before asking and again before integrating.
- `yarukoto` and `muse-task` are called by these short names, from skills and from shells outside the plugin such as Muse over SSH. `mise run agents:update` writes both to `~/.local/bin`; they run the installed plugin. On a machine without that task, link the scripts from this clone, for example `ln -s ~/ghq/github.com/asonas/skills/skills/yarukoto/scripts/yarukoto ~/.local/bin/yarukoto`.
- `meet-notes-sync` saves Google Meet "Notes by Gemini" documents into the Vault from a weekday LaunchAgent, archives the mails it saved, and adds proposals for asonas's own follow-ups. Proposals start as `proposed` like any agent addition.
- `people-graph` writes one Vault note per coworker, team and recurring meeting from Calendar, Slack and esa on weekday mornings, linked so Obsidian's Graph View shows asonas's work relationships. It writes only facts and never touches text outside its generated block.
- `agent-light` shows on a blink(1) USB light when an agent in Rex waits for permission or an answer, when a lead or another agent finishes, and when the parent reads its inbox. It only reads: Rex reports the agent states, and `muse-task inbox` touches `inbox.read`. Try it with `agent-light demo`. See the [skill](skills/agent-light/SKILL.md) for colors and installation.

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
bash test/task_lead_roles_test.sh
mise exec -- ruby test/agent_light_test.rb
mise exec -- ruby test/vault_state_test.rb
mise exec -- ruby test/meet_notes_sync_test.rb
mise exec -- ruby test/yarukoto_test.rb
mise exec -- ruby test/yarukoto_board_test.rb
mise exec -- ruby test/yarukoto_board_question_test.rb
mise exec -- ruby test/yarukoto_watch_test.rb
mise exec -- ruby test/yarukoto_patrol_test.rb
mise exec -- ruby test/yarukoto_talk_test.rb
mise exec -- ruby test/yarukoto_merge_git_test.rb
mise exec -- ruby test/yarukoto_quick_picker_test.rb
```

Tests use synthetic fixtures and temporary directories, not the personal Vault. Validate skill metadata and inspect references before publishing, and check the manifests with `claude plugin validate .`.
