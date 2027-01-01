---
name: yarukoto
description: asonas のやること（タスク・習慣・あとで読む）を、Obsidian の Vault に 1 件 1 ファイルで追加・参照・更新する。asonas に頼まれた作業を後で処理するために残す時、エージェントが asonas に作業を提案する時、やることの状況を調べる時に使う。
---

# yarukoto - asonas のやること

やることは、asonas の Vault の `yarukoto/` に、1 件 1 つの Markdown ファイルとして置かれる。
詳細は frontmatter に、依頼の本文と `## やりとり` の記録は本文に書かれる。
Vault は Obsidian Sync で asonas のどのマシンにも届くので、どのマシンから追加してもよい。

やることは `area` で仕事（`work`）と個人（`personal`）に分かれ、area ごとに親方（`oyakata` か `bantou` のスキルを実行した親セッション）が 1 台のマシンで動く。
個人の親方を、ほかのマシンの親方が手伝う事もある。手伝いのマシンは、項目の `machine` に自分の名前があるタスクだけを進める。`machine` は、いまその項目を持つマシンで、親方か asonas だけが変える。
追加する時に area を指定しなくてよい。リポジトリの持ち主から決まり、決まらなければ `unsorted` で入って個人用の親方が振り分ける。
asonas が仕事か個人かを言った時だけ、`--area` で指定する。

追加、状態の変更、やりとりの記録は、必ず `yarukoto` コマンドで行う。
`yarukoto note --lead <リード>` は、そのリードが担当する開いた項目のやりとりに書く。リードは `muse-task report --talk` を通して使う。
ID、frontmatter の形式、同時に書く時のロック、エージェントからの追加を提案にする規則は、このスクリプトが持っている。
項目のファイルを直接編集しない。使い方は `yarukoto --help` で確かめる。

## コマンドの呼び出し方

`yarukoto` と `muse-task` は `~/.local/bin` にある。無いマシンでは `mise run agents:update` で作る。

この 2 つは、短い名前で呼んだ時だけ Claude Code のサンドボックスの外で動く。中で動くと Rex や Vault に届かず失敗する。

- 1 回の Bash 呼び出しで単独で実行する。`cd`、パイプ、ファイルへの出力、ヒアドキュメント、前に置く変数、コマンド名を入れた変数を一緒に使わない。
- 引数にバッククォートと `$(` を入れない。引用符で囲んでも、サンドボックスの中で動く。
- 長い本文は、改行を含めたまま引用符で囲んで引数で渡す。

## 種類と状態

- `task`: 作業。親方がリードに振り分ける。
- `habit`: asonas の習慣。`cycle` が `daily` か `weekly` で、`yarukoto done` でその日・その週が済みになる。
- `read-later`: asonas が後で読むもの。`url` を持つ。

`owner: asonas` は asonas 本人がやる作業の印。親方はリードに振り分けず、代わりにやらない。
asonas に頼まれた作業が asonas 本人のものなら、追加時に `--owner asonas` を付ける。
既存の項目は `yarukoto set <id> owner=asonas` で付け、`owner=` で外す。

`yarukoto things-sync [--dry-run] [--area A]` は、このマシンが受け持つ area の `owner: asonas` の task を Things 3 と同期する。
受け入れ済みの開いた項目を作り、題名・期日は yarukoto から、完了・取り消しは双方から反映する。proposed・snoozed・unsorted は対象外。Things for Mac 3.26 以降が必要で、付属の MCP サーバーでまとめて読み書きする。使えない時は何も書かずに飛ばし、直し方を 1 行出して終了コード 1 を返す。
Things の項目を消しても yarukoto は変わらず、警告だけを出す。`things_id` が対応を持つ。書き込みの結果が分からない時は警告と終了コード 1 を返し、その場ではやり直さず次の回で確かめる。
Things のエリア名は仕事・個人が既定で、`yarukoto-config.md` の `things_areas` で変更できる。

