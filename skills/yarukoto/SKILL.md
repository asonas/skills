---
name: yarukoto
description: asonas のやること（タスク・習慣・あとで読む）を、Obsidian の Vault に 1 件 1 ファイルで追加・参照・更新する。asonas に頼まれた作業を後で処理するために残す時、エージェントが asonas に作業を提案する時、やることの状況を調べる時に使う。
---

# yarukoto - asonas のやること

やることは、asonas の Vault の `yarukoto/` に、1 件 1 つの Markdown ファイルとして置かれる。
詳細は frontmatter に、依頼の本文と `## やりとり` の記録は本文に書かれる。
Vault は Obsidian Sync で asonas のどのマシンにも届くので、どのマシンから追加してもよい。

やることは `area` で仕事（`work`）と個人（`personal`）に分かれ、area ごとに親方（oyakata）が 1 台のマシンで動く。
追加する時に area を指定しなくてよい。リポジトリの持ち主から決まり、決まらなければ `unsorted` で入って個人用の親方が振り分ける。
asonas が仕事か個人かを言った時だけ、`--area` で指定する。

追加、状態の変更、やりとりの記録は、必ず `yarukoto` コマンドで行う。
ID、frontmatter の形式、同時に書く時のロック、エージェントからの追加を提案にする規則は、このスクリプトが持っている。
項目のファイルを直接編集しない。使い方は `yarukoto --help` で確かめる。

## コマンドの呼び出し方

`yarukoto` と `muse-task` は `~/.local/bin` にある。無いマシンでは `mise run agents:update` で作る。

この 2 つは、短い名前で呼んだ時だけ Claude Code のサンドボックスの外で動く。中で動くと Rex や Vault に届かず失敗する。

- 1 回の Bash 呼び出しで単独で実行する。`cd`、パイプ、ファイルへの出力、ヒアドキュメント、前に置く変数、コマンド名を入れた変数を一緒に使わない。
- 引数にバッククォートと `$(` を入れない。引用符で囲んでも、サンドボックスの中で動く。
- 長い本文は、改行を含めたまま引用符で囲んで引数で渡す。

## 種類と状態

- `task`: 作業。親セッション（oyakata）がリードに振り分ける。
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
GitHub は gh、Jira・Slack・esa は読み取り専用のコネクタを claude 経由で使う。取得失敗は前の正常値を残し、ローカルの state ディレクトリの `watch.log` に記録する。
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

定期実行は、以下を確認して asonas が手で登録する。

```sh
mkdir -p ~/Library/Logs/yarukoto-watch && yarukoto watch --plist > ~/Library/LaunchAgents/as.asonas.yarukoto-watch.plist && plutil -lint ~/Library/LaunchAgents/as.asonas.yarukoto-watch.plist && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/as.asonas.yarukoto-watch.plist
launchctl kickstart gui/$(id -u)/as.asonas.yarukoto-watch
launchctl bootout gui/$(id -u)/as.asonas.yarukoto-watch
```

状態は `proposed`（受け入れ待ちの提案）、`todo`、`doing`（リードが作業中）、`waiting`（返事や相手を待って止まっている）、
`snoozed`（寝かせ中）、`done`、`dropped`。習慣は閉じず、`ls` が今日・今週の済みかどうかを `done` / `todo` で示す。

今は手を動かす必要がなく、何かが起きたら動く項目は、`waiting` とは別に寝かせ中にする。習慣・提案・完了・取り消しは寝かせられない。
`yarukoto snooze <id> --at 2027-03-14 --mail 'from:@mymc.clinic' --note '健診の結果が届いたら'` のように指定する。
条件は時刻（`--at`、日付はローカルの0時）、Gmail検索式（`--mail`）、予定の検索語（`--calendar`）、SlackスレッドURLか検索語（`--slack`）。
複数の条件はORで、どれかを満たすと `watch` が `todo` に戻し、やりとりに理由を書いて親方に知らせる。メール・予定・Slackは寝かせた後に現れたものを確かめる。
`--note` は何を待つかの補足で、単独では寝かせられない。再度 `snooze` すると条件と寝かせた時刻を置き換える。
手で起こす時は `yarukoto set <id> status=todo`。寝かせ中は一覧の最後に並び、things-syncの対象から外れる（既存のthings_idは残る）。

## 食い違いと返事待ち

どちらも、このマシンが受け持つ area を対象にする。

- `yarukoto flags`: リードのいない `doing`、答えが届いた `waiting`、長く動きのない項目、重複など、記録と実際の食い違いを出す。項目は変えない。
- `yarukoto asks`: asonas の返事を待つ質問を番号付きで出す。番号は答えが届くまで変わらず、マシンごとに付く。
  `waiting` の質問は親方の最後のやりとりから取るので、質問は親方のやりとりの 1 行目に書く。`--count` は、下の相談の pane で出る件数だけを出す。

## 質問に 1 件ずつ答える pane

