# スポット粒度設計

> 引継ぎ書 §4 / §8「最優先タスク1」に対する設計。
> 対象範囲：スポット同定アルゴリズム、方位セクター、粒度バージョニング、再計算ジョブ、テーブル設計。
> 対応するDDLは [`db/migrations/`](../db/migrations/) にある。

---

## 0. この設計が守る不変条件

先に結論から。以下3点を破らない限り、粒度定義は後からいくらでも変えられる。

| # | 不変条件 | 破ると起きること |
|---|---|---|
| **I-1** | **投稿テーブルは「観測事実」だけを持つ。スポットIDを持たない** | 粒度変更のたびに投稿テーブルをUPDATEすることになり、履歴が消えて再現性が失われる |
| **I-2** | **投稿とスポットの紐付けは `(post_id, grain_version_id)` の交差テーブルに置く** | 旧粒度と新粒度を同時に保持できず、再計算がダウンタイム付きの一発勝負になる |
| **I-3** | **希少性スコア・ランキングも `grain_version_id` を持つ** | 引継ぎ書 §4「粒度定義を変更すると過去の希少性スコアが全て変わる」がそのまま事故になる |

つまり **粒度変更 = 新しい `grain_version` で全件を別レコードとして再計算し、最後にアクティブポインタを差し替える（Blue-Green）**。既存行は一切書き換えない。

```
posts (不変の観測事実)
  └─ post_spot_assignment (post_id, grain_version_id) → spots
       └─ post_rarity_scores (post_id, grain_version_id)
            └─ ranking_entries (grain_version_id)
                      ▲
        spot_grain_versions.status = 'active' が指す1本だけを配信に使う
```

---

## 1. スポット同定アルゴリズム

引継ぎ書のハイブリッド案（H3 + POI + DBSCAN昇格）を、**実行順序と競合解決まで確定**させたもの。

### 1.1 前提となるパラメータ（`spot_grain_versions` に格納）

| パラメータ | 既定値 | 根拠 |
|---|---|---|
| `h3_resolution` | **9** | 平均六角形面積 0.1053 km² / 平均辺長 **200.8m**。展望台1つ〜駐車場+遊歩道程度が1セルに収まる |
| `snap_radius_m` | **120** | 既存スポットへの吸着半径。res9の辺長より十分短くし、隣接セルの正規スポットに吸い寄せられるようにする |
| `poi_match_radius_m` | **150** | `poi_reference`（自前のOSM抽出）を近傍検索する半径。§10 |
| `bearing_sector_count` | **8** | 45度刻み |
| `dbscan_eps_m` | **80** | 昇格クラスタの密度基準 |
| `dbscan_min_points` | **5** | 同上。「同じ場所で5回以上撮られた」を独自スポットの閾値とする |
| `dbscan_min_users` | **3** | 1人の連投でスポットが生えるのを防ぐ |
| `gps_accuracy_reject_m` | **100** | これより粗い測位は「初」判定から除外（§3.3） |

### 1.2 解決フロー（投稿1件あたり）

```
入力: (lat, lon, gps_accuracy_m, bearing_deg?, captured_at, user_id)
      grain_version = 対象の粒度バージョン

1. cell    := h3.latLngToCell(lat, lon, grain.h3_resolution)
2. ring    := h3.gridDisk(cell, 1)                    // 自セル + 隣接6セル
3. cands   := spots WHERE grain_version_id = grain.id
                      AND h3_index = ANY(ring)
                      AND kind IN ('poi', 'cluster')  // 命名済みの「正規」スポットのみ

4. IF cands 内に centroid までの距離 <= grain.snap_radius_m のものがある
       → 最近傍に bind。 kind は据え置き。            [SNAP]
       → 終了

5. poi := find_scenic_poi(lat, lon, radius = grain.poi_match_radius_m,
                            extract_version)          // 自前の poi_reference。外部APIではない
   IF poi が見つかる
       → spots に upsert (kind='poi', external_id='node/123', display_name=poi.name)
       → bind                                          [POI]
       → 終了

6. → cell そのものを暫定スポットとして upsert (kind='h3_cell', display_name=NULL)
   → bind                                              [CELL]
```

**手順4が引継ぎ書§4の「セル境界で同一展望台が分割される」への回答**。セル所属で決めるのではなく、**セルは候補を引くためのインデックスとしてだけ使い、最終判定は正規スポット重心からの実距離で行う**。res9セルの境界に立っている展望台でも、先に登録された1つのスポットに全投稿が吸着する。

**手順5のカテゴリフィルタは必須**。無条件POIマッチをすると、峠の絶景ポイントがすぐ隣のコンビニや自販機のPOI名を継承する。採用カテゴリは概ね以下（OSMタグとの対応は [docs/06 §4.4](06-adr-poi-source.md)）:

```
SCENIC_CATEGORIES =
  展望台/ビューポイント, 公園・庭園, 山・峠・岬, 湖沼・滝・海岸,
  神社仏閣・城郭, 橋梁, 灯台, 展望タワー, キャンプ場, 道の駅(展望併設)
```

