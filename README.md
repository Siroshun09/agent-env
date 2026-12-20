# agent-env

エージェント専用 PC を、いつでも作り直せる形でセットアップするためのリポジトリです。

## 対象範囲
このリポジトリでは、PC の OS からエージェントのツールまでを扱います。エージェントの作業中のデータと秘密情報だけは、リポジトリの外（PC 内）に置きます。

| このリポジトリ | リポジトリの外（PC 内だけ） |
|---|---|
| OS のインストールとパーティション | 秘密情報（Claude のログイン、ChatGPT のサインイン、GitHub のトークン） |
| ユーザーの分離（人間用の `owner` / エージェント用の `agent`） | エージェントが作業中のリポジトリ |
| パッケージと OS の更新設定 | |
| エージェントのツール（Claude Code、mise、gh）と、その管理者用の設定 | |
| NVIDIA ドライバーとローカル LLM（llama.cpp とモデル） | |

`agent` には sudo 権限がありません。エージェントのツールに apt パッケージが必要な場合は、`envs/debian-pc/packages.txt` に追加してください。言語ツールは各プロジェクトの `mise.toml` で管理します。Java、Go、pnpm はグローバルに入れていて、バージョンは `envs/debian-pc/system/mise/config.toml` で固定し、Renovate が更新します。

## 方針
- PC は使い捨てにし、状態はリポジトリと外部に置きます。作り直すときは ISO から再インストールするだけです。
- 人間用ユーザーとエージェント用ユーザーを分け、エージェントには sudo 権限を与えません。
- エージェントのツールの設定のうち、エージェント自身に変えられたくないもの（Claude Code の自動更新の停止など）は、root 所有の管理者用の設定に置きます。管理者用の設定は、ユーザーやプロジェクトの設定より優先されます。
- エージェント（`agent`）とローカル LLM（`llama`）からは、LAN と tailnet の機器（ルーター、NAS、Mac など）に接続できません（`envs/debian-pc/system/network/egress.nft` の nftables）。PC が乗っ取られても、ほかの機器に被害を広げないためです。インターネット、PC の中（127.0.0.1）、名前解決（53 番）は使えます。エージェントが待ち受けたポート（開発用のサーバーなど）にも、応答を返せないので LAN と tailnet からは接続できません。止めた通信は `journalctl -k -g agent-env-egress` で確認でき、LAN の機器を使わせたいときは egress.nft に例外を足します。
- 秘密情報はリポジトリに入れません。ISO にはパスワードのハッシュ、SSH 公開鍵、MOK の登録用のパスワード（インストール直後に 1 回だけ使う数字 8 桁）が入るため、CI でも ISO は公開しません。

## 構成
```
envs/debian-pc/                Debian 13 の実 PC
  build-iso-in-container.sh    ISO を作り、USB メモリに書き込む（通常はこれを実行する）
  build-iso.sh                 ISO を作る（コンテナ内で実行される）
  write-usb.sh                 ISO を USB メモリに書き込む（macOS 専用）
  preseed.cfg                  インストーラへの応答
  select-disk.sh               インストール先ディスクの選択画面
  late-command.sh              インストールの最後に、リポジトリと SSH を設定する
  mok-enroll.sh                Secure Boot 用に、NVIDIA ドライバーの署名鍵の登録（MOK）を申請する
  bootstrap.sh                 PC をセットアップする（冪等）
  apply.sh                     main の変更を、確認・承認したうえで PC に反映する
  packages.txt                 インストールするパッケージ
  automations.conf             定期実行する処理（automations/）の一覧と時刻
  find-local-llm.sh            新しいローカル LLM を探し、この PC で動かせるかを表示する
  tools.conf                   apt で入らないツール（ttyd、llama.cpp、ゲートウェイ、webfetch、tmux-viewer など）とローカル LLM のモデルのバージョンとハッシュ
  gateway/                     Mac のブラウザから PC 内の画面を開くための入口（Go）と、一覧・監視の概要のページ
  webfetch/                    ローカル LLM のチャットから Web のページを読むツール（MCP サーバー。Go）
  ci/                          CI の検査スクリプト（bootstrap のテストは、コンテナを起動する container.sh と、検査ごとの check-*.sh）
  system/                      systemd ユニット、apt の設定とリポジトリ、エージェントのツールの管理者用の設定、GitHub のトークンの使い分けと git のフック
tools/                         環境に依存しないツール（Go。環境の bootstrap がリリースのバイナリを置く）
  tmux-viewer/                 tmux のペインの内容を、読むだけのテキストのページとして返す（スマホで選んでコピーするため）
automations/                   agent ユーザーで定期実行する処理（<名前>/run。環境の automations.conf で登録する）
  anthropic-blog/              Anthropic と Claude のブログの新しい記事を、ローカル LLM で日本語に要約して Discord のフォーラムに送る
.github/workflows/             CI（静的検査、ISO のビルド、bootstrap と apply.sh のテスト、Go のツールのテスト、Debian の未修正の CVE）
```

## インストール
1. Mac で GitHub の `main` をチェックアウトし、USB メモリを挿して次を実行します。
   ```bash
   envs/debian-pc/build-iso-in-container.sh
   ```
   ISO の作成から USB メモリへの書き込みまでを行います。
   - ビルドはコンテナ内で行うため、Mac にツールを入れる必要はありません。Apple の `container`、`docker`、`podman` のいずれかが必要です（`container` の場合は、先に `container system start` を実行してください）。
   - 人間用ユーザー `owner` のパスワードはランダムに生成され、画面と `out/agent-env-debian-pc.password` に出力されます。パスワードマネージャーに保存したら、このファイルは削除してください。2 行目の MOK のパスワードは、インストール直後の再起動で 1 回だけ使います（手順 4）。
   - SSH 公開鍵（`~/.ssh/id_ed25519.pub` などを自動で探します。`--ssh-key` で指定も可能）が `owner` に登録されます。SSH のパスワードログインは無効です。
   - 書き込み先の候補には外付けディスクだけが表示されます。ディスク名（例: `disk4`）を入力し、確認のため `ERASE disk4` と入力すると書き込みが始まります。書き込み後は内容を検証し、USB メモリを取り出します。
   - ISO には現在のコミットが入ります。未コミットの変更がある場合や、現在のコミットが GitHub の `main` と異なる場合は中断します（`main` 以外から作った PC では、あとで `apply.sh` を使えなくなるため）。検証用に別のコミットから作る場合だけ `--allow-non-main` を付けます。
   - 書き込みだけをやり直す場合は `envs/debian-pc/write-usb.sh` を実行します。書き込みを省く場合は `--no-write` を付けます。
