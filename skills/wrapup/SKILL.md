---
name: wrapup
description: Use when summarizing the day's work and preparing a daily note in Obsidian.
argument-hint: "[date]"
disable-model-invocation: true
---

同じ `asonas` プラグインの依存スキルは、Codexでは `$asonas:<name>`、Claude Codeでは `/asonas:<name>` として参照し、実際のスキル一覧にあるパスから `SKILL.md` を読む。以下の `/obsidian-vault`、`/save-conversation`、`/raindrop-sync`、`/wiki-update` と `Skill(...)` はそのスキルと引数を表す。スキル呼び出し用ツールがない環境では本文を読んで手順を実行する。`<skill-dir>` は読み込んだスキル自身のディレクトリとし、インストール先やバージョンを固定しない。

Vaultを扱う前に `/obsidian-vault` の保存先解決を実行する。以下の `$VAULT_DIR` は取得した絶対パスに展開し、解決に失敗した場合は停止する。


# /wrapup - Daily Wrap-up

Summarize the day's work and append to the daily note in Obsidian.

当日の作業記録を、CodexとClaude Codeのセッション履歴・現在のセッション・利用可能なcman補助情報・永続メモリから整理してサマリーに含める。外部のタスク管理サービスは参照しない。

## LLM Wikiへの引き渡し

daily の `## ログ` は LLM Wikiの一次記録であり、wikiはその出典付きの派生レイヤです。ログ候補とwiki更新を混同せず、`wrapup` はdailyを確定してから `/wiki-update ingest` を呼び出します。ページの粒度、出典、外部情報と自分の考察の分離は `wiki/LLM Wiki.md` と `/wiki-update` を正典とします。

ログ候補をまとめるときは、事実・実験・設計判断・未解決事項を区別します。独立して読める実験記録、設計判断、再利用可能な手順は、wikiへ直接長文で追記せず `notes/` のソースノート候補としてユーザーに提示します。未検証の推測は事実として扱わず、仮説または保留として残します。外部情報と自分の考察を同じ段落に混ぜません。

新規ページの作成や分割の後には本文を再確認し、深掘り候補があれば「〇〇についても別ノートとして切り出して調べられそうですが、書きますか？」と提案します。候補からノートを自動作成せず、ユーザーの承認後に切り出します。

notesの新規作成、既存ページの分割、MOCの作成は自動実行しません。dailyへの追記はユーザーの承認後に行い、その後でwiki-updateを実行します。

実験候補を記録・提案する場合は、実験コード、実行コマンド、触るデバイスやリソース、想定される影響を明示します。

ユーザーの許可を得るまで、ビルド・実行・デバイスへのアクセス・外部状態を変更する操作を実行しないでください。実験を実施した場合は、`<topic>-experiment.md` の独立した記録に切り出す提案を行います。

## Usage

```
/wrapup [date]
```

Examples:
```
/wrapup                  # Today's daily note
/wrapup yesterday        # Yesterday's daily note
/wrapup 2026-02-05       # Specific date
```

## Instructions

### Step 1: Determine Target Date

Parse the argument to determine which daily note to update:
- No argument → today's date
- `yesterday` → yesterday's date
- `YYYY-MM-DD` → specified date

セッションの現在日付（Asia/Tokyo）を使って対象日を確定する。

### Step 1b: 未取り込みの会話を回収する

`/save-conversation pending` の手順を実行する。初回は同スキルの対象確認・継続回収の承認を先に行い、未承認なら保存を保留する。これは原文の機械的な保存であり、Step 5の日報候補の承認とは別扱い。回収の失敗・保留は報告し、読める原本からwrapupを続ける。対象日以外の新しい会話も保存され得るが、日報に採用するのは対象日のやり取りだけとする。

### Step 2: Verify Daily Note Exists

Check if the target daily note exists:
```
Read: $VAULT_DIR/daily/YYYY-MM-DD.md
```

If it doesn't exist, ask the user whether to (a) create today's note and append, (b) append to yesterday's note instead, or (c) abort.

### Step 3: Gather Session History

メインスレッドの context だけでは当日の作業を取りこぼすため、CodexとClaude Codeのローカル履歴を主な横断ソースにする。cmanが使えないことは「作業なし」を意味しない。

#### Codex履歴

保存済みの `conversations/` を入口にし、成果の確認には元のJSONLを読む。会話Markdownはツール結果を省略しているため、それだけで実装・テストの成功を断定しない。次のファイルをReadまたは読み取り専用のシェルコマンドで確認する。

