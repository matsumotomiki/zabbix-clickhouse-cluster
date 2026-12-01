# zabbix-clickhouse-cluster

Zabbix 8.0 のヒストリを ClickHouse クラスタ(2シャード × 2レプリカ)に保存する構成を、Docker Compose で手元に再現するためのサンプルです。

`docker compose up` だけで、ClickHouse クラスタの起動、Zabbix 用テーブルの作成、Zabbix の起動までが終わります。ヒストリは3年保持・月単位パーティションの設定で作られます。

検証用の構成です。本番でそのまま使うことは想定していません。

## 構成

```
Zabbix server / Web ──HTTP──> HAProxy ──┬─> ch1 ┐ シャード1
        │                               ├─> ch2 ┘
        │                               ├─> ch3 ┐ シャード2
        └─> PostgreSQL                  └─> ch4 ┘
            (設定・イベント)                 ClickHouse Keeper × 3
```

| サービス | 役割 |
|---|---|
| `ch1`〜`ch4` | ClickHouse。クラスタ名は `zabbix_cluster` |
| `keeper1`〜`keeper3` | ClickHouse Keeper。レプリカ間の同期を調整する |
| `ch-lb` | HAProxy。Zabbix が接続する唯一の ClickHouse の URL になる |
| `clickhouse-init` | 初回だけ動く。データベース、ユーザー、ヒストリのテーブルを作る |
| `postgres` | Zabbix の設定とイベントを保存する |
| `zabbix-server`、`zabbix-web` | Zabbix 8.0 |

確認したバージョンは、Zabbix 8.0.0、ClickHouse 26.8、HAProxy 3.0、PostgreSQL 17 です。

## 使い方

メモリは Docker に 6GB 以上割り当ててください。

```bash
cp .env.example .env    # パスワードを書き換える
docker compose up -d --build
```

初回は Zabbix の初期化に1〜2分かかります。起動したら、次の URL を開きます。

| 対象 | URL | ユーザー / パスワード |
|---|---|---|
| Zabbix の画面 | http://localhost:8080 | `Admin` / `zabbix` |
| ClickHouse(HAProxy 経由) | http://localhost:8123 | `zabbix` / `.env` の `ZABBIX_CH_PASSWORD` |

ポートは `.env` の `ZABBIX_WEB_PORT` と `CLICKHOUSE_LB_PORT` で変えられます。

停止と削除は次のとおりです。

```bash
docker compose down       # 停止(データは残る)
docker compose down -v    # 停止して、データも削除する
```

## 動作確認

Zabbix server が ClickHouse に接続できていると、ログに ClickHouse のバージョンが出ます。

```bash
docker compose logs zabbix-server | grep "history provider"
# history provider "clickhouse" version "26.8.51.4"
```

数分待ってから、データが入っていることを確認します。

```bash
source .env

# シャードごとの行数とアイテム数
docker compose exec ch1 clickhouse-client --password "$CLICKHOUSE_ADMIN_PASSWORD" -q "
  SELECT _shard_num AS shard, count() AS rows, uniqExact(itemid) AS items
  FROM zabbix.history GROUP BY shard ORDER BY shard"

# ノードごとの行数(同じシャードの2台は同じ値になる)
docker compose exec ch1 clickhouse-client --password "$CLICKHOUSE_ADMIN_PASSWORD" -q "
  SELECT hostName() AS node, count() AS rows
  FROM clusterAllReplicas('zabbix_cluster', zabbix.history_local)
  GROUP BY node ORDER BY node"
```

ノード障害を試すには、1台止めてみます。Zabbix の書き込みと読み取りは続き、起動し直すと止まっていた間のデータが同期されます。

```bash
docker compose stop ch1
docker compose start ch1
```

## 仕組み

### クラスタの定義

[`clickhouse/cluster.xml`](clickhouse/cluster.xml) を4台すべてに配っています。シャードとレプリカの番号(マクロ)だけは、`docker-compose.yml` の環境変数 `CH_SHARD` と `CH_REPLICA` でノードごとに変えています。

`internal_replication` は Zabbix が必須としている設定です。これがないと、書き込んだデータが重複します。

### テーブルの作成

[`init/init-clickhouse.sh`](init/init-clickhouse.sh) が、Zabbix に付属する `history_all.sh` を次のオプションで実行します。

```bash
history_all.sh \
  --server http://ch1:8123 \
  --db zabbix --user zabbix --password "$ZABBIX_CH_PASSWORD" \
  --engine "ReplicatedMergeTree()" \
  --cluster zabbix_cluster \
  --ttl 94608000 \
  --partition toYYYYMM
```

これで、全ノードに次の2種類のテーブルが6組できます。

