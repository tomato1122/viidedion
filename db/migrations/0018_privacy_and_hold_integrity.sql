-- ---------------------------------------------------------------------------
-- 0018 レビューで見つかった3件を塞ぐ
--   1. SEC-PRIV-02: POIスポットの重心に「最初に投稿した人の生GPS」が入っていた
--   2. SEC-TRUST-02: 保留帯の非公開化が `UPDATE posts SET status` 一行で巻き戻る
--   3. 不変条件: 非公開の間に再生成が走ると、復帰しても v_post_recognition が0行
--
-- いずれも 0015〜0017 が塞いだ穴の「隣」に空いていたもの。
-- docs/04 SEC-PRIV-02 / SEC-TRUST-02、docs/01 §9.5 が正。
-- ---------------------------------------------------------------------------


-- ---------------------------------------------------------------------------
-- 1. POIスポットの重心を POI 自身の座標にする（SEC-PRIV-02）
-- ---------------------------------------------------------------------------
--
-- find_scenic_poi が POI の座標を返していなかったため、core/spots.py の
-- _match_poi() は重心に渡せるものが「投稿の生 lat/lon」しか無かった。
-- その重心は spot_identity.representative_point に入り、v_spot_public から
-- 読める。つまり privacy zone の中で撮った投稿でも、公開前（pending）でも、
-- 生GPSが API から読めていた。v_post_location_public を 0015 で塞いだ意味が
-- 相殺されていたことになる。
--
-- _cell() の方は h3util.center_of(cell) でセル中心を渡していて安全だった。
-- POI 側も「投稿がどこで撮られたか」に依存しない座標にするのが本来正しく、
-- 吸着判定が最初の1件の撮影位置に左右されなくなる副次効果もある。

DROP FUNCTION find_scenic_poi(double precision, double precision, real, smallint);

CREATE FUNCTION find_scenic_poi(
    p_lat                double precision,
    p_lon                double precision,
    p_radius_m           real,
    p_extract_version_id smallint DEFAULT NULL
) RETURNS TABLE (
    poi_id        bigint,
    osm_type      text,
    osm_id        bigint,
    display_name  text,
    category      text,
    direction_deg real,
    distance_m    double precision,
    -- 0018 で追加。呼び出し側がスポットの重心に投稿の生座標を使わずに済むように
    location      geography(Point, 4326)
)
LANGUAGE sql
STABLE
AS $$
    WITH v AS (
        SELECT COALESCE(
            p_extract_version_id,
            (SELECT id FROM poi_extract_versions WHERE is_active)
        ) AS id
    ),
    origin AS (
        SELECT ST_SetSRID(ST_MakePoint(p_lon, p_lat), 4326)::geography AS g
    )
    SELECT
        r.id,
        r.osm_type,
        r.osm_id,
        COALESCE(r.name_ja, r.name),
        r.category,
        r.direction_deg,
        ST_Distance(r.location, origin.g),
        r.location
    FROM poi_reference r, v, origin
    WHERE r.extract_version_id = v.id
      AND ST_DWithin(r.location, origin.g, p_radius_m)
      -- 名前の無いPOIを継承しても「この付近」と変わらないので候補にしない
      AND COALESCE(r.name_ja, r.name) IS NOT NULL
    ORDER BY r.location <-> origin.g
    LIMIT 1;
$$;

COMMENT ON FUNCTION find_scenic_poi IS
    'docs/01 §1.2 手順5。外部API呼び出しを自前テーブルの近傍検索に置き換えたもの（ADR-001）。location は 0018 で追加（SEC-PRIV-02）。';


-- 既存行の是正。
--
-- ここは「active / deprecated のバージョンでは既存実体の重心を動かさない」
-- （0013・docs/01 §4.2）への意図的な例外。移動の理由が粒度の変更ではなく、
-- 格納されている値そのものが privacy の欠陥（他人の生GPS）だから。
-- 動く距離は POI の吸着半径以内に収まる。slug は I-4 のとおり変えない。
UPDATE spot_identity i SET representative_point = r.location
  FROM spots s
  JOIN poi_reference r
    ON r.osm_type || '/' || r.osm_id = s.poi_external_id
   AND r.extract_version_id = (SELECT id FROM poi_extract_versions WHERE is_active)
 WHERE s.identity_id = i.id
   AND s.kind = 'poi'
   AND NOT ST_Equals(i.representative_point::geometry, r.location::geometry);

UPDATE spots s SET centroid = r.location
  FROM poi_reference r
 WHERE r.osm_type || '/' || r.osm_id = s.poi_external_id
   AND r.extract_version_id = (SELECT id FROM poi_extract_versions WHERE is_active)
   AND s.kind = 'poi'
   AND NOT ST_Equals(s.centroid::geometry, r.location::geometry);


