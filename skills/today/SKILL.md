---
name: today
description: Use when starting the workday. Reviews the prior day's work, gathers personal activity context, and creates today's Obsidian daily note.
disable-model-invocation: true
---

同じ `asonas` プラグインの依存スキルは、Codexでは `$asonas:<name>`、Claude Codeでは `/asonas:<name>` として参照し、実際のスキル一覧にあるパスから `SKILL.md` を読む。以下の `/obsidian-vault`、`/save-conversation`、`/raindrop-sync`、`/wiki-update` と `Skill(...)` はそのスキルと引数を表す。スキル呼び出し用ツールがない環境では本文を読んで手順を実行する。`<skill-dir>` は読み込んだスキル自身のディレクトリとし、インストール先やバージョンを固定しない。

Vaultを扱う前に `/obsidian-vault` の保存先解決を実行する。以下の `$VAULT_DIR` は取得した絶対パスに展開し、解決に失敗した場合は停止する。


# /today - Daily Check-in Support

前日の作業を確認し、個人の活動ログを更新したうえで、Obsidianのdaily noteを作成する。仕事の計画や相談事項は日次ノートの入力に含めない。

## LLM Wikiへの引き渡し

`daily/` と `activities/` は LLM Wikiの一次ソース、`wiki/` は出典付きの派生レイヤです。`/today` は前日の一次ソースを `/wiki-update` に渡す入口であり、wiki本文を直接編集したり、実験・設計判断の経緯をwikiへ移したりしません。ページの粒度、出典、外部情報と考察の分離は `wiki/LLM Wiki.md` と `/wiki-update` を正典とします。

- `/wiki-update ingest yesterday` は通常どおり実行する。
- 分割候補・MOC候補は `lint` の報告として扱い、自動作成しない。
- 新規ページ作成や分割の後に本文を確認し、深掘り候補があれば「〇〇についても別ノートとして切り出して調べられそうですが、書きますか？」と提案する。
- wiki更新の結果に未整理の実験、設計判断、推測が含まれる場合は、候補または保留として報告する。
- 実験候補を報告する場合は、実験コード、実行コマンド、触るデバイスやリソース、想定される影響を示す。
- ユーザーの許可を得るまで、ビルド・実行・デバイスへのアクセス・外部状態を変更する操作を実行しない。

## Workflow

### Step 1: Determine Current Date

セッションの現在日付（Asia/Tokyo）を使って対象日を `YYYY-MM-DD` で確定する。

### Step 2: Get Prior-Day Summary

要約を始める前に `/save-conversation pending` の手順でCodexとClaude Codeの未取り込み会話を回収する。初回は同スキルの対象確認・継続回収の承認を先に行い、未承認なら保存を保留する。回収に失敗してもtoday全体は止めず、取得できた範囲を伝える。保存済みの `conversations/` から前日の発言時刻に該当するやり取りを読み、作業だけでなく相談・問い・未解決の話題も引き継ぎ候補にする。日付はファイル名ではなく各発言のJST時刻で判断する。会話原文の保存と、日報に採用する要約は分ける。frontmatterの `host` が今のマシン（`yarukoto parent` が `this machine:` に示す名前）と違う会話は元のJSONLが手元に無いため、成果を断定せず「<host>での作業、未確認」とする。

前日（または直近営業日）の引き継ぎ材料を subagent で組み立てる。Claude Codeでは `model: "sonnet"`、`subagent_type: "general-purpose"` を使い、Codexでは利用可能なsubagentを使う。subagentが利用できない環境ではメインスレッドで同じ調査を行う。調査結果は構造化された短いテキスト（200〜400字目安）にまとめる。

#### 2a. prior-day-summary subagent

「前日（または直近営業日）の引き継ぎ材料」を組み立てる subagent。