2. PC を USB メモリから起動し、メニューの `agent-env: Automated install (ERASES DISK)` を選んで Enter を押します。誤って再インストールしないよう、メニューは自動では進みません。
3. 一覧からインストール先のディスクを選び、確認画面で `Yes` を選びます（既定は `No`）。選んだディスクのデータはすべて消去されます。USB メモリ自体は一覧に表示されません。この後は自動で進みます。
   - パーティションは LVM で、`/` が 128GB（ローカル LLM のモデルを含む）、swap が 8GB、`/home`（エージェントの作業場所）が残りすべてです。ディスクが小さい場合は比率に応じて縮みます。
4. インストールが終わると再起動します。NVIDIA の GPU があり Secure Boot が有効な PC では、起動前に `Press any key to perform MOK management` と表示されるので、10 秒以内にキーを押します。青い MokManager の画面で `Enroll MOK` → `Continue` → `Yes` を選び、ISO の作成時に表示された MOK のパスワード（数字 8 桁。`out/agent-env-debian-pc.password` の 2 行目）を入力して `Reboot` を選びます。これは NVIDIA ドライバーの署名鍵を登録する手順で、Secure Boot の仕様上、PC の前での操作が必要です。
   - 10 秒以内にキーを押さなかった場合は、そのまま通常の起動に進みます。見逃した場合や、インストール中の申請に失敗した場合は、初回起動時の bootstrap が申請し直すので、次の再起動で同じ操作をしてください（`journalctl -u agent-env-firstboot` に案内が出ます）。
5. 初回起動時に bootstrap が自動で実行されます。失敗した場合は 60 秒ごとに再試行します。進み具合は `journalctl -fu agent-env-firstboot` で確認できます。
6. NVIDIA の GPU がある PC では、bootstrap の完了後に一度 `sudo reboot` します（ドライバーを読み込むため）。`nvidia-smi` で GPU が表示されれば完了です。
7. エージェントの認証をします（初回のみ）。手順は「エージェントの準備」を参照してください。

## エージェントの準備
初回セットアップが終わると、Claude Code（`claude`）、mise、gh が入っています。認証情報はリポジトリにも ISO にも入らないので、最初に一度だけ手で設定します。

```bash
ssh -t agent-box sudo -iu agent
```

`owner` から `agent` への切り替えにはパスワードは要りません（`root` になるときは要ります）。

