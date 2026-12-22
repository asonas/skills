---
name: disk-scout
description: ディスクの空き容量を調べて、安全に回収できるキャッシュ類のクリーンアップコマンドを提案する。ユーザーが「ディスクの容量をあけたい」「空き容量が足りない」「ストレージが不足している」「何を消せばいい」「disk full」などディスク逼迫・容量確保を話題にしたとき、または /disk-scout として明示的に呼ばれたときに使う。削除は自動実行せず、コマンドの提示にとどめる。
---

# /disk-scout - ディスク調査とクリーンアップ提案

Mole（`mo`、Homebrew の formula は `mole`）でディスクの使用状況を調べ、何を消せば容量が空くかを提案する。削除はユーザーが対象を指定して指示した後にだけ行う。

## 調べる

- 全体の空き: `df -h /System/Volumes/Data`
- 大きい場所: `mo analyze --json <path>...`。ホーム、`~/Library`、`~/Library/Application Support` のように、大きい場所を順に掘り下げる
- `mo` が消せるもの: `mo clean --dry-run`。`--dry-run` を付けない `mo clean` は実際に削除する。引数なしの `mo` と、`--json` を付けない `mo analyze` は対話画面を開く
- 過去の削除量: `mo history`。容量が増えるペースの手がかりになる

`mo clean` の候補に出ない大きなものは、個別に調べる。

- Apple Container のイメージとボリューム（`~/Library/Application Support/com.apple.container`）
- iOS Simulator の端末データ（`~/Library/Developer/CoreSimulator`）と Xcode の DerivedData
- Hugging Face などのモデル
- `~/ghq` 以下のビルド成果物と `node_modules`
- `/private/tmp`

エージェントのサンドボックス内では読めない場所があり、サイズが実際より小さく出る。サンドボックスの外でも、ゴミ箱、メール、メッセージなどは、ターミナルにフルディスクアクセスが無いと読めない。測れた合計と `df` の使用量を比べ、差が大きければ、読めなかった場所と一緒に報告する。

APFS のクローンは、`du` や `mo` のサイズを足しても、消して空く量とは一致しない。`/private/var/folders` にある Chrome の `code_sign_clone` がその例である。

## 提案する

場所ごとに、サイズ、消すと何が起きるか、実行するコマンドを示す。再生成や再取得ができるものを先に挙げ、次のものは中身と利用状況を確かめてから分けて示す。

- コンテナのボリューム。データベースの実データが入っている
- `~/.ollama`。nomic-embed-text と qwen2.5 系は消さない
- Claude アプリの仮想マシン、Autodesk などのアプリデータ
- `/private/tmp` の作業ディレクトリ。他のエージェントが使用中のことがある

## 削除を指示された時

- 指示された対象だけを消す。消す前に、使っているプロセスが無いことと、再生成できないものが混ざっていないことを確かめる。DerivedData の `Logs` にはテスト結果の `.xcresult` が入っている
- `mo clean` はまとめて削除するので、`--dry-run` の結果をユーザーが承認してから実行する
- 削除の前後の `df` を比べ、実際に空いた量を報告する