一致しなければ手順6に落とす。**「無名の絶景を拾えない」問題は、POIで拾わずCELL→昇格ルートで拾う**（§1.3）。

> **手順5は ADR-001 で置き換わった（§10）。** 元は Azure Maps の POI 検索を呼ぶ設計だったが、
> 規約上キャッシュを永続できず §4.3 の再計算が成立しないため、自前に取り込んだ
> OSM抽出を PostGIS で近傍検索する方式にした。
>
> **実装**: `core/spots.py`（解決フロー全体）/ `core/clusters.py`（§1.3 の昇格）。
> 入口は `worker/resolve.py` と `jobs/promote_clusters.py`。

### 1.3 CELL → 独自スポット昇格（DBSCAN）

`kind='h3_cell'` の暫定スポットは、投稿が溜まった時点で夜間バッチが精査する。

```
対象: kind='h3_cell' AND post_count >= dbscan_min_points AND promoted_at IS NULL

1. そのセル + 隣接セルに属する投稿の座標を集める
   （gps_accuracy_m <= gps_accuracy_reject_m のものだけ）
2. DBSCAN(eps = 80m, minPts = 5) を Haversine 距離で実行
3. 得られたクラスタのうち distinct(user_id) >= dbscan_min_users のものを
   kind='cluster' の新スポットに昇格。centroid = クラスタ重心
4. そのクラスタに含まれる投稿の post_spot_assignment を新スポットへ張り替える
   （同一 grain_version 内の張り替えなので、希少性の再計算対象になる → §4.3）
5. ノイズ点は h3_cell スポットに残す
6. 昇格したスポットの最多投稿者に「命名権」通知を出す
   → 命名されるまで display_name は逆ジオコーディングの暫定名
```

昇格スポットは手順4の[SNAP]候補になるため、**以後その場所の投稿はセル境界に関係なく同じスポットに集まる**。

#### 実装（`core/clusters.py` / `jobs/promote_clusters.py`）

| 論点 | 決めたこと |
|---|---|
| 距離の測り方 | 近傍判定は PostGIS の `ST_DWithin`（geography）。球面近似ではなく測地線距離になり、GiST索引も効く。DBSCAN 本体（コア点判定と拡張）だけ Python |
| 依存 | numpy / scikit-learn を入れない。密度計算をDB側に寄せてあるので不要。バッチ1本のためにイメージを重くしない |
| `minPts` | **自分自身を含めた**点数。「同じ場所で5回以上撮られた」をそのまま数える |
| 境界点の扱い | コア点からのみ到達可能性を伝播する。緩めるとまばらな点が数珠つなぎになり、峠一帯が1スポットになる |
| 昇格スポットの永続ID | 同一粒度では `spots (grain_version_id, identity_id)` が一意なので、**必ず新しい identity を発行する**（元セルのものは使えない） |
| 元セルとの関係 | `spot_lineage` に `split` として残す。元セルが空になった場合だけ `merge` にして旧 slug を昇格スポットへ向ける（配布済みの「この付近」URLを死なせない） |
| `promoted_at` | **昇格が起きたセルにだけ印を付ける。** クラスタが立たなかったセルは印を付けず、投稿が増えてから再評価する |

**張り替えた投稿の希少性②は古いままになる。** 同一粒度バージョン内でスポットが変わるので、
`post_rarity_scores` と `spot_facet_stats` が実態とずれる。バッチは対象件数を出力するだけで、
再計算は行わない（§4.3 / T-21 の担当）。**黙って進めないこと。**

**既に昇格したセルは再評価しない。** 上の対象条件（`promoted_at IS NULL`）どおりだが、
投稿が増え続けるセルで2つ目のクラスタが立っても拾えない。実データを見てから見直す。

### 1.4 命名の扱い

| kind | display_name | 表示 |
|---|---|---|
| `poi` | POI名をそのまま継承 | 「◯◯展望台」 |
| `cluster` | ユーザー命名（未命名時は逆ジオコーディングの暫定名） | 「△△の桜並木」/「◯◯町 付近」 |
| `h3_cell` | NULL | 「この付近」（ランキング対象には入るが名前を出さない） |

命名は `spot_name_proposals` に提案を溜め、同一スポットで3票集まったものを採用する（荒らし対策）。MVPでは最多投稿者の命名を即採用でよい。

---

## 2. 方位セクター

引継ぎ書§4「同じ展望台でも北を向くか南を向くかで全く別の景色」への実装。

### 2.1 定義

EXIF `GPSImgDirection`（+ `GPSImgDirectionRef`）から真北基準の方位角を取り、8セクターに割る。**セクター境界ではなく中心が主要8方位に来るようにオフセットする**。

```
sector = floor((((bearing_deg + 22.5) mod 360) / 45))   // 0..7
0=N(337.5–22.5), 1=NE, 2=E, 3=SE, 4=S, 5=SW, 6=W, 7=NW
```

磁北基準しか取れない端末向けに、`GPSImgDirectionRef='M'` の場合は撮影地の偏角（日本は概ね西偏6〜9度）で補正する。MVPでは補正なし・`bearing_source='magnetic'` を記録しておき、後から一括補正できるようにする。

### 2.2 取得できない場合（重要）