`agent` ユーザーで次を実行します。
- Claude Code: `cd ~/work && claude` を起動してログインします。表示された URL を Mac のブラウザで開いて認証します。続けて表示される `~/work` を信頼するかの確認で、信頼を選びます。
- GitHub: [fine-grained personal access token](https://github.com/settings/personal-access-tokens) を、リポジトリの持ち主（個人と各 org）ごとに 1 枚ずつ発行し、`agent-env-github-token set <持ち主>` で保存します（トークンを貼り付け、Enter と Ctrl+D）。fine-grained PAT は 1 枚で 1 つの持ち主のリポジトリにしか使えないためです。
  - トークンは対象のリポジトリに限定し、権限は Contents と Pull requests の Read and write だけにして、有効期限を付けてください。org のトークンは、org の設定で fine-grained PAT が許可されている必要があります（管理者の承認が必要な場合もあります）。`main` へのマージはブランチ保護で防ぎます。
  - git は接続先の URL（`https://github.com/<持ち主>/...`）、gh は操作対象のリポジトリ（`-R`、`gh repo clone <持ち主>/<名前>`、今いるリポジトリの `gh repo set-default` やリモートなど）から持ち主を判断し、そのトークンを使います。エージェントは使い分けを意識する必要はありません。
  - 持ち主のトークンが無い場合や、持ち主がわからない場合は、どのトークンも使いません（別の持ち主のトークンを誤って使わないため）。
  - SSH の URL（`git@github.com:...`、`ssh://git@github.com/...`）は、git が HTTPS に読み替えます。この PC には SSH の鍵を置かず、トークンで認証するためです。
  - `gh auth login` と `gh auth setup-git` は使えないようにしています。
  - デフォルトブランチへの force push（fast-forward でない更新）と削除は、git の pre-push フックが止めます。GitHub Free の private リポジトリではブランチ保護も ruleset も使えないためです。すべてのリポジトリに `/etc/gitconfig` の `core.hooksPath` で適用し、リポジトリ自身のフック（`.git/hooks`）も続けて実行します。
    - 誤操作を防ぐためのもので、`git push --no-verify` や GitHub の API では迂回できます。確実に防ぐには、private リポジトリでもブランチ保護や ruleset を使える GitHub の有料プランが必要です。
    - リポジトリの設定で `core.hooksPath` を変えている場合（husky など）は、このフックは動きません。
  - 保存済みのトークンの一覧は `agent-env-github-token list`、削除は `agent-env-github-token remove <持ち主>` です。トークンは `~/.config/agent-env/github-tokens/` に保存されます（`agent` ユーザーだけが読めます）。

エージェントのツールの管理者用の設定（`envs/debian-pc/system/claude-code/`）は、bootstrap が `/etc/claude-code/` に配置します。`agent` ユーザーの設定では上書きできません。

提供元への利用状況などの送信は止めています。Claude Code は利用状況・エラー報告・フィードバック・満足度調査、Tailscale は診断ログ（`TS_NO_LOGS_NO_SUPPORT`。Tailscale のサポートは受けられなくなります）です。Claude Code は利用状況の送信を止めると機能フラグも取得しなくなるので、機能フラグが必要な機能（Remote Control など）は使えません。
この PC の監視（[監視](#監視)）への送信は、これとは別の仕組み（OpenTelemetry）で、PC の外には出ません。

## Mac からの接続
PC は `agent-box.local` という名前で LAN 内に公開されます。`~/.ssh/config` に次を追加すると、`ssh agent-box` で接続できます。
```
Host agent-box
  HostName agent-box.local
  User owner
  # ブラウザで開く画面の入口（PC 内の 127.0.0.1:8700）を Mac の localhost:8700 に転送する
  LocalForward 8700 127.0.0.1:8700
```
再インストールすると SSH のホスト鍵が変わります。`ssh-keygen -R agent-box.local` で古い鍵を削除し、初回接続時に表示される fingerprint が、PC のログイン画面に表示される `SSH host key:` と一致することを確認してください。

### 外出先からの接続（Tailscale）
外出先からは [Tailscale](https://tailscale.com/)（WireGuard の VPN）を経由して SSH します。PC 側でポートを開ける必要はありません。普段は PC と Mac の両方で切断しておき、使うときだけ手動で接続します。接続・切断の状態は、PC を再起動しても保たれます。

初回だけ、自宅で次を行います。
1. Mac に Tailscale のアプリを入れてログインします。ログインに使うアカウント（Google、GitHub など）では、多要素認証を有効にしてください。この VPN の安全性は、このアカウントの安全性で決まります。
2. `ssh -t agent-box sudo tailscale up` を実行し、表示された URL を開いて同じアカウントでログインします。
3. Tailscale の管理画面（Machines）で、`agent-box` に次の 2 つを行います。
   - 「Edit machine name」で、推測しにくい名前に変えます（例: Mac で `echo "m$(openssl rand -hex 6)"` を実行して作った文字列）。以下ではこれを `<マシン名>` と書きます。HTTPS の証明書（[ブラウザだけで開く](#ブラウザだけで開くiphone-など)）を使うと、マシン名が公開の証明書ログに残るためです。管理画面で変えた名前は、PC のホスト名や `tailscale up` の設定とは別に保たれます。
   - 「Disable key expiry」を選びます。鍵の期限（既定は 180 日）が切れると、外出先からは PC に接続できなくなるためです。
4. `ssh -t agent-box sudo tailscale down` で切断します。
5. Mac の `~/.ssh/config` に次を追加します。`HostKeyAlias` で、LAN 内の接続と同じホスト鍵の確認を使います。
   ```
   Host agent-box-remote
     # Tailscale のマシン名（MagicDNS）
     HostName <マシン名>
     HostKeyAlias agent-box.local
     User owner
     LocalForward 8700 127.0.0.1:8700
   ```

使うときは次のようにします。
- 外出前に、`ssh -t agent-box sudo tailscale up` で PC を接続します。PC が切断されていると、外出先からは接続できません。
- 外出先では、Mac のメニューバーの Tailscale で Connect を選び、`ssh agent-box-remote` で接続します（ブラウザで開く画面も、`agent-box` と同じように使えます）。
- 帰宅後に、`ssh -t agent-box sudo tailscale down` と、Mac での Disconnect で切断します。

Tailscale は、PC の SSH（公開鍵のみ）に届く経路を増やすだけで、SSH の認証は変わりません。Tailscale の更新は、Debian と同じく自動で適用します。

#### ブラウザだけで開く（iPhone など）
SSH なしで、Tailscale のアプリを入れた端末（iPhone など）のブラウザから、[ブラウザで開く画面](#ブラウザで開く画面)を開けるようにもできます。初回だけ、自宅で次を行います。
1. Tailscale の管理画面（DNS）で、MagicDNS と HTTPS Certificates を有効にします。証明書の発行により、マシン名と tailnet 名（`<名前>.ts.net`）が公開の証明書ログ（Certificate Transparency）に載り、あとから消せません。名前が知られるだけで、tailnet の外からは接続できませんが、マシン名は先に推測しにくい名前に変えておきます（初回の手順の 3）。tailnet 名も、管理画面（DNS）で自分で選んだ名前に変えている場合は、個人を連想させないか確認してください。
2. PC を接続した状態（`sudo tailscale up` のあと）で `ssh -t agent-box sudo agent-env-tailnet-serve` を実行します。表示された `https://<マシン名>.<tailnet>.ts.net/` が一覧のページです。
   - `tailscale serve` で、画面ごとのポート（一覧 443、端末 8443、監視の概要 8444、ローカル LLM 8445、指標 8446、ログ 8447）を、ゲートウェイの tailnet 用の入口（127.0.0.1:8701）に中継します。ポートごとに別のオリジンになるので、画面どうしは `*.localhost` と同じく分けられます。
   - 設定は Tailscale に保存され、再起動しても残ります。公開されるのは PC が接続している間だけです。やめるときは `sudo tailscale serve reset` を実行します。
3. iPhone などに Tailscale のアプリを入れ、同じアカウントでログインします。

使うときは、端末の Tailscale を接続し、一覧のページの URL を開きます。tailnet からは、最初にログイン画面が開くので、ブラウザの端末と同じユーザー名（`agent`）とパスワード（`sudo cat /etc/agent-env/terminal.env`）でログインします。万一、tailnet に不正な端末が入っても、監視やログの画面を見られないようにするためです。ログインは Cookie で 12 時間有効で、一覧のページで 1 回ログインすれば、ほかの画面（別のポート）も開けます。ゲートウェイを再起動すると、ログアウトします。ブラウザの端末（ttyd）と読むだけのページも同じパスワードを求めますが、tailnet からはログイン済みなので、ゲートウェイが代わりに送ります（iPhone などの Safari は WebSocket の接続にパスワードを付けないので、ブラウザに任せると端末に接続できないため）。SSH の転送で開く `*.localhost` では、SSH の認証で足りるのでログインは求めません。ログインを求めるかは、ゲートウェイがどの入口（SSH の転送用の 8700、tailnet 用の 8701）で受けたかで決め、送る側が自由に決められる Host ヘッダーでは決めません。iPhone のキーボードには Esc や Ctrl が無いので、ブラウザの端末の画面の下にあるキーのバー（Esc、Tab、⇧Tab、Ctrl、矢印など）を使います。

### ブラウザで開く画面
`ssh -N agent-box` を実行したまま、Mac のブラウザで http://agent-box.localhost を開くと、PC 内の画面の一覧が表示されます。

この節の URL はポート番号なしで書いています。Mac の 80 番への接続を 8700 番に届ける設定（例: [Siroshun09/dotfiles](https://github.com/Siroshun09/dotfiles) の `scripts/mac/localhost-proxy/`）をしていない場合は、`:8700` を付けて開きます（例: http://agent-box.localhost:8700 ）。

| 画面 | URL |
|---|---|
| ブラウザの端末 | http://term.agent-box.localhost |
| 端末の内容を読むだけのページ | http://term.agent-box.localhost/view/ |
| 監視の概要 | http://dash.agent-box.localhost |
| ローカル LLM のチャット画面 | http://llm.agent-box.localhost |
| 指標（vmui） | http://metrics.agent-box.localhost/vmui/ |
| ログ（vmui） | http://logs.agent-box.localhost/select/vmui/ |

- PC 内のゲートウェイ（`envs/debian-pc/gateway/`、`agent-env-gateway.service`）が、ホスト名で各サービスに振り分けます。SSH の転送は 1 本で済み、画面を増やしても `~/.ssh/config` は変わりません。
- 画面ごとにホスト名（オリジン）を分けているので、ある画面に不具合（XSS など）があっても、ほかの画面（端末など）はブラウザが守ります。
- ゲートウェイは、知らないホスト名（DNS リバインディング）、別のサイトのページからのリクエスト、別のサイトのページへの埋め込みを拒否します。別のサイトのページから PC 内の画面を読んだり操作したりはできません。
- `*.localhost`（`agent-box.localhost` とその下）は、Chrome と Firefox はブラウザ自身が 127.0.0.1 に解決します。Safari で開けない場合は、Mac の `/etc/hosts` に `127.0.0.1 agent-box.localhost term.agent-box.localhost dash.agent-box.localhost llm.agent-box.localhost metrics.agent-box.localhost logs.agent-box.localhost` を追加してください。
- ゲートウェイは Go の標準ライブラリだけで書いています。bootstrap は、このリポジトリのリリースの linux-amd64 版のバイナリを、`tools.conf` のバージョンと SHA256 で固定して置きます（PC では Go を使いません）。
  - ゲートウェイの変更は、main にマージしてリリースしたあと、Renovate の `tools.conf` の更新 PR をマージすると PC に反映されます。bootstrap のテスト（CI）が使うのも、`tools.conf` のリリースです。
  - Go の更新（go.mod の `go` の版の Renovate の PR）には標準ライブラリのセキュリティ修正が含まれるので、マージしたらリリースし直してください。
- ゲートウェイ、webfetch、tools/ のツールの CI（テストと golangci-lint）とリリースには、共通のワークフロー（[Siroshun09/gh-actions-workflows](https://github.com/Siroshun09/gh-actions-workflows)）を使います。Go は go.mod の `go` の版です（Renovate が更新します）。
- リリースは、Actions の「release」ワークフローを手動で起動し、対象と上げる桁（major、minor、patch）を選びます（`.github/workflows/release.yml`）。リリースできると、`envs/debian-pc/tools.conf` の版を上げる PR が開きます（CI は PR の画面で承認すると動きます）。マージして `apply.sh` で反映するまで、実機には入りません。
  - 次の版は、同じ対象の最新のタグから決まります。タグは Go の慣習に合わせて `envs/debian-pc/gateway/v1.2.3`、`tools/tmux-viewer/v1.2.3` の形です。
  - 環境（Environments）の `release` で承認すると、タグとリリースを作り、linux/amd64 のバイナリを添付します。`release` が無いか、Required reviewers が設定されていなければ、ワークフローは止まります。
  - v2 以上に上げるときは、先に go.mod のモジュール名の末尾を `/v2` などにしておく必要があります（そうでなければワークフローが止まります）。

### ブラウザからエージェントを使う
PC が起動すると、次のサービスが起動します。「エージェントの準備」が済んでいれば、PC にログインしなくてもブラウザから使えます。

| | 使い方 | 仕組み |
|---|---|---|
| ブラウザの端末（Claude Code など） | `ssh -N agent-box` を実行したまま、ブラウザで http://term.agent-box.localhost を開きます。ユーザー名は `agent`、パスワードは `ssh agent-box sudo cat /etc/agent-env/terminal.env` で確認します。`claude` をそのまま起動できます。Option（Mac 以外は Shift）を押しながらドラッグすると文字を選択でき、選択した文字はクリップボードにコピーされます。貼り付けは Cmd+V か「貼り付け」です。画面の下のボタンで、tmux のウィンドウ（◀ 窓、窓 ▶、＋窓）とペイン（ペイン、拡大）を切り替えられます（tmux の既定のキー Ctrl+B を送ります）。「履歴」を押すと、選ばれているペインの内容（スクロールバック 2000 行）を同じ画面にテキストで重ねて表示し、スマホでも文字を選んでコピーできます。スマホなど画面をタッチする端末では、Esc、Tab、⇧Tab、Ctrl（次に打つ 1 文字と組み合わせる）、^C、矢印などのキーのバーも表示します | ttyd と tmux（`agent-env-terminal.service`）。画面は ttyd の標準の画面の代わりの自作の画面（`system/terminal/index.html`。bootstrap が置き、ttyd の `-I` で返す）で、ttyd とのやり取りは標準の画面と同じです。xterm.js は、監視の概要ページの uPlot と同じく jsDelivr から integrity（SRI）付きで読み込みます（値が合わなければブラウザは実行しません。Renovate が版を上げたら、CI（`ci/check-sri.sh`）が表示する値で integrity を直します）。ブラウザを閉じても作業は続き、開き直すと同じ画面に戻ります。PC 内（127.0.0.1）だけで待ち受け、ゲートウェイを通して開きます |
| 端末の内容を読むだけのページ（スマホで文字を選んでコピーするため） | http://term.agent-box.localhost/view/ を開きます（tailnet からは端末と同じ 8443 番の `/view/`）。ユーザー名とパスワードはブラウザの端末と同じです（tailnet からはログインだけで開けます）。tmux のペインの一覧から選ぶと、内容（スクロールバック 2000 行）をテキストで表示します。自動では更新しないので、「更新」で取り直します。入力はできません | `tools/tmux-viewer`（`agent-env-tmux-viewer.service`）。ブラウザの端末の tmux から、`agent` ユーザーとして内容を読み取ります。ブラウザの端末の「履歴」も、ここから選ばれているペインの内容をテキストで読みます（`/view/current.txt`）。PC 内（127.0.0.1）だけで待ち受け、ゲートウェイが `/view/` の下だけを振り分けます |

どのセッションも `agent` ユーザーの `~/work` で始まります。ブラウザの端末の tmux と bash は、[dotfiles](https://github.com/Siroshun09/dotfiles) の `.tmux.conf` と `.bashrc` を使います（bootstrap が `~/dotfiles` に clone して最新にし、シンボリックリンクを張ります。動作中の tmux には `tmux source ~/.tmux.conf` で反映します）。リポジトリの clone や worktree の作成はエージェントに任せます。

サービスの状態は `journalctl -u agent-env-terminal` で確認できます。bootstrap は動作中のサービスを再起動しないので、ユニットの変更は PC の再起動か `sudo systemctl restart <ユニット名>` で反映してください。

## ローカル LLM
NVIDIA の GPU がある PC では、llama.cpp の `llama-server` がサービス（`agent-env-llama.service`、`llama` ユーザー）として動きます。PC 内（127.0.0.1:8080）だけで待ち受け、OpenAI 互換の API（`/v1`）とチャット画面を提供します。

- モデルは `tools.conf` の `LLAMA_FILES` で固定し、`system/llama-models.ini` で設定しています。初回の bootstrap でダウンロードするので、完了まで時間がかかります。

  | モデル名 | 用途 | モデル |
  |---|---|---|
  | `qwen4-35b-a3b` | 文章の生成と画像の読み取り | Qwen4 35B-A3B（4bit 量子化、約 36GB。うち約 11.5GB は n-gram の埋め込みの表で、メインメモリに置きます）と画像入力用の mmproj（約 0.9GB）。MoE のモデルで、VRAM（8GB）に収まらないエキスパートは `--fit` が自動でメインメモリ側に置きます |

- llama-server はルーターモードで動き、リクエストの `"model"` で指定されたモデルを必要になった時点で読み込みます（同時に 2 つまで）。初回の呼び出しは読み込みの分だけ遅くなります。
- `claude -p` のように一度だけ依頼して応答だけを見るときは `local-llm "…"` を使います（`cat file | local-llm "要約して"` のように標準入力も、`-i` で画像も渡せます）。`local-llm` は API を直接呼ぶので、余計な指示が入らず、LLM がコマンドを実行することもありません（扱うデータに紛れた指示に従っても、文章を返すことしかできません）。思考は llama-server の既定のまま（有効、上限なし）です。スクリプトなどからは `http://127.0.0.1:8080/v1` を直接呼び、`"model"` にモデル名を指定します。
- Mac からは、`ssh -N agent-box` を実行したまま http://llm.agent-box.localhost を開くとチャット画面を使えます。
- チャット画面では、Web のページを読むツール `web_fetch`（`envs/debian-pc/webfetch/`）を使えます。検索は、モデルが DuckDuckGo の HTML 版の検索結果を読んで行います。
  - llama-server が MCP サーバーとして、ツールが呼ばれたときだけ起動します（常駐しません。登録は `system/llama-mcp.json`）。bootstrap は、ゲートウェイと同じく、このリリースのバイナリを `tools.conf` で固定して置きます。
  - JavaScript は実行しないので、JavaScript で本文を描画するページはほとんど読めません。Markdown を返せるサイト（Cloudflare の Markdown for Agents など）からは Markdown で受け取ります。
  - PC の中（127.0.0.1 の各サービス）、LAN、tailnet には、接続する直前に宛先の IP アドレスを確かめて接続しません。LAN と tailnet への接続は egress.nft も止めます。
  - チャットで外に出したくないデータを扱うときは、ツールを使わせないでください（データに紛れた指示に従って、データを URL に含めて送るおそれがあります）。API（`local-llm` を含む）はツールを実行しません。
  - ツールを有効にすると、llama-server は 127.0.0.1 宛ての同じオリジンからのリクエストだけを受け付けるので、ゲートウェイは同じオリジンかを確かめたうえで、Host を 127.0.0.1:8080 にし、Origin を外して中継します。
- Claude Code には、ローカル LLM を使う場面を指示しています（`envs/debian-pc/system/agents/instructions.md`）。外に出したくないデータの処理、大量のテキストの下処理、意味での検索などで使い、コードの設計や実装など品質が重要な作業には使いません。ローカル LLM が動いていないときは、外に出したくないデータを自分で読まずに止まり、ユーザーに伝えるよう指示しています（指示なので強制ではありません）。管理者用の CLAUDE.md（`/etc/claude-code/CLAUDE.md`）として読みます。
  - 文章の処理には `local-llm` コマンドを使うよう指示しています。この指示は毎回のリクエストに含まれるので短くしています。画像、埋め込み、入力の上限などの詳細（`agents/local-llm.md`、PC では `/etc/agent-env/local-llm.md`）は、必要なときにエージェントが読みます。
- モデルを追加・削除するときは、`tools.conf` の `LLAMA_FILES`、`system/llama-models.ini` を書き換えます。`tools.conf` から消したファイルは、次の bootstrap で消えます。モデルは / （128GB）に置くので、合計サイズに注意してください。
- 新しいモデルを探すときは、PC で `envs/debian-pc/find-local-llm.sh` を実行します。主要な配布元（unsloth、ggml-org、lmstudio-community）が直近 60 日に公開した GGUF を Hugging Face から機械的に集め、その場で取った GPU・メモリ・ディスク・llama.cpp の版から導入できるかを判定して、表（Markdown）で表示します。`--replace` を付けると、使用中のモデルより新しい MoE のモデルで、メモリとディスクに収まるもの（llama.cpp の更新が必要なものを含む）だけに絞り、候補ごとに使用中のモデルとの比較も表示します。比較は、有効パラメータの比（生成の速さの目安）と、元のモデルのページからローカル LLM（`local-llm`）が抜き出した事実（使用中のモデルと並べたベンチマーク、対応言語、ライセンスの条件、Preview かどうかなど）です。ベンチマークは開発元が公表した値で、ローカル LLM が書き写すので、判断の前にページで確かめてください。判定はファイルの大きさとアーキテクチャの対応だけによる目安です。
- llama.cpp は毎日リリースされるので、Renovate の更新 PR は週 1 回です。バージョンと SHA256（GitHub がリリースの添付ファイルごとに公開している値）を一緒に更新します。

## 定期実行
`automations/<名前>/run` のうち、`envs/debian-pc/automations.conf` に登録したものを、bootstrap が `agent` ユーザーで定期実行するタイマーにします。

- タイマーは `agent-env-automation-<名前>.timer`、実行するユニットは `agent-env-automation@<名前>.service` です。
- 処理もユニットも root の持ち物なので、エージェントには書き換えられません。`agent` として動くので、LAN と tailnet に接続できない制限もそのまま効きます。
- PC が止まっていた間の実行は、起動後に 1 回だけ行います。前回の実行が終わっていなければ、次の実行は始まりません。
- 失敗すると、[アラート](#アラート)の「サービスが失敗しました」が届きます。

確認と手動での実行には、次のコマンドを使います。
```bash
systemctl list-timers 'agent-env-automation-*'
```
```bash
journalctl -u agent-env-automation@anthropic-blog
```
```bash
sudo systemctl start agent-env-automation@anthropic-blog
```

処理が使う秘密（Webhook の URL など）は、PC の `/etc/agent-env/automations/<名前>.env` に `名前=値` の形で置きます。root だけが読めるファイルですが、実行中は処理の環境変数になるので、同じ `agent` ユーザーのほかのプロセス（エージェント）からは読めます。漏れても困らない、処理ごとの専用のもの（アラートとは別の Webhook など）を使ってください。

### anthropic-blog
Anthropic と Claude のブログの新しい記事を探し、本文をローカル LLM（`local-llm`）で日本語に要約して、Discord のフォーラムチャンネルに送ります（毎時）。

- 記事ごとにフォーラムの投稿（スレッド）を作ります。最初のメッセージは埋め込みで、見出しは原題（記事へのリンク）、フィールドはタイトルの日本語訳と短い要約（1〜2 文）です。スレッドには、記事のセクションごとのまとめ（見出しと 2〜4 文の文章）を続けて送ります。1 通の上限（2,000 字）を超えるときは、セクションの区切りで複数のメッセージに分けます。
- Webhook だけでスレッドを作れるのはフォーラムチャンネルだけなので、送り先はフォーラムチャンネルにします（テキストチャンネルでは Bot が必要になります）。
- ローカル LLM の出力が決めた形式でなかったときは、タイトルの日本語訳を省き、出力の全体を要約として送ります。
- 埋め込みには、ソフトウェア開発と AI エージェントの利用にとっての重要度（必読・推奨・参考）とその理由も載せ、重要度で埋め込みの色を変えます（必読は赤、推奨は黄、参考は灰）。
  - 重要度はローカル LLM が、プロンプト（`automations/anthropic-blog/run` の `PROMPT`）の基準で判定します。必読は開発やエージェントの使い方がすぐ変わるもの（新しいモデル、Claude Code・API・SDK の新機能や変更、実践的な知見）、推奨は知っておくと役立つもの、参考は直接関係しないものです。
  - LLM の判定なので、外れることがあります。形式どおりに答えなかったときは、重要度を付けません。
- 記事の種類（`anthropic-news`、`anthropic-research`、`claude-blog`）と重要度（`must-read`、`recommended`、`reference`）ごとに、フォーラムのタグを付けられます。重要度のタグを作っておくと、フォーラムで「必読」だけに絞って読めます。
  - タグは、先にフォーラムチャンネルの設定で作っておきます。Webhook ではタグを作ることも、一覧を取ることもできません。
  - `.env` に `DISCORD_TAGS=anthropic-news=<タグの ID>,claude-blog=<タグの ID>,must-read=<タグの ID>` のように、タグの ID を書きます。名前ではなく ID を指定します。
  - 複数の名前に同じ ID を書けば、1 つのタグ（サイトごとの「Anthropic」など）にまとめられます。書いていないものには、タグを付けません。書き間違い（知らない名前、数字でない ID）は、処理の失敗になります。
  - タグの ID は、ブラウザの Discord でフォーラムチャンネルを開き、開発者ツールの通信の記録で、チャンネルの情報（`available_tags`）を探すと見つかります。Discord の開発者モードの「ID をコピー」がタグに使えるかは、確かめていません。

- 記事は、anthropic.com の sitemap（`/news/` と `/research/`）と、claude.com の記事の RSS から探します。anthropic.com の Engineering の記事は sitemap に無く、ページの中の JSON からしか取れないので、対象にしていません。
- 送った記事は `/var/lib/agent-env-automations/anthropic-blog/seen.txt` に記録します。初回は今ある記事を記録するだけで、何も送りません。1 回に送るのは 5 件までで、残りは次の実行で送ります。
- 送り先が無ければ何もしません。Discord でフォーラムチャンネルを作り、その設定（連携サービス → ウェブフック）で Webhook を作り、PC で次を実行して `DISCORD_WEBHOOK_URL=<Webhook の URL>` を貼り付け、Enter の後に Ctrl-D を押します。
  ```bash
  sudo sh -c 'umask 077 && cat > /etc/agent-env/automations/anthropic-blog.env'
  ```
  ```bash
  sudo systemctl start agent-env-automation@anthropic-blog
  ```
  最初の実行は記録だけです。送られることを確かめるには、記録の最後の 1 件（いちばん新しい記事）を消してからもう一度実行します。
  ```bash
  sudo sed -i '$d' /var/lib/agent-env-automations/anthropic-blog/seen.txt
  ```

## 監視
マシン、GPU、ローカル LLM、エージェント（Claude Code）の状態を、PC の中だけで記録します（`envs/debian-pc/system/monitoring/`）。どのサービスも PC 内（127.0.0.1）だけで待ち受け、外部とは通信しません（systemd の `IPAddressDeny` で禁止しています）。例外は、[アラート](#アラート)を Discord に送る Alertmanager だけです。

| 記録するもの | 取り方 | 保存先 |
|---|---|---|
| CPU・メモリ・ディスク・ネットワーク | node_exporter（`agent-env-node-exporter.service`） | VictoriaMetrics が 30 秒ごとに取りに行く |
| GPU（使用率、VRAM、消費電力、温度など） | `nvidia-smi` の結果をファイルに書き、node_exporter が読む（`agent-env-gpu-metrics.timer`。NVIDIA の GPU がある場合だけ） | 同上 |
| ローカル LLM（トークン数、処理速度、待ちの数など） | llama-server の `--metrics`。読み込まれているモデルの分だけ取れる | 同上 |
| ゲートウェイ（リクエスト、拒否、tailnet のログイン、振り分け先への接続の失敗の数） | ゲートウェイの内部用の入口（127.0.0.1:8702 の `/metrics`。tailscale serve にもほかの入口にも載せないので、PC の外からは届かない） | VictoriaMetrics が 30 秒ごとに取りに行く。拒否とログインの失敗は、送信元（tailnet での IP）とともに `journalctl -u agent-env-gateway` にも残る |
| Claude Code の利用状況（`local-llm` は Claude Code を通さないので、ローカル LLM の指標だけに表れる） | 管理者用の設定で OpenTelemetry を有効にし、エージェントから送る | 指標（トークン数、所要時間など）は VictoriaMetrics、イベント（API の呼び出し、ツールの実行など）は VictoriaLogs |

- 主要な指標（CPU、メモリ、ディスク、GPU、ローカル LLM、エージェント、Claude Code のイベント、ゲートウェイ）は、`ssh -N agent-box` を実行したまま http://dash.agent-box.localhost を開くと 1 ページで見られます（30 秒ごとに更新）。ページは `envs/debian-pc/gateway/web/dashboard.html` で、グラフの描画には uPlot を jsDelivr から読み込みます（版と SRI ハッシュで固定）。
- 細かく調べるとき（範囲の拡大、任意のクエリ）は、指標は http://metrics.agent-box.localhost/vmui/ 、ログは http://logs.agent-box.localhost/select/vmui/ を使います。
- 指標は 90 日、ログは 30 日（上限 5GiB）保存します。ディスクの空きが 5GiB を下回ると書き込みを止めます。メモリと CPU の使用には上限を設け、エージェントと llama-server を優先します。
- プロンプトと応答の本文、ツールの引数と出力（コマンドの内容など）は記録しません。Claude Code のイベントには、ログインしているアカウントのメールアドレスと組織 ID が含まれます（PC の中だけに保存されます）。
- エージェントの利用状況はエージェント自身が送るので、`agent` ユーザーが止めたり、偽の値を足したりできます。資源と利用状況を見るためのもので、監査には使えません。過去のデータの削除などの管理用 API には、root しか読めない鍵（`/etc/agent-env/monitoring-admin.key`）が必要です。
- 監視が止まっていても、エージェントと llama-server はそのまま動きます（送れなかったデータは捨てられます）。
- VictoriaMetrics と VictoriaLogs の無償版には長期サポート（LTS）が無く、修正は最新版でしか受け取れません。Renovate の更新 PR（週 1 回、公開から 3 日後）は保存形式に関わるので自動ではマージされません。放置せずに確認してマージしてください。

### アラート
不審なアクセスや、エージェントの想定外の動き（悪意のある依存パッケージやプロンプトインジェクションによるもの）を、Discord に通知します。vmalert がシステムのログと指標を 1 分ごとに調べ、Alertmanager が同じ種類のものを 1 つの通知にまとめて送ります。ログの出来事は起きるたびに通知します（認証の失敗や接続の拒否のように繰り返し起きやすいものは、同じ相手について 1 時間に 1 度）。

| 通知 | 調べるもの |
|---|---|
| エージェントが LAN・tailnet の機器に接続しようとした | ファイアウォールが止めた記録（カーネルのログ。送ったユーザーの UID 付き） |
| SSH でログインがあった（成功はすべて）、SSH の認証に失敗した接続があった | sshd のログ |
| sudo・su に失敗した、sudo で root としてコマンドが実行された | sudo・su のログ |
| 監視しているファイルが書き換えられた | auditd の記録（sudoers、PAM、アカウント、SSH の設定と鍵、systemd のユニット（agent のユーザーユニットを含む）、cron、ログイン時に読まれるファイル、apt の取得元と鍵、`/usr/local/bin`。`system/audit/agent-env.rules`）。パッケージの導入・更新による書き換えは除きます。`apply.sh` の後にも届きますが、それは正常です |
| サービスが失敗した | systemd のログ（自動更新の `apt-daily-upgrade.service` などを含む） |
| 再起動待ちのまま 3 日以上経った | `/run/reboot-required` と、実行中より新しいカーネルが入っているか |
| ゲートウェイのログインの失敗が続いている | 直近 10 分で 5 回以上 |
| 監視の対象から指標を取れない、ディスクの空きが少ない | 10 分続いたとき |
| システムのログが届いていない | 直近 10 分に 1 件も無い状態が 5 分続いたとき（systemd-journal-upload が止まっているなど。止まっていた間のログはアラートの対象にならないので、画面で確かめます） |

- 通知先は Discord の Webhook です。CI の通知（cve/debian-pc）とは別のチャンネルの Webhook を作り、URL を root だけが読めるファイルに置いてから Alertmanager を起動します（URL はリポジトリにも ISO にも入れません）。

  次のコマンドを実行したら、URL を貼り付けて Enter を押し、Ctrl-D で終えます（URL がシェルの履歴に残りません）。

  ```bash
  sudo sh -c 'umask 077 && cat > /etc/agent-env/alert-discord-webhook'
  ```

  Alertmanager はファイルを起動時に読み込むので、URL を置いた後（変えた後も）は再起動します。

  ```bash
  sudo systemctl restart agent-env-alertmanager
  ```

  ファイルが無いか空のあいだ、Alertmanager は起動せず、bootstrap は警告を出します。
- システムのログ（journald）は、Claude Code のログとは別の VictoriaLogs（`agent-env-victorialogs-system.service`、90 日・上限 5GiB）に、systemd-journal-upload で送ります。指標も、アラートには画面用とは別の VictoriaMetrics（`agent-env-victoriametrics-system.service`）を使います。画面用は Claude Code から指標を受け取るので、エージェントも任意の指標を書き込めるためです。
- これらとアラートの仕組み（vmalert、Alertmanager）には、エージェント（`agent` と `llama`）から接続できないようにしています（`system/network/egress.nft`）。アラートの判定に偽の指標を混ぜられたり、通知を止められたり（Alertmanager の silence）、owner が実行したコマンド（sudo のログ）などを含むログを読まれたりしないためです。同じ理由で、これらは 1024 番未満のポートで待ち受け、エージェントが先に同じポートで待ち受けて成りすますこともできないようにしています（1024 番未満は root などしか確保できません）。
- エージェントも sshd や sudo のふりをしたログを書けます（`logger -t sshd` など）。アラートの条件では、ログを書いたプロセスのユーザーと実行ファイル（journald が付ける `_UID`、`_EXE`）で発信元を確かめ、偽のログでは通知されないようにしています。
- ログを調べるときは `ssh -N -L 9429:127.0.0.1:942 agent-box` を実行したまま http://localhost:9429/select/vmui/ を、通知の状態や一時的な停止（silence）は `ssh -N -L 9093:127.0.0.1:909 agent-box` を実行したまま http://localhost:9093/ を開きます。
- PC や Alertmanager が止まっているあいだは、何も通知されません（止まったこと自体も通知されません）。

## 更新
### Debian とツールの更新（自動）
セキュリティ更新などは `unattended-upgrades` が毎日自動で適用します。再起動が必要な場合は 04:30 に自動で再起動しますが、ログイン中のユーザーがいるときは再起動しません。その場合は `/run/reboot-required` が残るので、作業の区切りで `sudo reboot` してください。

修正がまだ出ていない脆弱性は、Actions の「cve/debian-pc」ワークフローが毎日調べます。CI のコンテナに定義どおりにパッケージを入れて Debian Security Tracker と照らし合わせ、未修正の CVE を Debian の判断（未評価・修正待ち、軽微、影響なし）で分けてジョブの概要に出し、前日から増減があれば Discord に通知します。それぞれに CVSS の深刻度と基本値、CISA が悪用を確認しているか（KEV）を CVE の記録（CVEProject/cvelistV5）から添え、深刻なものから並べます（Webhook の URL は環境 `discord` のシークレット `DISCORD_WEBHOOK_URL`。環境の Deployment branches を `main` だけに限ってください）。カーネル、NVIDIA ドライバー、ファームウェアはコンテナに入らないので対象外です。カーネルは件数だけを出します。実機のカーネルが最新か（再起動されているか）は、[アラート](#アラート)の「再起動待ち」で確かめます。

Claude Code（公式 apt リポジトリの stable チャンネル）、mise、Tailscale の更新も、同じ仕組みで毎日自動で適用します。NVIDIA ドライバーは自動更新の対象外で、ブランチを `bootstrap.sh` の `nvidia-driver-pinning-*` で固定しています。カーネルが更新されたときは DKMS が同じ鍵でモジュールを作り直すので、MOK の登録はやり直す必要がありません。ttyd、llama.cpp、監視のツール、ゲートウェイ、webfetch、tmux-viewer のバージョンは `tools.conf` で固定していて、Renovate の更新 PR を `main` にマージしたあと、次の「このリポジトリの変更」の手順で反映します。

### このリポジトリの変更（手動）
`main` にマージしただけでは PC は変わりません。PC に反映するには、管理者が次を実行します。
```bash
ssh -t agent-box sudo /opt/agent-env/envs/debian-pc/apply.sh
```
反映するコミットの SHA、コミット一覧、差分が表示されます。内容を確認して `yes` と入力した場合だけ、そのコミットに更新して bootstrap を実行します。新しいコミットがない場合も、`yes` と入力すれば bootstrap を再実行できます。

次の場合は、何も変更せずに終了します。
- `yes` 以外を入力した
- 端末がない（`ssh` に `-t` を付けていない、cron から実行した など）
- 初回セットアップが完了していない
- 別の `apply.sh` が実行中である
- `/opt/agent-env` に未コミットの変更がある、または `main` 以外のブランチになっている
- PC のコミットが `main` の履歴に含まれていない

実行結果（反映前後の SHA、実行したユーザー、bootstrap の出力と結果）は `/var/log/agent-env/apply.log` に記録されます。履歴は `grep -E ' (START|OK|NG) ' /var/log/agent-env/apply.log` で確認できます。

bootstrap が失敗した場合、変更は自動では元に戻りません。PC は失敗したコミットのままになるので、修正（または revert）を `main` にマージしてから、もう一度 `apply.sh` を実行してください。ネットワーク障害などの一時的な失敗であれば、そのまま再実行すれば直ります。

`main` にはブランチ保護を設定し、CI の成功をマージの条件にしておいてください。

### 初回セットアップが失敗し続ける場合
原因の修正を `main` にマージしてから、次を実行します。
```bash
ssh -t agent-box 'sudo systemctl stop agent-env-firstboot && sudo git -C /opt/agent-env pull --ff-only origin main && sudo systemctl start agent-env-firstboot'
```

### Debian のバージョン
ベースにする Debian ISO のバージョンは `envs/debian-pc/iso.conf` で固定しています。新しいポイントリリースが出ると Renovate が更新の PR を作ります。この PR は自動ではマージされないので、ハッシュを [Debian の署名付き SHA256SUMS](https://www.debian.org/CD/verify) で確認してからマージしてください。