プロンプト要旨:
```
あなたは asonas の前営業日の作業内容を整理する任務を持つ。
以下を順に行い、最終的に Markdown のサマリーを返してほしい。

1. `mise exec -- ruby <skill-dir>/scripts/find-recent-daily-notes.rb YYYY-MM-DD` を実行し、対象日付のリストを取得する（引数はStep 1のJST日付）
   - 月曜実行時は金/土/日の3日分が返る可能性あり、全部処理する
   - 7日遡って何もなければ「対象日なし」と返す
2. 各日付について以下を実行:
   a. Read: $VAULT_DIR/daily/YYYY-MM-DD.md
   b. cman:cm-search が利用可能なら keyword="YYYY-MM-DD"、exclude_subagents=true で実行し、その日のClaude Codeセッション履歴を取得
      （exclude_subagents=true は必須。agent-* セッションを除外すると全文検索の対象が減り所要時間がほぼ半減する。かつ「昨日やったこと」の材料として subagent の内部ログは不要なので結果品質も上がる）
   c. メインスレッドで確認した conversations/ の対象日発言も材料に含める。cmanが使えない場合もCodex会話とdailyから続ける。assistantの提案をユーザーの意見や合意に読み替えない。成果の断定には元JSONLのツール結果など直接の証拠を確認する。
3. 抽出する情報:
   - Uncompleted tasks: `- [ ]` 行
   - 「明日」「tomorrow」「次回」を含む引き継ぎ項目
   - daily note の「やったこと」セクション + cm-search 結果を突き合わせた「昨日やったこと」のベース箇条書き
4. 出力フォーマット:

## 前日からの引き継ぎ
- 項目1
- 項目2

## 昨日やったこと（ベース）
- 作業A
- 作業B

## 対象日メタ
- target_date: YYYY-MM-DD
- heading_label: "昨日やったこと" | "先週金曜日にやったこと" | "MM/DD(曜)にやったこと"
  （対象日が前営業日なら "昨日"、月曜実行なら "先週金曜日"、それ以外なら "MM/DD(曜)"）

Wikiリンクは使わないこと（チームメイト向け情報のため）。
推測は禁止。ソースに無い情報を捏造しないこと。
```

結果をメモリに保持し、後段の Step 4 / Step 5 で利用する。

### Step 3: Update activity sources (main thread)

#### 3a: 一次テキストソース (Bluesky / Scrapbox) → activities ファイル

asonas が自分で書いたテキストソース (Bluesky 投稿、Scrapbox ページ) を取得し、`activities/YYYY-MM-DD.md` の各セクションに反映する。前日分の投稿・編集も当日朝に確定することがあるため、yesterday と today の両方を render する。

```bash
cd /Users/asonas/ghq/github.com/asonas/activities
mise exec -- bundle exec bin/activities-snapshot --source bluesky --source scrapbox --date yesterday --date today || echo "Warning: snapshot failed, skipping"
```

**なぜ `--source` で絞るか**: `github` / `browser` / `claude_code` の3ソースは `~/Library/LaunchAgents/asonas.activities.{github,browser,claude}.plist` の launchd ジョブが 15〜60 分間隔で常時バックグラウンド収集しており、当日分の activities ファイルは常に最新化されている。/today から重複して走らせると同じ state ファイルを並行書き込みするリスクがあるため、launchd でカバーされていない `bluesky` と `scrapbox` だけを明示的に拾う。

失敗時は警告のみで `/today` 全体は止めない。`activities-snapshot` は collect + render を1コマンドで実行する薄いラッパで、各スキル (today / wrapup / tempest909-draft) から共通利用される。

### Kikimimi の打ち合わせ記録

`interview-recorder`（Kikimimi）は、通話を録音し、書き起こし・要約をMarkdownへ書き出すアプリ。ユーザーが残したい記録を保存する `$VAULT_DIR/Kikimimi/` を、打ち合わせ・面接の記録の参照元とする。

- `rg --files "$VAULT_DIR/Kikimimi" -g '*.md'` で子ディレクトリも含めて列挙し、frontmatterを確認する。ディレクトリなし・該当なしなら続行する。読めない場合は取得できなかった旨を報告し、「打ち合わせなし」とは断定しない。
- 現行の書き出しには `type: interview-log`、`source: kikimimi`、`session`、`company`、任意の `title`、`date`、`started`、`exported` がある。対象日は `started` のオフセット付き日時をAsia/Tokyoへ変換して決め、なければ `date` を使う。`exported`・ファイル更新日・カレンダーの予定日では判断しない。旧形式や手書き記録は本文の明示された開催日を補助にし、日付不明・矛盾は保留して報告する。ファイル名だけで確定しない。
- 実在するノートへ `[[Kikimimi/<実際の拡張子なし相対パス>|<打ち合わせ名>]]` を張る。表示名は `company` と `title`、なければ本文の見出しを使う。時刻不明なら時刻を省略する。
- `session` が同じ記録は同一会議として扱い、なければノートの相対パスで重複を防ぐ。既存dailyのリンク・MTG項目も照合し、記録済みの会議には項目を増やさずリンクを補う。同一sessionの複数ノートは内容を確認して代表を選び、特定できなければ保留する。
- 掲載は会議名と記録へのリンクを基本とし、書き起こし全文をdailyへ転載しない。AI要約を本人の発言や確認済みの合意として扱わない。録音原本の探索、未保存セッションの自動エクスポート、Kikimimi内のノートの移動・改変は行わない。Kikimimiはユーザー指定の保存先として維持する。