```
/Users/asonas/.codex/history.jsonl
/Users/asonas/.codex/sessions/
/Users/asonas/.codex/archived_sessions/
```

1. `conversations/` の各発言のJST時刻から、対象日のユーザー・assistantのやり取りとセッションIDを抽出する。未保存の範囲は `sessions/` と `archived_sessions/` のJSONLで補う。`history.jsonl` は補助索引とし、そこに載っていないことを理由に会話を除外しない。ファイルのディレクトリ名だけで日付を判定しない。
2. 対応するJSONLの `session_meta` で `payload.id`（なければ `payload.session_id`）、`payload.cwd`、`payload.parent_thread_id`、`payload.source`、`payload.thread_source` を確認する。日付を跨いだセッションは各発言の時刻を優先して対象日に含める。
3. 各セッションのユーザー向けメッセージ、ツール呼び出しの結果、アシスタントの最終応答を確認する。暗号化されたreasoningや内部メタデータだけを根拠にしない。
4. 次のセッションは集計から除外する:
   - `payload.source.subagent` があるセッション、または `payload.thread_source == "subagent"` のセッション
   - `/wrapup`、`/today`、`/commit` だけで終わった運用セッション（開始コマンドだけで後続の会話まで除外しない）
   - セットアップや初期化だけで、作業対象がないセッション
5. 同じ親スレッド・同じ作業ディレクトリ・同じ作業内容の重複rolloutは1件に統合する。内容が食い違う場合は、保守的に「未確認」とする。サブエージェントの成果を親セッションと別成果として二重計上しない。

成果の判定はセッション終了やタイトルだけで行わない。次のような直接の証拠がある場合だけ「完了」とし、それ以外は「着手」「進行中」「未確認」などの控えめな表現にする。

- 成功したコマンドとその結果
- 通過したテストや検証結果
- 実際のファイル差分、生成物、コミットなどの確認可能な成果

ユーザーの依頼文、計画、アシスタントの「実装した」という発言、ツール呼び出しだけでは完了扱いにしない。失敗や未解決事項がある場合は、後続の成功証拠で解消されたことを確認できない限り残す。取得できた履歴が一部だけの場合、「当日の全作業」ではなく「取得できた記録の範囲」と明示する。

wrapupはどのマシンでも実行される。`conversations/` には他のマシンの会話も同期されているが、元のJSONLはそのマシンにしかない。frontmatterの `host` が今のマシン（`yarukoto parent` が `this machine:` に示す名前）と違う会話（`host` が無ければ、`source` のパスがこのマシンに無い会話）は、話した内容と未解決の問いを日報候補にし、成果は「<host>での作業、未確認」と書く。そのマシンでwrapupを実行すれば確認できると添える。

#### Claude Code履歴

保存済みの `conversations/claude-*.md` を入口にし、成果の確認には元の `~/.claude/projects/<project>/<session-id>.jsonl` を読む。ツールの実行結果は `type: "user"` の記録にある `tool_result` ブロックで確認する。`<session-id>/subagents/` 配下と `isSidechain` の記録はサブエージェントとして集計から除く。除外、重複排除、完了判定はCodex履歴と同じ規則に従う。

#### cmanの補助利用

cmanのツールが利用可能なら、`conversations/` に保存されていないClaude Codeセッション（継続回収の開始日より前の会話など）を補う目的で1つのサブエージェントに調査させてもよい。cmanは補助情報源であり、利用不可・エラーの場合もCodex履歴の処理を止めない。cmanの結果も上記の除外・重複排除・完了判定を通す。

出力はプロジェクトごとにまとめ、時系列がわかる場合は時刻を添える。

```
## 今日のセッション横断サマリー
### <リポジトリ名 / プロジェクト名>
- HH:MM 内容 (完了 / 着手 / 未確認)
### <別のリポジトリ>
- ...
```

対象日の履歴が見つからない場合は「該当なし」とする。履歴ファイルを読めない場合は、その事実を明記し、読めたソースだけで作業する。履歴確認のためにビルド、テスト、デバイスアクセス、外部状態の変更を新たに実行しない。

実装成果のない会話も捨てない。話したこと、ユーザーが述べた考え、AIが提示した案、未解決の問いを区別して日報候補にする。単なる返答や沈黙を合意と見なさず、セッション間で考えが変わった場合は時系列で示す。自動的な心理分析や評価は加えない。

### Kikimimi の打ち合わせ記録