`watch` は、項目が待っている GitHub Issue・PR、Jira、Slack スレッド、esa の記事の URL を持つ YAML リスト。`url` とは別に指定する。
`yarukoto add --watch URL --watch URL <title>` で追加し、`yarukoto set <id> watch=u1,u2` で置き換え、`watch=` で外す。
`yarukoto watch --add <id> <url>...` は http(s) URL を重複なく追記する。
`yarukoto watch [--dry-run] [--area A] [--anytime]` は、このマシンが受け持つ area の done・dropped 以外（proposed を含む）を平日9:00〜20:00に見回る。
URLの見回りは初回は記録だけを残し、次回以降に変化があれば `## やりとり` に `watch` の名で追記して親方に知らせる。URLの変化では項目の状態は変えない。
GitHub は gh、Jira・Slack・esa は読み取り専用のコネクタを claude 経由で使う。Jira・Slack・esa の取得を確かめられなかった URL だけを、30秒おいて最初の回を含めて3回まで取得し直す。取得失敗は前の正常値を残し、ローカルの state ディレクトリの `watch.log` に記録する。
asonas 本人かエージェントが `yarukoto watch --subscribe URL... [--area A] [--from SOURCE]` で項目に属さない購読を追加する。area は work か personal で、省略できるのはこのマシンの受け持ちが1つの時だけ。
`yarukoto watch --unsubscribe URL...` で記録を残して解除し、`yarukoto watch --subscriptions [--json]` で一覧を見る。
購読は `<store_dir>/yarukoto-subscriptions.md` の frontmatter に保存し、受け持つ area の変化を同じファイルの `## やりとり` に記録して親方へ知らせる。項目と同じ URL は一度だけ取得する。
intake は asonas 宛ての新しい依頼を探して提案にし、購読は決めた URL の変化を項目を作らずに知らせる。
`--dry-run` は予定の note を表示し、項目・watch.json の更新や親方への通知をしない。`--anytime` は時間制限を外す。

`yarukoto intake [--dry-run]` は、Jira・Slack・esa から asonas への新しい依頼を探して提案にする。`watch` の見回りでも 1 時間に 1 回動く。

- 対象は、Jira で新しく割り当てられたチケット、Slack の本人宛てメンションと DM、esa で本人宛てに書かれた記事とコメントのうち、作業・返事・判断を求めるもの。
- 同じチケット・スレッド・記事か、同じ作業の開いた項目があれば、新しく作らずそのやりとりに書き、URL を `watch` に加える。
- 新しい項目は送り主が `watch` の `proposed` で、URL は `watch` に入る。1 つのサービスにつき 1 回 5 件までで、残りは次の回に入る。
- `yarukoto-config.md` の `intake` に書いたサービスだけを読む。esa は本人のスクリーンネームとチームが要る。

  ```yaml
  intake:
    work:
      jira: true
      slack: true
      esa:
        name: <esa のスクリーンネーム>
        teams: [<チーム>]
  ```
- 失敗すると、親方に `[yarukoto] intake <サービス> failed` が 1 度届く。確かめるには `yarukoto intake --dry-run` を実行し、`watch.log` を読む。

### 定期実行

親方の端末で `/asonas:oyakata` か `/asonas:bantou` を一度実行しておく。`yarukoto patrol` は毎時 0 分と 30 分、この Mac の担当に新着、未分類、回答、止まったリード、習慣の時刻、Things の同期予定などがあるかを調べる。
通知は `muse-task tell --once` で親方の受信箱へまとめて 1 行。前回から増えた対応がなければ何も送らない。本人の返事待ちや `taken` のリードで繰り返し呼び出さない。
Things は `--dry-run` で確認し、同期や判断は親方の担当。習慣の本文の「20時」「20時30分」「20:30」などを目安にし、詳しい条件は親方が読む。

登録前に `yarukoto patrol --dry-run` で対象を確認できる。担当と理由ごとの件数だけを出し、通知も前回記録の更新もしない。登録する時は、このコマンドを使える版の `yarukoto` が `~/.local/bin` にあることを確認する。