Androidの一部機種・スクリーンショット・編集アプリ経由では `GPSImgDirection` が落ちる。**方位不明は独立したバケット `sector = NULL` として扱い、8セクターのどれにも混ぜない。**

そして **方位不明の投稿には「初」ボーナスを与えない**（§3.3）。方位を消せば全方位で「初」を取れる、という自明な抜け道を塞ぐため。

### 2.3 スポットごとの有効/無効

方位分割が意味を持つのは「一点から複数方向を見渡す」スポットだけ。海岸線や1本道の展望台では方位が実質固定になり、分割しても椅子が増えない代わりに希少性が水増しされる。

`spots.bearing_split_enabled`（既定 true）を持たせ、**投稿が20件を超えた時点で方位の分散を評価し、円周分散が閾値未満なら false に落とす**バッチを回す。false のスポットでは全投稿を `sector = NULL` 相当の単一バケットに寄せる。

---

## 3. ファセット（「1位の椅子」の単位）

引継ぎ書§1「スポット別 × 天候別 × 時間帯別 × 季節別に枠を切る」の実体。

### 3.1 ファセットキー

```
facet = (grain_version_id, spot_id, bearing_sector, weather, timeslot, season)
```

| 次元 | 値 | 決め方 |
|---|---|---|
| `bearing_sector` | 0–7 / NULL | §2 |
| `weather` | clear, cloudy, rain, snow, fog | 撮影地・撮影時刻の気象APIを逆引き（後述） |
| `timeslot` | dawn, morning, noon, golden, dusk, night | 撮影地の日出・日没時刻からの相対で決める（固定時刻ではない） |
| `season` | spring, summer, autumn, winter | 月ベース（3–5/6–8/9–11/12–2） |

**`timeslot` を固定時刻で切ってはいけない。** 「朝焼け部門」は夏と冬で2時間ずれる。日出時刻 `sunrise` を基準に:

```
dawn   : [sunrise - 60min, sunrise)
morning: [sunrise, sunrise + 120min)
golden : [sunset - 60min, sunset)      ※ dawn/golden が優先
dusk   : [sunset, sunset + 45min)
night  : [sunset + 45min, sunrise - 60min)
noon   : それ以外
```

`weather` は撮影時刻が過去なので予報ではなく実況/履歴を引く。Azure Maps Weather の `Get Daily Historical Actuals` 等で撮影地・撮影日の実績を取り、取得できなければ `weather = NULL`（= 天候不明バケット、「初」ボーナス対象外）。

### 3.2 椅子の総数感覚

1スポットあたり最大 8方位 × 5天候 × 6時間帯 × 4季節 = **960ファセット**。これは多すぎる。**ランキングとして配信するのは「投稿が5件以上あるファセット」に限定する**（`ranking_entries` 生成時にフィルタ）。1件しかないファセットで1位を出すと引継ぎ書§4の「点数インフレ→無価値化」そのものになる。

一方 **希少性の「初」判定はフルの960空間で行ってよい**。こちらは順位ではなく一過性のボーナスなので、インフレしない（§3.3の逓減で吸収される）。

### 3.3 「初」ボーナスの発行条件

以下を **すべて** 満たすときのみ `first_combination` ボーナスを出す。

- `gps_accuracy_m <= 100`
- `bearing_sector IS NOT NULL`（方位不明では出さない）
- `weather IS NOT NULL`（天候不明では出さない）
- EXIF撮影時刻と投稿位置の整合チェック（引継ぎ書§5）を通過している
- 同一ユーザーが同一スポットで直近24時間以内に「初」を取っていない
- `trust_score` が通常帯である（docs/04 §6 SEC-TRUST-02。`0011` で追加）

最後から2番目の条件は、1人が同じ峠で方位を変えて8連投すると8回「初」が出る、という一番踏まれやすい抜け道を塞ぐもの。

**実装**: `is_first_bonus_eligible(post_id, grain_version_id)`（`0012`）。この戻り値を `record_facet_post` の `p_eligible` に渡す。ここを経由せずに `true` を組み立てると条件が全部外れるので、ingest 実装（T-13）では必ずこの関数を呼ぶこと。落ちた理由は `first_bonus_eligibility()` が jsonb で返すので、ユーザーへの説明にそのまま使える。

**チェックが未実施なら「通過」扱いにしない。** `v_post_integrity.spoofing_clean` は未実施を `true` に倒すのでこの判定には使わない。信頼度も同じで、`post_trust_scores` に行が無い投稿は資格なしとする。どちらも、チェックを走らせない経路を作るだけで条件が外れてしまうため。

---

## 4. 粒度バージョニングと再計算

### 4.1 バージョンのライフサイクル

```
draft ──► shadow ──► active ──► deprecated ──► (archived)
  │         │           │
  │         │           └─ 配信で使う唯一のバージョン
  │         └─ 全件再計算が走っている / 完了して検証中。書き込みは新旧両方に行う
  └─ パラメータだけ入っていて計算は未着手
```

`spot_grain_versions.status` に `active` は**部分ユニークインデックスで1行だけ**に制約する（DDL参照）。