前日（Step 2の対象日が複数なら日別）と今日を確認する。前日分はStep 4の対応する振り返り欄へリンク付きで含め、今日分は今日の `## ログ` に `- HH:MM MTG: [[Kikimimi/...|会議名]]` として掲載する。前日分を今日の実績に混ぜない。今日のdailyが既に存在しても全文を上書きせず、欠けている会議リンクだけを対応する欄へ補う。Step 2・Step 5の「Wikiリンクは使わない」はユーザーへの提示文に適用し、保存するdailyの会議リンクは保持する。後日の書き出しは、開催日を対象にしたwrapupで回収できる。

### Step 4: Create Today's Daily Note in Obsidian

**IMPORTANT: Always create today's daily note.**

今日のdaily noteを作成する。既に存在する場合は上書きしない。

まず Read ツールで存在確認する（`obsidian read` は GUI が閉じているとハングするため使わない）:

```
Read: $VAULT_DIR/daily/YYYY-MM-DD.md
```

存在しなければ作成する。Write ツールで `$VAULT_DIR/daily/YYYY-MM-DD.md` に直接書き出す（Obsidian はファイルシステムの変更を自動検知する）。`obsidian create` を使う場合は **`vault=asonas` を必ず指定**する。

todayはどのマシンでも実行され、daily noteはObsidian Syncで共有される。Step 2〜3の間に他のマシンのdaily noteが同期されて届くことがあるため、書き出す直前にもう一度存在を確認する。今日のdaily noteが届いていれば作成せず、下のフォーマットのうち欠けている見出しの区画だけをフォーマットの順序に合う位置へ足し（`## ログ` より後ろには足さない）、既存の内容は書き換えない。この補完は今日のdaily noteだけに適用する。同期の前に2台で作成した場合は、Syncが先に届いた版を残し、手元の版は消える。その場合はObsidianのファイルの復元で取り戻せると伝える。

Daily note format:
**IMPORTANT: `# YYYY-MM-DD` のようなh1ヘッディングは絶対に含めないこと。** Obsidianではファイル名がタイトルになるため重複する。ノートは最初のセクション見出しから始める。

「## 前日からの引き継ぎ」と「## 昨日やったこと（or 先週金曜日にやったこと 等）」は **Step 2a (prior-day-summary subagent)** の出力を使う。見出しのラベルは subagent 返却の `heading_label` に従う。

```markdown
## 考えたこと


## 打ち合わせ

![[Daily.base#打ち合わせ]]

## AIとの会話

![[Daily.base#会話]]

---

## 前日からの引き継ぎ

- [Step 2a の「前日からの引き継ぎ」結果]

---

## 昨日やったこと（または対応するラベル）

- [Step 2a の「昨日やったこと（ベース）」結果]

---

## ログ

```

**重要:**
- `## やったこと` セクションは廃止した。日中〜夜の作業ログは `## ログ` に集約される（`/wrapup` および各種 append 系スキルが書き込む）
- `## 昨日やったこと` は、必要に応じて記録を確認・修正するためのブロック。前後の `---` 区切りは記録部分を視覚的に示すためのもの
- daily note は「asonas が考えたこと」「AIとのやりとり」「議事録へのリンク」の集まりにする。`## 考えたこと` は asonas が自分で書く欄で、today・wrapup などのスキルは見出しを作るだけで本文を書かない
- `## 打ち合わせ` と `## AIとの会話` は、Vault 直下の `Daily.base` の埋め込みだけを置く欄。Kikimimi・Meet議事録（`type: meet-notes`）と `conversations/` の会話のうち、開始日時が daily のファイル名と同じ日のものを一覧表示する。スキルはこの2つの欄に項目を書き足さない
- 埋め込みは Read ツール、wiki-update、qmd では展開されない。そのため `## ログ` の `- HH:MM MTG: [[Kikimimi/...]]` の項目と `[[conversations/...]]` のリンクは、埋め込みと重複しても省かない
- 既存の見出し（`## 前日からの引き継ぎ`、`## 昨日やったこと`、`## ログ`）は名前とレベルを変えない。他の daily からの `[[daily/...#前日からの引き継ぎ]]` のリンクと、追記処理の `## ログ` の検出がこれに依存する。`## ログ` は最後の h2 見出しのままにする
- `---` の前後には空行を置く。直前の行に空行がないと、その行が見出しとして解釈される
- 過去の daily note を新しいフォーマットに書き換えない

### Step 5: Review Prior-Day Summary