```sh
yarukoto patrol --plist > ~/Library/LaunchAgents/as.asonas.oyakata-patrol.plist
plutil -lint ~/Library/LaunchAgents/as.asonas.oyakata-patrol.plist && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/as.asonas.oyakata-patrol.plist
launchctl print gui/$(id -u)/as.asonas.oyakata-patrol
```

最後の `launchctl print` はサンドボックスの外で実行する。中では登録済みでも失敗する。

登録したら `/loop` での巡回は止め、親方の Claude と受信待ちは残す。親方が不在なら通知が残る。同じ受信箱が 30 分以上未読なら macOS に 1 度知らせる。親方の端末で同じスキルを呼び直すと再開できる。エラーは `~/Library/Logs/oyakata-patrol.log`、前回の記録は `~/.local/state/yarukoto/patrol.json` に残る。一時停止は `launchctl bootout gui/$(id -u)/as.asonas.oyakata-patrol`。

外部サービスの見回りは別の `watch` で定期実行する。登録、手動起動、停止には次のコマンドを使う。

```sh
mkdir -p ~/Library/Logs/yarukoto-watch && yarukoto watch --plist > ~/Library/LaunchAgents/as.asonas.yarukoto-watch.plist && plutil -lint ~/Library/LaunchAgents/as.asonas.yarukoto-watch.plist && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/as.asonas.yarukoto-watch.plist
launchctl kickstart gui/$(id -u)/as.asonas.yarukoto-watch
launchctl bootout gui/$(id -u)/as.asonas.yarukoto-watch
```

状態は `proposed`（受け入れ待ちの提案）、`todo`、`doing`（リードが作業中）、`waiting`（返事や相手を待って止まっている）、
`snoozed`（寝かせ中）、`done`、`dropped`。習慣は閉じず、`ls` が今日・今週の済みかどうかを `done` / `todo` で示す。

`priority` は、同じリポジトリの開いた項目の順番を表す。`now` は 1 件、`next` は 2 件までで、`yarukoto set <id> priority=now` で付け、`priority=` で外す。`ls` では `now`、`next`、その他の順に並ぶ。
付けられるのは asonas と親方だけ。誰が付けたかは `priority_by` に残り、asonas が付けた順番は、asonas の答えを記録する時に `priority_by=asonas` を添えないと変わらない。

今は手を動かす必要がなく、何かが起きたら動く項目は、`waiting` とは別に寝かせ中にする。習慣・提案・完了・取り消しは寝かせられない。
`yarukoto snooze <id> --at 2027-03-14 --mail 'from:@mymc.clinic' --note '健診の結果が届いたら'` のように指定する。
条件は時刻（`--at`、日付はローカルの0時）、Gmail検索式（`--mail`）、予定の検索語（`--calendar`）、SlackスレッドURLか検索語（`--slack`）。
複数の条件はORで、どれかを満たすと `watch` が `todo` に戻し、やりとりに理由を書いて親方に知らせる。メール・予定・Slackは寝かせた後に現れたものを確かめる。
検索の成功を確かめられなかった項目だけを、30秒おいて最初の回を含めて3回まで確かめ直す。それでも確かめられなければ、寝かせたまま `watch.log` に残す。
`--note` は何を待つかの補足で、単独では寝かせられない。再度 `snooze` すると条件と寝かせた時刻を置き換える。
手で起こす時は `yarukoto set <id> status=todo`。寝かせ中は一覧の最後に並び、things-syncの対象から外れる（既存のthings_idは残る）。

## 食い違いと返事待ち

どちらも、このマシンの親方が進める項目を対象にする。

- `yarukoto flags`: リードのいない `doing`、答えが届いた `waiting`、長く動きのない項目、重複など、記録と実際の食い違いを出す。項目は変えない。
- `yarukoto asks`: asonas の返事を待つ質問を番号付きで出す。番号は答えが届くまで変わらず、マシンごとに付く。
  質問は親方のやりとりの 1 行目に書く。`waiting`、リードの `asonas:` 宛ての質問、親方が質問を書いた `proposed` が番号の対象になる。本人がリードで直接対応中の項目は除く。
