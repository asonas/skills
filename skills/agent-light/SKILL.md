---
name: agent-light
description: Rex で動く Claude Code と Codex の状態を、USB の LED ライト blink(1) に表示する常駐プログラム agent-light の使い方。光り方を試す時、色や点滅を変える時、launchd に登録する時に asonas が呼ぶ。
disable-model-invocation: true
---

# agent-light - エージェントの状態を blink(1) で知らせる

`<skill-dir>/scripts/agent-light` が Rex と muse-task の記録を見て、blink(1) を光らせる。エージェントごとの Hook は要らない。
`blink1-tool`（Homebrew の formula は `blink1`）と `rex` が要る。

## 合図

続く合図は、待っている相手がいなくなるまで出る。重なったら permission を優先する。誰も待っていなければ消灯する。

| 名前 | 光る時 | 既定の光り方 |
| --- | --- | --- |
| `permission` | 許可を待っている間 | 赤の点滅 |
| `question` | 質問への答え、ログインなどを待っている間 | 黄色の点灯 |

一度きりの合図は、数秒光って元に戻る。

| 名前 | 光る時 | 既定の光り方 |
| --- | --- | --- |
| `lead_done` | リードが、その番の中で結果ファイルを書いて終わった | 緑を 3 回 |
| `lead_waiting` | リードが、その番の中で `asonas:` 宛ての `needs` を書いて終わったか、結果を `needs-decision` か `blocked` にして終わった | 黄色を 5 回 |
| `agent_done` | それ以外のエージェントの番が終わった | 青を 2 回 |
| `received` | 親方が受信箱の行を読んだ | 紫を 2 回 |
| `error` | エージェントが失敗して止まった | 白を速く 4 回 |

- 起動した時に既に終わっていたものでは光らない。
- リードが CI などの背景の作業を待って番を終えた時は光らない。asonas が `muse-task take` で引き取ったリードは、ふつうのエージェントとして扱う。
- `received` は、`muse-task inbox` が更新するファイル `inbox.read` を見て出す。巡回など、リード以外の知らせを読んだ時にも出る。
- Codex は対話画面で動かした時だけが対象。リードが `codex exec` で使うコーダーは対象にしない。

## 試す

```sh
agent-light demo                       # 全部を順に光らせる
agent-light play lead_done             # 1 つ光らせる
agent-light play permission --led alternate --on 0.2 --off 0.2 --seconds 8
agent-light play agent_done --color '#00ffff' --count 4 --brightness 0.3
agent-light status                     # 今の状態を文字で出す
agent-light run --verbose              # 常駐させ、合図の名前を端末に出す。Ctrl-C で消灯して終わる
```

`run` の間も `play` と `demo` を使える。ライトに触らずに動きだけを見る時は `run --verbose --dry-run` を使う。

## 光り方を変える

`~/.config/agent-light/config.json` に、既定から変えるところだけを書く。動いている `run` は、保存するとすぐ読み直す。読めない内容なら前の設定のまま動き、理由を標準エラーに出す。全部の値は `agent-light config` で見られる。

```json
{
  "brightness": 0.2,
  "signals": {
    "permission": { "led": "alternate", "on": 0.3, "off": 0.3 },
    "agent_done": { "enabled": false }
  }
}
```

- 全体: `brightness`（0 から 1）、`device`（ライトが複数ある時のシリアル番号）、`apps`（見るプログラム。空なら全部）
- 合図ごと: `enabled`、`color`、`led`（`both`、`top`、`bottom`、上下を交互に光らせる `alternate`）、`on` と `off`（秒。`off` が 0 なら点灯のまま）、`fade`（色が変わる秒数）、`brightness`、一度きりの合図だけの `count`

## 常駐させる

plist は `~/.local/bin/agent-light` を呼ぶ。登録の前に、このリポジトリの clone にあるスクリプトへのリンクを作る。

```sh
ln -s ~/ghq/github.com/asonas/skills/skills/agent-light/scripts/agent-light ~/.local/bin/agent-light
agent-light run --plist > ~/Library/LaunchAgents/as.asonas.agent-light.plist
plutil -lint ~/Library/LaunchAgents/as.asonas.agent-light.plist && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/as.asonas.agent-light.plist
```

止める時は `launchctl bootout gui/$(id -u)/as.asonas.agent-light`。記録は `~/Library/Logs/agent-light.log` に残る。
ライトが抜けている時や Rex が止まっている時は、待って繋ぎ直す。端末に出ている文章は記録しない。