`interview-recorder`（Kikimimi）は、通話を録音し、書き起こし・要約をMarkdownへ書き出すアプリ。ユーザーが残したい記録を保存する `$VAULT_DIR/Kikimimi/` を、打ち合わせ・面接の記録の参照元とする。

- `rg --files "$VAULT_DIR/Kikimimi" -g '*.md'` で子ディレクトリも含めて列挙し、frontmatterを確認する。ディレクトリなし・該当なしなら続行する。読めない場合は取得できなかった旨を報告し、「打ち合わせなし」とは断定しない。
- 現行の書き出しには `type: interview-log`、`source: kikimimi`、`session`、`company`、任意の `title`、`date`、`started`、`exported` がある。対象日は `started` のオフセット付き日時をAsia/Tokyoへ変換して決め、なければ `date` を使う。`exported`・ファイル更新日・カレンダーの予定日では判断しない。旧形式や手書き記録は本文の明示された開催日を補助にし、日付不明・矛盾は保留して報告する。ファイル名だけで確定しない。
- 実在するノートへ `[[Kikimimi/<実際の拡張子なし相対パス>|<打ち合わせ名>]]` を張る。表示名は `company` と `title`、なければ本文の見出しを使う。時刻不明なら時刻を省略する。
- `session` が同じ記録は同一会議として扱い、なければノートの相対パスで重複を防ぐ。既存dailyのリンク・MTG項目も照合し、記録済みの会議には項目を増やさずリンクを補う。同一sessionの複数ノートは内容を確認して代表を選び、特定できなければ保留する。
- 掲載は会議名と記録へのリンクを基本とし、書き起こし全文をdailyへ転載しない。AI要約を本人の発言や確認済みの合意として扱わない。録音原本の探索、未保存セッションの自動エクスポート、Kikimimi内のノートの移動・改変は行わない。Kikimimiはユーザー指定の保存先として維持する。

Step 1の対象日（過去日指定も含む）の記録を確認し、Step 4のドラフトとStep 5の確認候補にリンク付きMTG項目を含める。既存会議項目へリンクだけを補う場合も候補に示す。Step 6では既存の承認手順に従って対象日の `## ログ` へ反映する。セッション履歴に言及がなくても、Kikimimiに保存された対象日の記録を取りこぼさない。

### Step 4: Gather Work Summary (main thread)

メインスレッドで以下のソースから「やったこと」のドラフトを組み立てる。

1. **From Step 3 (Codex / Claude Code session history) — 当日全体の主な網羅ソース**
   - `conversations/` と対応するセッションJSONLから、対象日の作業・会話候補を話題別に整理する（`history.jsonl` は補助）
   - セッションのタイトルやユーザー入力ではなく、ツール結果・差分・検証結果で成果を確認する
   - 対象ソースが一部欠けている場合は、網羅できたと断言せず、取得範囲を明示する

2. **From the current session context — 深さの補強**
   - 今 /wrapup を回しているこのセッション内の会話・作業を最も詳細に記憶している
   - 履歴に現在セッションが含まれる場合は重複を除き、session context の方で上書き・肉付けする
   - 変更・作成したファイルの一覧など、session context にしかない具体は積極的に補う

3. **From Step 3 (cman補助) — conversations/ にないClaude Code作業**
   - cmanが利用できた場合だけ補助情報源として使う
   - セッション履歴と重複する項目は履歴側の詳細を優先し、サブエージェントを別成果として数えない

4. **From Claude Code auto memory（永続メモリ）**
   - セッションを跨いで保持されるメモリファイルを参照する
   - auto memoryディレクトリのパスはシステムプロンプトに記載されている
   - 今日の日付や作業内容に関連するエントリ、今日更新されたメモリファイルがあれば含める

5. **情報の統合**
   - 骨格はCodexとClaude Codeの履歴（当日の対象セッション）。そこへ現在 session context、cman補助、auto memoryを重ねる
   - 優先順位（同じ作業に複数ソースが触れている場合の詳細さ）: 現在セッションコンテキスト > セッションJSONL > cman補助 > auto memory
   - 重複を除去し、プロジェクトごと or 時系列でグループ化する
   - 散文 1 段落 + 箇条書き の組み合わせで構わない（既存 daily note のフォーマットに合わせる）
   - セッションが多い日はログが長くなる。主要な作業を優先しつつ、Step 5 でユーザーに提示して取捨を委ねる

### Step 4b: 保存先の点検