-- ---------------------------------------------------------------------------
-- 2. 保留帯の非公開化を巻き戻せなくする（SEC-TRUST-02）
-- ---------------------------------------------------------------------------
--
-- 0015 は band='held' を見て posts.status='hidden' に落としたが、公開ビューは
-- posts.status しか見ないため、穴が2つ残っていた。
--
--   (a) `UPDATE posts SET status='published'` の一行で公開に戻る。band は held の
--       まま。T-13/T-19 が取り込みの最後に素直にこれを書くと、保留帯の投稿が
--       全部公開に戻る。
--   (b) `AFTER UPDATE OF band` は値が変わらなくても band が SET 句にあれば発火する。
--       レビューで公開に戻した投稿を、次の trust 再計算が同値で書き直しただけで
--       再び非公開にする。
--
-- 根は同じで「レビューが公開を許可した」という状態がどこにも無いこと。
-- review_cleared_at を置いて、両方をこれ1つで塞ぐ。

ALTER TABLE post_trust_scores ADD COLUMN review_cleared_at timestamptz;

COMMENT ON COLUMN post_trust_scores.review_cleared_at IS
    'レビューが公開を許可した時刻。NULL なら未レビュー。保留帯からの公開復帰はこれが立っているときだけ通る（SEC-TRUST-02）。';


-- BEFORE に変えたのは、レビュー済みの印を同じ行の UPDATE で落とすため。
-- AFTER のまま別 UPDATE を撃つと自分自身を再発火させる。
CREATE OR REPLACE FUNCTION hide_post_on_held_trust() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.band <> 'held' THEN
        RETURN NEW;
    END IF;

    -- 既に保留帯だったものへの同値の書き直し。ここで posts を触ると、
    -- レビューで公開に戻した判断を trust 再計算が巻き戻してしまう（上記 (b)）。
    IF TG_OP = 'UPDATE' AND OLD.band = 'held' THEN
        RETURN NEW;
    END IF;

    -- ここから下は「通常帯・抑制帯 → 保留帯」の本物の遷移だけ。
    -- 新しい判定なので、過去のレビュー許可は無効にする。
    NEW.review_cleared_at := NULL;

    UPDATE posts SET status = 'hidden'
     WHERE id = NEW.post_id AND status <> 'hidden';

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION hide_post_on_held_trust IS
    '保留帯に落ちた投稿を非公開にする（SEC-TRUST-02）。保留から出ても自動では戻さない。復帰は release_post_from_hold() を通す。';

DROP TRIGGER post_trust_held_hides_trg ON post_trust_scores;

CREATE TRIGGER post_trust_held_hides_trg
    BEFORE INSERT OR UPDATE OF band ON post_trust_scores
    FOR EACH ROW
    WHEN (NEW.band = 'held')
    EXECUTE FUNCTION hide_post_on_held_trust();


-- 公開経路がいくつ増えても、保留帯のまま公開に戻せないようにする。
-- 条件を公開ビュー4本に書き写す設計に戻さないための歯止め（0015 の判断の続き）。
CREATE FUNCTION block_publish_while_held() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM post_trust_scores t
         WHERE t.post_id = NEW.id
           AND t.band = 'held'
           AND t.review_cleared_at IS NULL
    ) THEN
        RAISE EXCEPTION
            '保留帯の投稿は公開できない (post_id=%)。復帰は release_post_from_hold() を通すこと（docs/04 SEC-TRUST-02）',
            NEW.id;
    END IF;
    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION block_publish_while_held IS
    '保留帯のまま posts.status を published に戻す経路を塞ぐ（SEC-TRUST-02）。T-13/T-19 が素直な UPDATE を書いても漏れないようにするため。';

CREATE TRIGGER posts_block_publish_while_held
    BEFORE UPDATE OF status ON posts
    FOR EACH ROW
    WHEN (NEW.status = 'published')
    EXECUTE FUNCTION block_publish_while_held();


-- ---------------------------------------------------------------------------
-- 3. 復帰した投稿が v_post_recognition から消えたままになるのを防ぐ
-- ---------------------------------------------------------------------------
--
-- rebuild_ranking_entries は期間ごとに ranking_entries と post_discovery_labels を
-- DELETE してから入れ直し、どちらの母数も status='published' で絞る。
-- 投稿が hidden の間に再生成が走ると両方から消え、レビューで公開に戻しても
-- 次の再生成までどちらにも行が無い。
--
-- CLAUDE.md の「公開中の投稿1件につき必ず1行返る」が、その間だけ破れる。
-- 0015 が hidden を日常的な状態にし、かつ復帰を手動にしたことで、
-- 週次再生成の合間に常時起こりうるようになった。
--
-- 同期で rebuild_ranking_entries を呼ぶと期間まるごとの再生成になるので、
-- 可視性が変わった期間をキューに積み、ジョブが掃く形にする。
-- キューに残っている間は不変条件が破れたままなので、未処理の滞留は
-- v_recognition_debt で監視できるようにしてある（黙って壊れない）。