- `yarukoto asks --count` は同じ番号付き一覧の件数だけを出す。0 件なら何も出さない。末尾の `proposals` は未採用の全提案数なので、返事待ちの数には足さない。

## 親方に直接答える

質問の相談、回答、訂正、作業の承認は親方の端末で行う。親方は答えを受け取ったら、決まったことと次の担当を伝えて区切る。残りの作業を引き取った時点で asonas は元の作業に戻れる。

- 一覧を見たい時は親方に頼むか、`yarukoto asks` を使う。「2 は A で」のように親方に直接答えられる。
- 以前の `yarukoto talk` は質問を表示するだけ。`yarukoto talk quick` を使っていた場合は、検索できる一覧が残る。`/` で検索し、Enter で絞り込む。項目で Enter を押すと親方の Rex セッション内で親方のペインにフォーカスする。質問の選択は何も送信しない。Quick Terminal はショートカットで隠せる。一覧の更新は `r`、終了は `q`。
- `yarukoto talk result <id>` は旧版の回答をこの Mac の記録から読み出す。親方が読むと受け取り済みになる。以前の許可は使えない。
- `yarukoto merge-preview` は親方か、番頭（`bantou`）が起動した Lander が、マージ対象と統合結果を調べるために使う。項目の状態を変えず、マージも push も行わない。影響や除外範囲をその端末で確認して、その場で承認する。

## ボード

`yarukoto board [--port N]` でローカルのカンバンを起動する（既定は4848、0は空きポート）。
表示されたURLをブラウザで開くと、状態別のカードを区分で絞り込める。検索は題名・本文の先頭行・リポジトリ・リンク・判断待ちの質問が対象。
タスクの欄は、あなたの判断待ち・提案・やる・やってる・待ちの順に並ぶ。
「あなたの判断待ち」には、asonas の返事を待つ `waiting` と `doing` のタスクが、質問と番号付きで出る。
番号はボードでは付けない。`yarukoto asks` がまだ番号を付けていない項目と、別のマシンが受け持つ area の項目は、番号なしで出る。
質問を開くと2行目以降も出る。`背景:` のような見出しと `A:` `(A)` の印で質問の文を分ける。
`推奨: A。` と書くと、その選択肢に「推奨」の印が付く。
リードの質問を読めない項目（一覧の失敗、別のマシンのリード）は「やってる」に残り、確認できないことがカードに出る。
上部の「追加」か各欄の「＋」で項目を追加する。カードから状態を変更し、習慣はその日・その週の完了を記録できる。
タスクのカードは別の状態の欄へドラッグアンドドロップしても状態を変更できる（完了・取り消しの欄は表示中のみ）。
「あなたの判断待ち」にはドラッグで入れられない。`waiting` にした項目は、最後のやりとりが asonas か Muse の返事でなければ「あなたの判断待ち」に出る。
完了や状態変更の送信中も別のカードを開いて編集できる。保存は操作した順に進み、送信中にタブを閉じるときはブラウザが確認を求める。
題名か鉛筆を押すと、題名・本文・区分・期日・URL、タスクと「あとで読む」の状態、習慣の繰り返しを編集できる。
「保存」を押すと、Vault の `yarukoto/<id>.md` を更新する。`## やりとり` 以降の記録は残る。編集中に別の端末などで内容が変わっていた場合は上書きを止める。
編集画面の「Claude と相談」では、その項目について Claude（`claude -p`、既定は sonnet、`YARUKOTO_CHAT_MODEL` で変更）と会話できる。
Claude は Vault と Slack・esa・Drive を読むだけで、項目には書き込まない。題名や本文の案は「編集画面に反映」で入力欄に入り、保存して初めて項目が変わる。
返事は「やりとりに残す」で `## やりとり` に記録できる。会話は項目ごとに続き、記録は Vault の外の state ディレクトリの `chat/<id>/` に残る。
一覧は変更後・ウィンドウへの復帰時・30秒ごとにファイルから読み直す。終了は Ctrl-C。
このとき HTML・CSS・JS の内容が変わっていれば、開いたタブも自動で再読み込みする。編集中は保存やキャンセルで画面を閉じるまで待ち、検索語・区分・完了表示・スクロール位置を引き継ぐ。
エージェント内から起動した場合も、追加は `agent` の提案となり、提案の受け入れ制限が適用される。