対象日に新規作成されたMarkdownの保存先を点検する。先に `/obsidian-vault` の `references/save-destinations.md` を読み、固定保存先とユーザーが明示した保存先は再分類しない。

外部送信前の入力を生成する:

```bash
mise exec -- ruby <obsidian-vault-skill-dir>/scripts/review-locations.rb preview --vault "$VAULT_DIR" --date YYYY-MM-DD
```

previewは通信せず、対象ノート、本文抜粋、現在存在する候補、Jevへ送る質問、`approval_sha256`をJSONで示す。アクセスを制限した一時ファイルへ保存する。候補には現在地を維持する`keep_current`と、情報不足の`needs_review`を含む。廃止済み・存在しないディレクトリを候補に加えない。

送信範囲が承認済みなら、確認したpreviewのハッシュを指定して実行する。入力変更時はpreviewからやり直す。

```bash
envchain typesafe mise exec -- ruby <obsidian-vault-skill-dir>/scripts/review-locations.rb run --input <preview.json> --approve <approval_sha256>
```

1ノート1リクエストで、自動再試行しない。APIが利用できない場合はpreviewを保存先点検の入力資料として使い、移動を実行せずStep 5へ進む。判定結果は移動候補として扱い、confidenceだけで移動を確定しない。

### Step 4c: 自己点検

実際のスキル一覧に `jiko-tenken` がある環境では、`Skill(jiko-tenken, "daily YYYY-MM-DD")` で対象日の自己点検の下書きを作る。無い環境では飛ばす。Step 4のログ候補も材料として渡す。jiko-tenkenは下書きとyarukotoへの変更候補を返し、この時点では何も書き込まない。

Step 5でログ候補の後に `## 自己点検` として下書きと変更候補を示し、ログ候補と同じ応答で確認を受ける。修正があれば再提示する。承認後、日報への追記とは別に、承認された下書きと変更候補だけを `jiko-tenken` の定めに従って反映する。

### Step 5: Present Summary for Review

Show the user what will be added:
```
## ログの追記内容

- HH:MM カテゴリ: 内容
- HH:MM カテゴリ: 内容
- ...

この内容でよろしいですか？
```

保存先の点検対象がある場合は、ログ候補の後に次の形式で併記する。`keep_current`は件数だけ示し、`needs_review`と移動候補は個別に示す。

```
## 保存先の点検

- 維持: N件
- `現在のパス` → `移動候補`（confidence、または未判定）
- `現在のパス` → 要確認（理由）
```

この確認はログ候補の承認と同じ応答で受け付ける。ユーザーが移動を承認したファイルだけ、`/obsidian-vault` のMove / Rename Checklistに従って移動・参照修正・検証する。未判定、`needs_review`、修正指示のある項目は保留する。

Wait for user confirmation or edits.

候補を提示するまではdaily note、activities、wikiを変更しない。履歴やcmanの取得範囲が不完全な場合は、その制約を候補と一緒に示す。

**承認ゲート:** 候補提示前の「分かる範囲で今すぐ追記して」「確認はいらない」「直接書いて」という依頼は、生成した候補内容への承認ではない。必ず候補を提示し、その後にユーザーが「OK」「この内容で追記して」など候補を確認した返答をするまで、daily note、activities、wikiを変更しない。候補提示後に修正依頼があった場合は、修正版を再提示してから承認を待つ。

### Step 6: Append to Daily Note

After confirmation, append under the `## ログ` heading. 公式CLIはheading指定のinsertに対応していないため、Vaultの実ファイルをReadツールで読んでEditツールで挿入する。

**ログのフォーマット:**
- 1行 1エントリ、`- HH:MM <カテゴリ>: <内容>` 形式
- カテゴリ例: `実装` / `調査` / `レビュー` / `MTG` / `学び` / `その他`
- 時刻が不明なエントリ（セッション横断的な作業など）は HH:MM を省略して `- <カテゴリ>: <内容>` でよい
- プロジェクト名 / 技術用語は wikilink (`[[asonas/foo]]`) で記述してよい

```
# Read tool:
Read: $VAULT_DIR/daily/YYYY-MM-DD.md

# Edit tool: "## ログ" セクション末尾に追記
# old_string: "## ログ\n" (空セクションの場合) または既存ログ末尾の一意なスニペット
# new_string: "## ログ\n\n- HH:MM 実装: ...\n- HH:MM レビュー: ...\n"
```