| テーブル | 役割 |
|---|---|
| `zabbix.history_local` など | 実データを持つ。レプリカ間で複製される |
| `zabbix.history` など | Distributed テーブル。Zabbix はこちらを読み書きする |

`history_all.sh` は bash と curl を必要としますが、Alpine 版の Zabbix server イメージには curl がありません。そのため、[`init/Dockerfile`](init/Dockerfile) で curl を足したイメージを作っています。スクリプト自体はイメージに入っているものをそのまま使っていて、このリポジトリには含めていません。

### 保持期間とパーティション

`.env` の次の2つで決まります。

| 変数 | 既定値 | 意味 |
|---|---|---|
| `HISTORY_TTL_SECONDS` | `94608000` | 保持期間。3年 |
| `HISTORY_PARTITION` | `toYYYYMM` | パーティションの単位。月 |

Zabbix の既定は31日保持・日単位パーティションです。保持期間だけを延ばすとパーティションの数が増えすぎるので、月単位にしています。

この2つは、テーブルを最初に作るときにだけ使われます。パーティションは後から変更できません。保持期間は、次のように後から変えられます。

```sql
ALTER TABLE zabbix.history_local ON CLUSTER zabbix_cluster
  MODIFY TTL clock_ns + toIntervalSecond(94608000);
```

### Zabbix の設定

Zabbix server は環境変数 `ZBX_HISTORYPROVIDER_0`、Web は `ZBX_HISTORYPROVIDERS` で ClickHouse の接続先を指定しています。どちらも URL は HAProxy(`http://ch-lb:8123`)です。

## ノードを追加する

運用中のクラスタにノードを足す例を [`examples/add-nodes/`](examples/add-nodes/) に置いています。次の3台を追加します。

| ノード | 追加先 |
|---|---|
| `ch5` | シャード1の3台目のレプリカ |
| `ch6`、`ch7` | 新しいシャード3 |

```bash
./examples/add-nodes/add-nodes.sh
```

スクリプトは次の順に進みます。

1. 新しいノードを、追加後のクラスタ定義で起動する
2. 既存ノードからテーブル定義を UUID 付きで書き出し、新しいノードに同じテーブルを作る
3. 既存ノードのクラスタ定義を更新する(再起動は不要)
4. HAProxy に新しいノードを追加する

`history_all.sh` は、テーブルがすでにあると失敗するので、ノード追加には使えません。また、レプリカ同士は Keeper 上のパス(`/clickhouse/tables/{uuid}/{shard}`)で互いを見つけるので、新しいノードのテーブルは既存ノードと同じ UUID で作る必要があります。そのための SQL が [`export-ddl-with-uuid.sql`](examples/add-nodes/export-ddl-with-uuid.sql) です。

シャードを追加した場合、次の点に注意してください。

- 既存のデータは移動しません。新しいシャードには、追加後のデータだけが入ります。
- アイテムの保存先は `itemid` のハッシュ値とシャード数で決まるので、シャード数が変わると、多くのアイテムの保存先が変わります。Zabbix は既定で全シャードに問い合わせるので、古いデータもそのまま読めます。
- `optimize_skip_unused_shards=1` を有効にしている場合は、シャード数を変えると古いデータが返らなくなります。

スクリプトは `clickhouse/cluster.xml` と `haproxy/haproxy.cfg` を書き換えます。元の構成に戻すには、環境を削除してからファイルを戻します。

```bash
docker compose -f docker-compose.yml -f examples/add-nodes/docker-compose.add-nodes.yml down -v
git checkout clickhouse/cluster.xml haproxy/haproxy.cfg
```

## 制限事項

Zabbix 8.0 の ClickHouse 対応には、次の制限があります。

- ClickHouse に保存されるのはヒストリだけです。設定とイベントは PostgreSQL に残ります。
- トレンドは作られません。長期のグラフも、ヒストリの生データから集計されます。
- ハウスキーパーは ClickHouse のデータを削除しません。保持期間は ClickHouse の TTL で管理します。
- バイナリ型のアイテムは保存できません。
- Zabbix プロキシのヒストリ保存先には使えません。

このサンプル自体にも、次の制限があります。

- すべてのコンテナが1台のホストで動くので、ホストの障害には耐えられません。
- HAProxy は1台で、冗長化していません。
- 通信は暗号化していません。

## 参考

- [Zabbix 8.0 ドキュメント: ClickHouse setup](https://www.zabbix.com/documentation/8.0/en/manual/appendix/install/clickhouse_setup)
- [ClickHouse Docs: ClickHouse Keeper](https://clickhouse.com/docs/guides/oss/deployment-and-scaling/keeper)
- [ClickHouse Docs: Table shards and replicas](https://clickhouse.com/docs/guides/oss/deployment-and-scaling/shards)

## ライセンス

[MIT License](LICENSE)