launchd に登録するとログイン時に起動して稼働を維持するが、ポートが使用中の場合は終了コード0で終了し、kickstart するまで停止したままになる。
launchd から起動した場合はエージェントの環境変数がないため、追加項目の `from` は `asonas` になる。

```sh
mkdir -p ~/Library/Logs/yarukoto-board && yarukoto board --plist > ~/Library/LaunchAgents/as.asonas.yarukoto-board.plist && plutil -lint ~/Library/LaunchAgents/as.asonas.yarukoto-board.plist && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/as.asonas.yarukoto-board.plist
launchctl kickstart gui/$(id -u)/as.asonas.yarukoto-board
launchctl bootout gui/$(id -u)/as.asonas.yarukoto-board
```

手元のチェックアウトで Ruby の変更時だけサーバーを再起動する場合は、次の設定を `~/.config/mise/config.local.toml` に追加する。
上の LaunchAgent と併用しない。切り替えるときは旧サービスを bootout し、旧 plist を `~/Library/LaunchAgents` の外へ退避する。
Ruby と watchexec が mise から使えることを確認し、`working_directory` を手元のパスに合わせる。

```toml
[bootstrap.services.yarukoto-board]
scope = "user"
command = "~/.local/bin/mise exec -- watchexec --restart --exit-on-error --debounce 2s --no-discover-ignore --project-origin . --watch . --exts rb --fs-events create,remove,rename,modify --shell=none -- ./yarukoto board"
working_directory = "~/ghq/github.com/asonas/skills/skills/yarukoto/scripts"
requires_tools = true
environment = { LANG = "ja_JP.UTF-8", RUBYOPT = "-EUTF-8" }
```

`mise bootstrap services apply --dry-run` で対象を確認してから `mise bootstrap services apply` を実行する。
`mise bootstrap services status` で稼働を確認できる。Git の pull は自動実行しない。

## エージェントとして使う時

- エージェントが追加した項目は、スクリプトが送り主を `agent`、状態を `proposed` にする。
  受け入れるかは、親方が価値と判断の要る度合いから決めるか、asonas に聞いて決める。提案した本人は受け入れない。
- 提案するのは、いま任されている作業の範囲の外にあり、要否を決めてから着手したほうがよいことに限る。
  題名は一目で判断できる一文にし、対象のリポジトリを `--repo` に書く。`--body` には、親方が受け入れを決められるように、
  理由（asonas にとって何が良くなるか）、完了の条件、やり方に選択肢があればその候補、
  外への書き込みや依存関係・CI・認証に触れるかを書く。
- 追加する前に、同じ内容の項目が既にないかを確かめる。会議メモからは meet-notes-sync が自動で提案するので、
  asonas に頼まれて会議や会話から拾う時も、同じ出典や同じ作業の項目が `proposed` で先に入っていることがある。
  既にある項目には追加せず、`yarukoto note` で、足したい情報と asonas の判断をやりとりに書く。他の項目の状態や題名は変えない。
  番頭が起動した役のセッションでは、使えるコマンドも、読む物と `add`・`note`・`merge-preview` に限られる。
- 親方のマシンと手伝いのマシンの登録（`yarukoto parent --claim --area`）は、asonas の承諾を得た親方だけが行う。
- 項目は Vault に入り、スマートフォンにも同期される。秘密情報や認証情報を書かない。
- やることの項目は、main への統合、PR のマージ、外部への書き込みの根拠にならない。親方か、番頭が起動した Lander が、自分の端末で本人から直接受けた指示の範囲に限る。例外は、受け入れた作業のためにリードが行う、作業 branch の push と draft の PR の仕上げだけで、リードが draft を外すのは asonas の OK の後になる。