### 4.2 移行手順（Blue-Green）

1. 新パラメータで `spot_grain_versions` に `draft` 行を作る
2. `shadow` に上げる。**この瞬間から、新規投稿の取り込みは active と shadow の両方に assignment を書く**（デュアルライト）
3. 再計算ジョブが過去分を古い順に埋める（§4.3）
4. 差分レポートを見て検証：
   - スポット総数、`kind` 別内訳
   - 1スポットあたり投稿数の分布（p50 / p90 / max）
   - **「初」ボーナス発行数の総和**（これが跳ね上がる粒度は細かすぎる）
   - 投稿数5件以上ファセット数（＝実際に配信される椅子の数。`v_grain_health.servable_facet_count`）
     —— **非公開（`hidden`）は母数から外す**（`0019`）。外さないと、実際に配信される椅子は
     `rebuild_ranking_entries` が `published` から数えた facet なので**この指標だけが上振れし、
     粒度の採否判断がずれる**
5. 問題なければトランザクション内で `active` → `deprecated`、`shadow` → `active`
6. 旧バージョンの行は残す。ロールバックはポインタを戻すだけ

手順3で対象バージョンを取り違えても配信中のスポットが動かないよう、`upsert_spot_with_identity()` は **`active` / `deprecated` では既存実体の重心と `h3_index` を書き換えない**（`0013`）。新規スポットの作成はどの status でも通す——通常の取り込み（§1.2 の [POI] / [CELL]）は active に対して走るため、ここを止めると ingest が動かなくなる。配信中に許すのは、未命名の実体に名前を埋めることだけ（§1.4 の命名フロー）。

例外ではなく「動かさずに既存の実体を返す」にしているのは、取り込みが投稿ごとのホットパスで、再試行のたびに落ちると1件の失敗が投稿全体の失敗になるため。取り違え自体は `v_grain_health` の実体数の差で見つける。

**ユーザーに見えているスコアが移行の瞬間に変わる**点は避けられない。表示ポリシー（引継ぎ書§3）が相対指標のみなので絶対値のブレは見えにくいが、順位は動く。移行は週次リセットの直後に実施するのが被害が最も小さい。

### 4.3 再計算ジョブ

```
recalc(grain_version_id)          -- 実装: core/recalc.py / jobs/recalc_grain.py

  assign  : posts を id 昇順でバッチ処理し、§1.2 の解決フローを適用
            → post_spot_assignment。カーソルは grain_recalc_runs に永続化
            ※ POI検索で外部APIは呼ばない。自前の poi_reference を読む（§10 / ADR-001）
              ランの開始時点の poi_extract_version を焼き付ける
  promote : §1.3 の DBSCAN 昇格を全セルに対して実行
  lineage : split を確定させる（§8.3）。**全件揃わないと判定できない**
  rarity  : spot_facet_stats を作り直しながら post_rarity_scores を再計算
  ranking : ranking_entries を再生成
```

**フェーズの順序に意味がある。**

- `promote` は紐付けを張り替えるので、必ず `rarity` より前。逆にすると張り替え前の
  スポットで計算した②が残る
- `lineage` と `rarity` を assign から分けてあるのは、split は投稿の分布を、
  「初」判定は撮影時刻順の逐次処理を必要とし、**どちらも1件ずつの処理では確定できない**ため

**対象は draft / shadow のみ。** 配信中のバージョンを作り直す操作は
`grain_recalc_runs` のトリガで拒否する（§4.2 の Blue-Green を強制するため）。
ただし `rarity` だけは配信中にも当てられる —— DBSCAN昇格（§1.3）が紐付けを
張り替えた後の②を直す経路で、スポットは動かさないため。

**冪等性が要件**。ジョブは途中で落ちる前提で、`ON CONFLICT (post_id, grain_version_id) DO UPDATE` と カーソル永続化で再開可能にする。

**①AIスコアは再計算対象外**（粒度に依存しないため）。③コミュニティ加点も投票結果そのものは不変だが、**ファセットが変わると相対順位が変わる**ため、Eloレーティングからのマッピングだけは再計算する。

### 4.4 コスト見積もり（100万投稿時点）

| 工程 | 見積 | 備考 |
|---|---|---|
| 解決フロー（H3 + 近傍検索） | 約1〜2時間 | 5000件バッチ × 200バッチ、1件あたり2〜3ms |
| DBSCAN 昇格 | 約20分 | セル単位に分割すれば並列可 |
| 希少性再計算 | 約10分 | 純SQL |
| ランキング再生成 | 約5分 | |

Container Apps Job（4 vCPU）1本で回る規模。粒度変更は年に数回のイベントなので、専用の常設インフラは持たない。

---

## 5. テーブル設計

DDL全文は [`db/migrations/`](../db/migrations/)。ここでは意図だけ記す。