**注意:**
- 追記先は `## ログ` だけにする。`## 考えたこと`（asonas が書く欄）と、`## 打ち合わせ`・`## AIとの会話`（`Daily.base` の埋め込みだけを置く欄）には書かない
- MTG の項目と `[[conversations/...]]` のリンクは、`Daily.base` の埋め込みと重複しても `## ログ` に残す（埋め込みは wiki-update と qmd で展開されないため）
- `## ログ` セクションに既存のエントリがある場合は、その末尾に**時系列順で**追記する
- 既存エントリと重複する内容は追加しない（同じ作業が複数の append 経路で記録されている場合がある）
- Obsidianはファイルシステムの変更を自動で検知するので、Edit後に特別な再読み込み操作は不要
- **daily note に `# YYYY-MM-DD` 等のh1ヘッディングを絶対に追加しないこと**。ファイル名がObsidian上のタイトルになるため重複する
- **`## やったこと` セクションは廃止した**。古い daily note にこのセクションが残っていても新規追記はしない

### Step 7: 一次テキストソース (Bluesky / Scrapbox) の取り込み

asonas が自分で書いたテキストソース (Bluesky 投稿、Scrapbox ページ) を取得し、`activities/YYYY-MM-DD.md` の各セクションに反映する。`/wiki-update` がこのファイルを後段でソースとして読むため、wiki 化前に実行する。

```bash
cd /Users/asonas/ghq/github.com/asonas/activities
mise exec -- bundle exec bin/activities-snapshot --source bluesky --source scrapbox --date YYYY-MM-DD || echo "Warning: snapshot failed, skipping"
```

`/wrapup` を一日の終わりに回す前提なので、当日分だけ再描画すれば足りる (前日分は朝の `/today` 3a でカバーされている)。

**なぜ `--source` で絞るか**: `github` / `browser` / `claude_code` の3ソースは `~/Library/LaunchAgents/asonas.activities.{github,browser,claude}.plist` の launchd ジョブが 15〜60 分間隔で常時バックグラウンド収集しており、当日分の activities ファイルは常に最新化されている。/wrapup から重複して走らせると同じ state ファイルを並行書き込みするリスクがあるため、launchd でカバーされていない `bluesky` と `scrapbox` だけを明示的に拾う。

`activities-snapshot` は collect + render を1コマンドで実行する薄いラッパで、各スキル (today / wrapup / tempest909-draft) から共通利用される。

### Step 8: Update Obsidian Wiki

daily note への追記が完了したら、`/wiki-update` スキルを `ingest <target-date>` モードで呼び出し、当日の daily note と activities ファイルから固有名詞・概念を抽出して `wiki/` 配下のページに統合する。ユーザへの確認は不要。

```
Skill(wiki-update, args: "ingest <YYYY-MM-DD>")
```

`<YYYY-MM-DD>` は Step 1 で確定した対象日。`today` 引数で wrapup を起動した場合は `ingest today` でもよい。

### Step 8b: qmd 再インデックス

wiki ingest のあとで、Alfred の qmd 検索（`ws`/`wsq`、`/Users/asonas/workspace/qmd-alfred/`）が最新の vault を引けるよう、qmd のインデックスを更新する。差分インデックスのため低コスト。失敗してもワークフロー全体は止めない（警告のみ）。collection `asonas` が未登録なら（`command -v qmd` も含め）スキップしてよい。

```bash
qmd update && qmd embed 2>&1 | tail -3 || echo "Warning: qmd reindex failed, skipping"
```

### Step 9: Confirm Completion

Report to the user:
```
daily/YYYY-MM-DD.md の「ログ」セクションに追記しました。
wiki/ を更新しました（更新 N ページ、新規 M ページ）。
```

## Output Format

Always respond in Japanese.

## Notes

- If the `## ログ` section doesn't exist (古いテンプレで作られた daily note の場合), create it at the end of the file before appending
- Keep each log entry concise (1 行 1 作業)
- Use the `- HH:MM <カテゴリ>: <内容>` format consistently
- 当日像の主な網羅は Codex と Claude Code のセッション履歴 (Step 3) が担う。cmanは conversations/ にないClaude Code作業を補う情報源であり、現在 session context は該当セッションの詳細を肉付けする役割
- セッション履歴やcmanから返却された情報を daily note に書き込む前に、明らかに事実と異なるもの・幻覚が紛れ込んでいないか軽く目視確認すること。成果を断定しすぎていないか（着手止まりを完了扱いにしていないか）、取得範囲を超えて「当日の全作業」と言っていないかを確認する