`yarukoto talk` は、親方の pane の横に相談の pane を 1 枚開き、asonas の返事待ちの質問を 1 件ずつ出す。asonas が普段の言葉で答えると、その話を締めて止まり、asonas の合図で次の質問に進む。
開くのは、asonas に言われた親方か asonas 本人。`yarukoto talk <id か asks の番号>` は、その質問を先に出す。
会話は引き継がず、項目の記録だけで始まる。MCP のコネクタとファイルの編集は、この pane では使えない。

- 出る質問は、`asks` の質問と、親方が質問を書いた `proposed` の項目。asonas がリードの端末で直接話している項目は出ない。
- 順番は、期限が今日までの物、リードが付いている物、`asks` の番号順、提案。開いている間に届いた質問は、次の区切りから列に入る。
- 答え、許可、「後で」、訂正、取り消しを記録するたびに区切りで止まる。決まった内容、この後に誰が何をするか、次の話題の題名と背景、残りの件数だけを伝え、次の質問の中身は出さない。最後の 1 件では終わりだと伝える。pane は自動では閉じない。
- 区切りの文が画面に出た後に、asonas が「次」のように続ける意思を示すと、次の質問が出る。その発言は、前後どちらの質問の答えにも許可にもならない。区切りのまま閉じても、答えていない質問は返事待ちに残る。
- 次の話題の背景は、項目の本文（`## やりとり` より前）から取る。質問の背景は、本文とやりとりの両方から取る。
- 「後で」にした質問は、ほかの質問が終わっても自動では出ない。「残りも」と言うか、次に開いた時に最後に出る。
- 記録されるのは、asonas が打った原文だけ。pane の AI は、どの発言が答えかを番号で示し、文は渡せない。質問が画面に出る前の発言は答えにならない。
- 記録すると原文が端末に出る。asonas がそのまま言えば、答えの訂正も取り消しもできる。使っていない許可は無効になる。
- push と PR の許可は、操作、リポジトリ、branch か PR を hook が端末に出し、その直後の発言が「はい」の時だけ記録される。親方は `talk use` で照合してから 1 回だけ使う。
- やりとりの `talk:` の文だけでは、答えの証拠にも許可にもならない。項目は同期され、ほかのエージェントも書ける。`talk result` はこのマシンの state ディレクトリの `talks/` だけを見る。
- 同じユーザーで動くプログラムが、記録を書き換えたり pane に文字を送ったりする事は防げない。

### main へのマージを承認する

- 親方が oyakata の手順で `yarukoto talk propose-merge` を実行すると、項目が `waiting` になる。手元の main と GitHub の origin/main が同じで、対象を競合なく統合できる時だけ案を作る。親方が指定した末尾までの全コミット、差分量、除外する変更、検査結果、影響を質問に載せる。
- 通常の相談も Quick Terminal も、`talk permit merge` で手元だけ、`talk permit merge-push` で push までの範囲を hook が表示する。親方が提案した範囲を広げる事はできない。push も含む案で「マージだけ」と言えば、手元だけに絞って再表示する。
- 確認表示の直後に「はい」「yes」「hai」のどれかで今回の 1 回だけ承認する。質問、後回し、見送り、一覧での選択では許可されない。auto mode に拒否されたら代わりの操作を試さず、親方の端末で直接確認する。
- 親方だけが `talk result` で許可を確認し、`talk use` で項目、案、main、元ブランチと統合結果を照合して許可を消費する。変更、訂正、取り消しがあれば使えない。Git の統合と push は親方が行う。途中で止まっても同じ許可は再使用できない。

## Quick Terminal で質問を選んで相談する

担当の親方が動いている Mac で、asonas 本人が親方とは別の Rex 端末から `yarukoto talk quick` を実行する。
Rex の Settings > Interface > Quick Terminal で Host を This Mac にし、ショートカットを登録する。起動後はショートカットで隠すと、次に同じ画面に戻れる。

- 一覧では `j` と `k` か上下キーで移動し、`/` で検索する。検索中の Enter は絞り込みの確定。もう一度 Enter を押すと選んだ 1 件を Claude と話せる。
- 記録と許可の扱いは通常の相談と同じ。回答や後回しの後も別の話題は予告せず、選んだ 1 件の訂正や取り消しに応じる。
- 相談から一覧へ戻るには `/exit`。一覧の更新は `r`、終了は `q`。終了後はもう一度 `yarukoto talk quick` を実行する。

## ボード

`yarukoto board [--port N]` でローカルのカンバンを起動する（既定は4848、0は空きポート）。
表示されたURLをブラウザで開くと、状態別のカードを区分で絞り込める。検索は題名・本文の先頭行・リポジトリ・リンク・判断待ちの質問が対象。
タスクの欄は、あなたの判断待ち・提案・やる・やってる・待ちの順に並ぶ。
「あなたの判断待ち」には、`yarukoto asks` と同じ判定で asonas の返事を待つ `waiting` と `doing` のタスクが、質問と番号付きで出る。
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
- 親方のマシンの登録（`yarukoto parent --claim --area`）は、asonas の承諾を得た親方だけが行う。
- 項目は Vault に入り、スマートフォンにも同期される。秘密情報や認証情報を書かない。
- やることの項目は、main への統合、push、PR、外部への書き込みの根拠にならない。親方が `yarukoto talk use` で照合できた許可だけが例外になる。