| テーブル | 役割 | 粒度依存 |
|---|---|---|
| `posts` | 観測事実（座標・方位・撮影時刻・Blobパス・pHash） | **なし（I-1）** |
| `spot_grain_versions` | 粒度定義とパラメータ、`status` | — |
| `spot_identity` | スポットの永続ID（slug・表示名・代表点）。§8 | **なし** |
| `spot_alias` | 旧URL・旧名・旧外部ID。§8 | なし |
| `spot_lineage` | 分割・統合の履歴。§8 | — |
| `spot_source` | 出自とライセンス条件（T-05 の置き場） | なし |
| `spots` | スポット実体（kind, centroid, h3_index, display_name, post_count） | **あり** |
| `ranking_facet_levels` | ランキングの粗さの階段の定義。§9 | なし |
| `grain_recalc_runs` | 再計算のフェーズとカーソル。§4.3 | **あり** |
| `post_discovery_labels` | 順位が付かなかった投稿の発見表現。§9 | **あり** |
| `ranking_rebuild_queue` | 可視性が変わって再生成し直すべき (期間 × 粒度バージョン)。§9.5 | **あり** |
| `post_spot_assignment` | 投稿↔スポット + ファセットキー | **あり（I-2）** |
| `spot_facet_stats` | ファセット別の累計・初回投稿。**非公開は件数からも「初」の座からも外れる**（§1 末尾 / `0019`） | **あり** |
| `post_ai_scores` | ①（model_bundle_version 別） | なし |
| `post_rarity_scores` | ②（breakdown を jsonb で保持し説明可能に） | **あり（I-3）** |
| `post_community_scores` | ③（Elo + 確定時刻） | なし |
| `votes` | 2枚比較投票の生ログ | なし |
| `ranking_periods` / `ranking_entries` | 週次リセットの器 | **あり** |
| `post_integrity_checks` | 不正対策の判定結果（引継ぎ書§5） | なし |
| `poi_reference` | 自前に取り込んだ景観POI（OSM抽出）。§10 | なし（再計算で再利用） |
| `poi_extract_versions` | POI抽出のスナップショット。§10.3 | — |
| `spot_poi_cache` | 外部POI応答のキャッシュ。**MVPでは未使用**（ADR-001）。保持上限180日を CHECK 制約で強制 | なし |

### `spots` のカウンタが数える母数

`post_count` / `distinct_user_count` は紐付け（`post_spot_assignment`）を**数え直して**作る。
加算しないのは、同じ投稿を再解決しても二重に数えないため（§4.3 の冪等性）と、
DBSCAN昇格（§1.3）が投稿を別スポットへ張り替えても整合するため。

**非公開（`posts.status='hidden'`）の投稿は数えない**（`0016`）。この値は
希少性②の対数逓減の母数（`calc_rarity_score` の `p_spot_post_count`）と
§9.4 の `new_scenery` 判定に入るので、非公開にした投稿が残っていると
**他人のスポットに投稿を流し込むだけで、そのスポット全員の希少性を下げられる**。

一方 **進行中の投稿（`pending` 〜 `scored`）は数える**。これらは公開に向かう途中で、
除くと解決フローが紐付けた直後の数え直しが常に0件になり、公開のたびに値が飛ぶ。

数え直しの本体は `recount_spot_stats()` の1本だけ。`hidden` への出入りでトリガが呼ぶので、
再計算ジョブを待たずにカウンタが合う。

### `spot_facet_stats` の「初」の座も可視性に追従する

`0016` は `spots` 側しか直しておらず、**隣の `spot_facet_stats` は `posts.status` を
一切見ていなかった**（`0019` で補完）。`record_facet_post` は

```sql
first_post_id = COALESCE(s.first_post_id, EXCLUDED.first_post_id)
```

なので、**一度埋まった座は空かない**（`ON DELETE SET NULL` はあるが、非公開は削除ではない）。
攻撃者が1つのスポットの多数のファセット組み合わせで先に「初」を取り、その後 trust が落ちて
全投稿が `hidden` になると、**見えない投稿が椅子を永久に占有し、そのファセットの
`first_in_facet`（§9.2）は以後誰にも出ない。** 「1位の椅子を大量に用意する」「後発でも
発見者になれる」を直接潰す形の嫌がらせになる。

| 関数 | 効き方 |
|---|---|
| `release_facet_first(post_id)` | 非公開になった投稿が押さえている座を **NULL に戻す**。上の `COALESCE` に乗るので**次の適格な投稿が自動で座を取る** |
| `reclaim_facet_first(post_id)` | レビューで復帰したら、**空いているときだけ**座を返す。誤検知で「初」を永久に失わないため。座は1つしかないので、既に他の人が取っていたら奪い返さない |
| `recount_facet_stats_for_post(post_id)` | ファセットの件数も `spots` と同じ規則で数え直す（進行中は数え、`hidden` だけ外す）。§4.2 手順4 の `servable_facet_count` が上振れしないようにするため |

適格だった事実は `post_rarity_scores.breakdown` の `first_combination` が持つ。
`is_first_bonus_eligible()` を呼び直さないのは、**§3.3 の24時間ルールが
`spot_facet_stats.first_post_id` を読むため循環する**のと、trust 帯がまだ `held` のままでも
**レビューが明示的に公開を許可している**ため。

### なぜ H3インデックスをアプリ側で計算するか

Azure Database for PostgreSQL フレキシブルサーバーの対応拡張機能一覧に **`h3-pg` は含まれていない**（PostGIS 3.6.1、pg_cron、pg_partman 等は利用可）。したがって:

- H3インデックスは **アプリ層（`h3-py` / `h3-js`）で計算し、`bigint` として保存**する
- 近傍検索は `h3_index = ANY(...)` の btree索引 + PostGIS の `ST_DWithin`（GiST索引）の併用
- 将来 `h3-pg` が来ても、カラムの型と値はそのままなので移行コストはゼロ

出典: [対応拡張機能一覧](https://learn.microsoft.com/azure/postgresql/extensions/concepts-extensions-by-engine)

---

## 6. 失敗モードと検知

引継ぎ書§4の失敗モードを、**運用中に自動検知できる指標**に落としたもの。

| 失敗モード | 監視指標 | アラート閾値（初期値） |
|---|---|---|
| 細かすぎる | 1スポットあたり投稿数の中央値 | **< 3** |
| 細かすぎる | 全投稿に占める「初」ボーナス発行率 | **> 25%** |
| 細かすぎる | 投稿数1件のスポットの比率 | **> 60%** |
| 粗すぎる | 1スポットあたり投稿数の p99 | **> 5000** |
| 粗すぎる | 1スポット内スコア分散 | 上位10スポットで平均の2倍超 |
| POI誤継承 | `kind='poi'` かつ SCENIC_CATEGORIES 外の名前比率 | **> 5%** |

これらは週次でダッシュボードに出す。**閾値を割ったら粒度変更を検討する** —— そのときに §4 のバージョニングが効く。

---

## 7. 未決定のまま残した点

### H3の解像度別統計（v4 公式値）

引継ぎ書§4の「一辺65〜175m程度」は **H3 3.x 時代の旧テーブルの値**であり、現行の v4 公式値とは異なる。
設計・実装では以下を使うこと。出典: [H3 Tables of Cell Statistics](https://h3geo.org/docs/core-library/restable/)

| 解像度 | 平均六角形面積 | 平均辺長 |
|---|---|---|
| 8 | 0.7373 km² | 531.4 m |
| **9** | **0.1053 km²** | **200.8 m** |
| 10 | 0.01505 km² | 75.9 m |
| 11 | 0.002150 km² | 28.7 m |

| 論点 | 現状 | 判断に必要なもの |
|---|---|---|
| `h3_resolution` を 9 と 10 のどちらにするか | **9 で開始** | 実データ200〜500件。§6の指標で判断できる |
| 方位セクター 8 分割 vs 4 分割 | **8 で開始**、`bearing_split_enabled` で個別無効化 | 実際に方位が取れる端末の比率。5割を切るなら4分割に落とす |
| 天候の取得元 | Azure Maps Weather（履歴実況） | 課金と日本の粒度。代替は気象庁アメダスの直近データ |
| 命名の承認フロー | 3票で採用 | 荒らし発生率次第。MVPは最多投稿者の即採用 |

---

## 8. スポットの永続IDと系譜（T-01 / レビュー B-01）

### 8.1 問題

§4 の設計は「粒度を変えたら `spots` を新しいバージョンで作り直す」。ここまでは正しいが、**`spots.id` がスポットのアイデンティティを兼ねている**ため、粒度を変えると次が全部切れる。

- スポット詳細ページのURL（ブックマークも共有リンクも死ぬ）
- 「先週◯◯展望台で1位」の称号（`ranking_entries.spot_id` が旧実体を指したまま孤立する）
- ユーザーの「訪問したスポット」履歴

粒度変更は年に数回のイベントとして設計してあるので、そのたびに外部リンクが死ぬのは許容できない。

### 8.2 二層に分ける

```
spot_identity  ← URL・称号・訪問履歴はここを指す。粒度に依存しない。作り直さない
     │ 1
     │
     │ N        1つの identity につき、1粒度バージョンあたり実体は1つ（一意制約）
     ▼
   spots        ← 粒度バージョンごとの実体。従来どおり作り直してよい
```

不変条件 I-1〜I-3（§0）はそのまま維持される。`spot_identity` は**新しい軸を足すもので、`posts` に `spot_id` を戻すものではない**。

| テーブル | 持つもの |
|---|---|
| `spot_identity` | `slug`（不変のURLキー）、`canonical_name`、`representative_point`、`status`、`merged_into` |
| `spot_alias` | 旧slug・旧表示名・旧外部ID。`(alias_kind, alias_value)` で一意 |
| `spot_lineage` | `create` / `carry_over` / `split` / `merge` と、親の投稿のうち子に流れた割合 |
| `spot_source` | POI提供元とライセンス条件（キャッシュ可否・保持期間・帰属表示） |

### 8.3 粒度変更時に系譜をどう決めるか

再計算ジョブ（§4.3）の手順2で、解決フローが新しいスポットを作るたびに「これは旧粒度のどのスポットの続きか」を決める。

```
旧粒度の active な spots のうち、新スポットの重心から snap_radius_m 以内にあるものを候補にする

  候補0件            → create      新しい identity を発行
  候補1件            → carry_over  その identity を引き継ぐ（slug も称号もそのまま）
  候補1件・投稿が分裂 → split       最大シェアの子が identity を継ぎ、残りは新規発行
  候補2件以上        → merge       投稿数が最大の親の identity に寄せ、他は merged にする
```

`split` で `slug` を継ぐのを「最大シェアの子」に固定しているのは、機械的に一意に決まる規則が要るため。人手で決める余地を残すと粒度変更が止まる。

**実装では距離判定より先に「その投稿が旧粒度でどのスポットに属していたか」を見る**（`core/spots.py`）。
上の擬似コードは重心間の距離で書いてあるが、暫定セルスポット（`kind='h3_cell'`）の重心は
グリッド由来の人工物で、**解像度が変わると同じ場所でも100m近くずれる**（res9 と res10 のセル中心）。
距離だけで判定すると、同じ場所なのに `carry_over` を取り逃して identity を作り直し、
URLと称号が切れる。`post_spot_assignment` を引けば厳密に決まるので、そちらを一次情報にした。
距離判定は投稿の文脈が無い経路のフォールバックとして残してある。

`merge` された側の `slug` は `spot_alias` に移り、`resolve_spot_slug()` が統合先まで辿る。**旧URLは 301 で生き続ける。**

**親を引き継げるのは1つの実体だけ。** 同一粒度では `spots (grain_version_id, identity_id)` が一意なので、同じ親を2つの実体が引き継ごうとすると、後から来た方が `upsert_spot_with_identity` の `ON CONFLICT` に当たり、**離れた2地点が黙って1つのスポットに潰れて重心が動く**。実装（`core/spots.py` の `_claim_identity`）は、親が既に引き継がれていたら新しい identity を発行して `split` として記録する。**粒度を細かくする再計算でしか出ないので、通常の取り込みでは気づけない。**

### 8.4 称号の連続性

`ranking_entries` に `spot_identity_id` を持たせた。称号は `v_spot_titles`（1位のみを返す公開ビュー）から引く。

`ranking_entries` を直接引かせないのは表示ポリシー（引継ぎ書§3【変更禁止】）のため。`total_score` と下位順位が漏れる。

### 8.5 残っている判断

- **`split` されたスポットの称号をどう扱うか。** 現在は「slug を継いだ子が過去の称号も継ぐ」。分割前の1位が、分割後は別の子スポットの景色だった場合に不整合が出る。`spot_lineage.post_share` を持たせてあるのは、後から「シェア50%未満の分割では称号を無効化する」といった規則を足せるようにするため。**規則そのものは T-25（称号・バッジの設計）で決める。**

---

## 9. ランキングの成立条件とフォールバック（T-02 / レビュー B-03）

### 9.1 問題

§3.2 は「投稿5件未満のファセットはランキングを作らない」で止まっていた。**作らなかった場合に何を見せるかが未定義**で、ファセットを掛け合わせるほど過疎化するのに受け皿が無い。

1スポットあたり最大960ファセットに対し、実際に5件溜まるのはごく一部になる。「大半の投稿が無反応」は、承認欲求の即時充足を設計の根幹に置いた本アプリでは致命的。

### 9.2 階段

軸を段階的に落とし、**最初に成立した段で順位を出す**。定義は `ranking_facet_levels` テーブルに置く（コードに定数で埋めない）。

| level | 軸 | 投稿数 | ユニーク投稿者数 |
|---|---|---|---|
| 1 | スポット × 方位 × 天候 × 時間帯 | 5 | 3 |
| 2 | スポット × 方位 × 時間帯 | 5 | 3 |
| 3 | スポット × 時間帯 | 5 | 3 |
| 4 | スポット全体 | 5 | 3 |

**季節を軸に入れていない。** 週次ランキングの期間内では季節がほぼ一定なので、軸として切っても椅子が増えず過疎化だけが進む。`ranking_entries` は `season` カラムを持ち続けるが、階段では常に NULL になる。

**ユニーク投稿者数の下限（3人）はレビュー指摘そのもの。** 1人が同じ場所で連投すれば投稿数の条件は簡単に満たせてしまい、「自分だけのファセットで自分が1位」が量産される。

### 9.3 母数の数え方（実装上の要点）

段を下げるとき、**上の段で既に順位が付いた投稿を母数に数えてはいけない**。

数えてしまうと「level 2 は6件あるので成立」と判定したのに、実際に並ぶのは残り2件だけ、という状態になる。表示される `facet_post_count` が嘘になり、§3.2 で避けたはずの「1件しかないファセットで1位」に逆戻りする。

`rebuild_ranking_entries` は段ごとに文を分け、`ranking_entries` に既に入っている投稿を母数から除いて評価する。

### 9.4 どの段も成立しない場合

順位を出さず、`post_discovery_labels` に発見・記録系の表現を書く。表示ポリシー（引継ぎ書§3）が下位順位の表示を禁じている以上、「順位なし」を欠落として扱うと画面が無反応になるため、肯定的な代替を必ず1つ返す。

| kind | 条件 | 文言の方向 |
|---|---|---|
| `new_scenery` | スポットの累計投稿が閾値以下 | 「新しい景色を発見」 |
| `first_in_facet` | そのファセットの初の記録 | 「雪の◯◯、最初の1枚」 |
| `few_records` | 上記以外 | 「まだ記録の少ない場所」 |

### 9.5 一意性を型で守る

完了条件は「全ファセットについて、順位を出すか発見表現にするかが一意に決まる」。これを制約とビューで担保する。

- `ranking_entries` に `UNIQUE (period_id, grain_version_id, post_id)` —— 1投稿に順位は1つだけ
- `post_discovery_labels` の主キーが同じ3列 —— 発見表現も1つだけ
- `v_post_recognition` が両者を UNION —— **APIはこのビューだけを見る。公開中の投稿1件につき
  必ず1行返る**。非公開（`posts.status='hidden'`）の投稿は0行になる（`0015`。docs/04 SEC-TRUST-02）

**復帰した投稿が0行のまま残らないようにする（`0018`）。** `rebuild_ranking_entries` は
期間ごとに `ranking_entries` と `post_discovery_labels` を DELETE してから入れ直し、
どちらの母数も `status='published'` で絞る。**投稿が `hidden` の間に再生成が走ると
両方から消え、レビューで公開に戻しても次の再生成まで行が無い。** `0015` が `hidden` を
日常的な状態にし、かつ復帰を手動にしたことで、週次再生成の合間に常時起こりうるようになった。

可視性が変わった期間を `ranking_rebuild_queue` に積み、ジョブが掃く。
同期で `rebuild_ranking_entries` を呼ぶと期間まるごとの再生成になるため。
**キューに残っている間は不変条件が破れたまま**なので、滞留は `v_recognition_debt`
（内部専用）で監視する —— 黙って壊れたままにしないことがこの設計の条件

`ranking_entries` に `facet_level` を足したのは、level 2 で軸を落として `weather` が NULL になった行と、天候が本当に不明だった level 1 の行が同じキーに潰れるのを防ぐため。

---

## 10. POIソースの確定（T-05 / ADR-001）

結論と根拠は [docs/06-adr-poi-source.md](06-adr-poi-source.md)。ここでは §1〜§5 のどこが
書き換わったかだけを示す。

### 10.1 何が変わったか

**MVPのPOIソースは OpenStreetMap（ODbL）。地域抽出を自前の PostGIS に取り込み、外部POI APIは呼ばない。**

| 箇所 | 旧 | 新 |
|---|---|---|
| §1.2 手順5 | `AzureMaps.searchNearby(...)` | `find_scenic_poi(lat, lon, radius, extract_version)` |
| §4.3 手順2 | 「再計算では `spot_poi_cache` から引く」 | 「自前の `poi_reference` を読む。当時と同じ抽出バージョンを指定する」 |
| §5 テーブル | `spot_poi_cache`（外部応答の永続キャッシュ） | `poi_reference` / `poi_extract_versions` を追加。`spot_poi_cache` はMVPでは未使用 |

### 10.2 なぜ変えたか

§4.3 は「再計算では外部APIを呼ばず、キャッシュから引く」ことを前提にしていた。
**Azure Maps の規約はこれを許していない。**

- キャッシュが許されるのは *latency の低減* が目的の場合に限られる
- 保持期間は「応答ヘッダの有効期間」か「6か月」の短いほう
- 「scaling such Results to serve multiple users」目的のキャッシュは明示的に禁止

再計算のために応答を溜めておく行為は、目的が課金とレート制限の回避なので、
どう読んでも latency 低減ではない。**粒度バージョニングは「いつでも全件再計算できる」ことに
全体が乗っているので、ここが制約されると設計の根幹が崩れる。**

OSM を自前に取り込めば、それは自分のデータベースなので保持期間の制約が無く、
再計算で何度読んでも課金されない。**§4.3 がそのまま生き残る唯一の選択肢だった。**

### 10.3 新しく増えた再現性の問題

抽出を更新すると POI が増減し、同じ投稿から違うスポットが出る。
**粒度バージョンとまったく同じ再現性の問題**なので、同じようにバージョンを切った。

```
poi_extract_versions.is_active が指す1本だけを新規投稿に使う
再計算は「その投稿を最初に処理したときの抽出バージョン」を指定する
```

抽出の更新は全件再計算を伴うため、**粒度バージョンの切り替えと同時に行うのが筋**。
更新頻度は T-21 で確定する。

### 10.4 副次的に得たもの

`tourism=viewpoint` には `direction=*`（その展望台がどちらを向いているか）が付くことがある。
`poi_reference.direction_deg` に取り込んである。§2 の方位セクターと §2.3 の
`bearing_split_enabled` の**事前情報**として使える。商用POI APIでは得られない情報。

### 10.5 引き受けた義務

- **帰属表示**: 「© OpenStreetMap contributors」を常時表示し、openstreetmap.org/copyright へリンクする
- **シェアアライク**: `poi_reference` は OSM の派生データベース。ODbL で公開できる状態にしておく。
  **及ぶのは OSM 由来のデータだけで、ユーザーの投稿・写真・スコアには及ばない**

`spots.source_code` で出自を判別できるようにしてあるのは、この分離のため。
遵守状態は `v_poi_license_compliance` で監視する。