daily noteの作成後、前日のサマリーをユーザーに提示する。必要なら修正を受け取り、daily noteに反映する。Wikiリンクは使わず、箇条書きで書く。

#### 5a. 昨日やったこと（実績の確認）

Step 2a で生成済みのベース箇条書きをユーザーに提示し、追加・修正がないか確認する。ユーザーの修正をマージして「## 昨日やったこと」セクション（または heading_label 通りの見出し）に書き込む。

### Step 6: Present Summary

Present to the user:

```
## おはようございます - YYYY年MM月DD日

### 前日からの引き継ぎ
[Step 2a の uncompleted tasks 一覧]

---
Obsidianのdaily noteを作成しました: daily/YYYY-MM-DD.md
```

### Step 7: Sync Raindrop Bookmarks and Update Obsidian Wiki

Daily note の生成・サマリー表示が完了したら、Raw Sources を最新化したうえで wiki を再ingestする。順番が重要（bookmarks が先、wiki ingest が後）:

```
Skill(raindrop-sync)
Skill(wiki-update, args: "ingest yesterday")
```

ユーザへの確認は不要で、黙々と実行して結果を 1〜2 行で報告する。前日の daily note が存在しない場合は wiki-update をスキップする（raindrop-sync は実行してよい）。

### Step 7b: Weekly Wiki Lint Gate（週次 lint の自動化）

wiki ingest が終わったら、**前回 lint から 7 日以上経過していれば** `/wiki-update lint` も走らせる。これは「週次の自動 lint をスリープに影響されない形で実現する」ための仕組み。`/today` は本人が起きて作業を始める時にしか走らないため、launchd/cron のようにスリープ中に取りこぼすことがない。

前回 lint 日の判定は `wiki/log.md`（とローテーション済みの `wiki/log-*.md`）の lint エントリ見出しから取る:

```bash
# find ベースで列挙する（zsh では未マッチの log-*.md グロブがコマンドごと失敗するため、
# シェル展開ではなく find に glob を渡す）
last_lint=$(find "$VAULT_DIR/wiki" -maxdepth 1 \
  \( -name 'log.md' -o -name 'log-*.md' \) 2>/dev/null \
  | xargs grep -hoE '^## [0-9]{4}-[0-9]{2}-[0-9]{2}[^#]*lint' 2>/dev/null \
  | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | sort -r | head -1)
echo "last_lint=${last_lint:-none}"
```

判定ルール:

- `last_lint` が空（lint 履歴なし）→ **lint を実行する**
- Step 1 で取得した今日の日付と `last_lint` の差が **7 日以上** → **lint を実行する**
- それ未満 → スキップする（その旨を 1 行報告に含める。例: 「Wiki lint: 前回 6/05、7日未満のためスキップ」）

実行する場合:

```
Skill(wiki-update, args: "lint")
```

lint は検出結果を `wiki/log.md` に記録するのみで自動修正はしない（human-in-the-loop を維持）。Step 6 のサマリーに lint を走らせた事実と検出件数の概要を 1〜2 行で添える。lint が clean なら「Wiki lint: clean」とだけ報告する。ユーザへの確認は不要。

### Step 7c: qmd 再インデックス

Wiki の処理が終わったら、Alfred の qmd 検索（`ws`/`wsq`、`/Users/asonas/workspace/qmd-alfred/`）が最新の vault を引けるよう、qmd のインデックスを更新する。`command -v qmd` が無い／collection `asonas` 未登録ならスキップしてよい。

**実行環境のバックグラウンド機能を使う。** qmd の結果を後段は必要としない。Claude CodeではBashの `run_in_background`、Codexでは利用可能な永続バックグラウンドジョブ機能を使う。完了まで保持できるジョブ機能がなければ同期で実行し、結果を確認する。失敗してもワークフロー全体は止めない。

```bash
# 永続バックグラウンドジョブ機能が使える場合は、その機能で起動する
qmd update && qmd embed
```

バックグラウンドジョブとして起動できた場合は「qmd 再インデックスをバックグラウンドで開始」と報告し、完了は待たない。同期実行の場合は成功・失敗を報告する。

## Output Format

Always respond in Japanese. Present information in a clear, organized format that helps the user start their day efficiently.

## Notes

- If yesterday's daily note doesn't exist, skip that section
- **Daily noteの作成は必須** - 必ずObsidianに書き出すこと
- 前日の記録と個人の活動ログから得た情報を daily note に書き込む前に、明らかに事実と異なるもの・幻覚が紛れ込んでいないか軽く目視確認すること
- subagent から返却された情報を daily note に書き込む前に、明らかに事実と異なるもの・幻覚が紛れ込んでいないか軽く目視確認すること