CREATE TABLE ranking_rebuild_queue (
    period_id        integer     NOT NULL REFERENCES ranking_periods (id)     ON DELETE CASCADE,
    grain_version_id smallint    NOT NULL REFERENCES spot_grain_versions (id) ON DELETE CASCADE,
    enqueued_at      timestamptz NOT NULL DEFAULT now(),
    reason           text        NOT NULL,

    PRIMARY KEY (period_id, grain_version_id)
);

COMMENT ON TABLE ranking_rebuild_queue IS
    '再生成し直すべき (期間 × 粒度バージョン)。投稿の可視性が変わると積まれる（docs/01 §9.5 の不変条件）。';


CREATE FUNCTION enqueue_ranking_rebuild(p_post_id uuid, p_reason text) RETURNS void
LANGUAGE sql
AS $$
    INSERT INTO ranking_rebuild_queue (period_id, grain_version_id, reason)
    SELECT rp.id, gv.id, p_reason
      FROM posts p
      JOIN ranking_periods rp
        ON p.posted_at >= rp.starts_at AND p.posted_at < rp.ends_at
     CROSS JOIN LATERAL (SELECT id FROM spot_grain_versions WHERE status = 'active') gv
     WHERE p.id = p_post_id
    ON CONFLICT (period_id, grain_version_id) DO NOTHING;
$$;

COMMENT ON FUNCTION enqueue_ranking_rebuild IS
    '投稿が属する期間を再生成キューに積む。rebuild_ranking_entries は冪等なので重複は DO NOTHING でよい。';


-- 0016 のトリガに積む処理を足す。可視性の変化を検知する場所は1箇所に保つ。
CREATE OR REPLACE FUNCTION recount_spots_on_post_visibility() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_spot_id uuid;
BEGIN
    IF (OLD.status = 'hidden') = (NEW.status = 'hidden') THEN
        RETURN NEW;
    END IF;

    FOR v_spot_id IN
        SELECT DISTINCT a.spot_id FROM post_spot_assignment a WHERE a.post_id = NEW.id
    LOOP
        PERFORM recount_spot_stats(v_spot_id);
    END LOOP;

    -- 0018 で追加。非公開化でも復帰でも、その期間の順位・発見ラベルは作り直しが要る。
    PERFORM enqueue_ranking_rebuild(
        NEW.id,
        CASE WHEN NEW.status = 'hidden' THEN 'post_hidden' ELSE 'post_restored' END
    );

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION recount_spots_on_post_visibility IS
    '投稿の可視性が変わったらスポットの統計を数え直し、その期間を再生成キューに積む（0016 / 0018）。';


-- 保留帯からの復帰の唯一の入口。
-- 「レビュー済みの印を立ててから status を上げる」順序をここだけが知っていればよい。
CREATE FUNCTION release_post_from_hold(p_post_id uuid) RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE post_trust_scores
       SET review_cleared_at = now()
     WHERE post_id = p_post_id AND band = 'held';

    IF NOT FOUND THEN
        RAISE EXCEPTION '保留帯ではない投稿を復帰させようとした: post_id=%', p_post_id;
    END IF;

    UPDATE posts SET status = 'published'
     WHERE id = p_post_id AND status = 'hidden';
END;
$$;

COMMENT ON FUNCTION release_post_from_hold IS
    '保留帯の投稿をレビューの判断で公開に戻す唯一の入口（SEC-TRUST-02）。再生成キューへの登録は可視性トリガが行う。';


-- 不変条件が破れたまま放置されていないかを見るビュー。
-- 「公開中の投稿1件につき必ず1行」を満たしていない公開投稿の数。
CREATE VIEW v_recognition_debt AS
SELECT
    q.period_id,
    q.grain_version_id,
    q.reason,
    q.enqueued_at,
    (SELECT count(*)
       FROM posts p
       JOIN ranking_periods rp ON rp.id = q.period_id
      WHERE p.status = 'published'
        AND p.posted_at >= rp.starts_at AND p.posted_at < rp.ends_at
        AND NOT EXISTS (SELECT 1 FROM v_post_recognition v WHERE v.post_id = p.id)
    ) AS unrecognized_post_count
FROM ranking_rebuild_queue q;

COMMENT ON VIEW v_recognition_debt IS
    '内部専用。再生成待ちで「順位も発見ラベルも無い公開投稿」が何件あるか（docs/01 §9.5）。APIから返さない。';
