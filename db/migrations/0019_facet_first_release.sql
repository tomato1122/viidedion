-- ---------------------------------------------------------------------------
-- 0019 「初」の座を非公開で解放する（R-05 / R-06）
--
-- 0016 は spots のカウンタだけを数え直し、spot_facet_stats には触れていなかった。
-- record_facet_post は
--     first_post_id = COALESCE(s.first_post_id, EXCLUDED.first_post_id)
-- なので、**一度埋まった座は空かない**（ON DELETE SET NULL はあるが、非公開は削除ではない）。
--
-- 何が起きていたか:
--   攻撃者が1つのスポットの多数のファセット組み合わせで先に「初」を取り、
--   その後 trust が落ちて全投稿が hidden になると、**見えない投稿が「初」の椅子を
--   永久に占有する**。後から来た人は誰も初回ボーナスを取れず、そのファセットの
--   first_in_facet（「雪の◯◯、最初の1枚」）は以後誰にも出ない。
--   M-7 と同型の「攻撃者の投稿だけが消えて被害がスポットに残る」構図で、
--   0015 が hidden を日常的な状態に変えたことで現実的になった。
--
-- CLAUDE.md の中核（「1位の椅子を大量に用意する」「後発でも発見者になれる」）を
-- 直接潰す形の嫌がらせなので、座を空ける方を採る。
-- ---------------------------------------------------------------------------


-- ---------------------------------------------------------------------------
-- 座を空ける
-- ---------------------------------------------------------------------------
-- 空にするだけでよいのは、record_facet_post の ON CONFLICT が COALESCE だから。
-- NULL に戻せば**次の適格な投稿が自動で座を取る**。既存の仕組みに乗れる。

CREATE FUNCTION release_facet_first(p_post_id uuid) RETURNS integer
LANGUAGE plpgsql
AS $$
DECLARE
    v_n integer;
BEGIN
    UPDATE spot_facet_stats
       SET first_post_id = NULL,
           first_post_at = NULL
     WHERE first_post_id = p_post_id;

    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END;
$$;

COMMENT ON FUNCTION release_facet_first IS
    '非公開になった投稿が押さえている「初」の座を空ける（R-05）。次の適格な投稿が record_facet_post の COALESCE で自動的に座を取る。';


-- ---------------------------------------------------------------------------
-- 復帰したら座を戻す
-- ---------------------------------------------------------------------------
-- 座を空けっぱなしにすると、誤検知で保留帯に落ちた投稿がレビューで復帰しても
-- 「初」を永久に失う。空いていれば戻す。
--
-- 「その投稿が適格だったか」は post_rarity_scores.breakdown の
-- first_combination が持っている（calc_rarity_score が必ず書く）。
-- is_first_bonus_eligible() を呼び直さないのは、24時間ルールが
-- spot_facet_stats.first_post_id を読むため循環するのと、
-- trust 帯がまだ held のままでも**レビューが明示的に公開を許可している**ため。
--
-- 空いているときだけ戻す（既に他の人が取っていたら戻さない）。座は1つしかない。

CREATE FUNCTION reclaim_facet_first(p_post_id uuid) RETURNS integer
LANGUAGE plpgsql
AS $$
DECLARE
    v_n integer;
BEGIN
    UPDATE spot_facet_stats f
       SET first_post_id = p.id,
           first_post_at = p.captured_at
      FROM post_spot_assignment a
      JOIN posts p              ON p.id = a.post_id
      JOIN post_rarity_scores r ON r.post_id          = a.post_id
                               AND r.grain_version_id = a.grain_version_id
     WHERE a.post_id = p_post_id
       AND f.grain_version_id = a.grain_version_id
       AND f.spot_id          = a.spot_id
       AND f.bearing_sector IS NOT DISTINCT FROM a.bearing_sector
       AND f.weather        IS NOT DISTINCT FROM p.weather
       AND f.timeslot       IS NOT DISTINCT FROM p.timeslot
       AND f.season         IS NOT DISTINCT FROM p.season
       AND f.first_post_id IS NULL
       AND COALESCE((r.breakdown ->> 'first_combination')::numeric, 0) > 0;

    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END;
$$;

COMMENT ON FUNCTION reclaim_facet_first IS
    'レビューで公開に戻った投稿に「初」の座を返す（R-05）。空いているときだけ。適格だった事実は post_rarity_scores.breakdown の first_combination が持つ。';


-- ---------------------------------------------------------------------------
-- ファセットの件数からも非公開を外す（R-06）
-- ---------------------------------------------------------------------------
-- v_grain_health.servable_facet_count は f.post_count >= 5 で数えており、
-- docs/01 §4.2 はこれを「実際に配信される椅子の数」として Blue-Green の
-- 採否判断に使っている。ところが実際に配信される椅子は rebuild_ranking_entries が
-- status='published' の母数から数えた facet なので、**この指標は上振れする**。
-- 粒度の採否判断がずれるため、spots のカウンタ（0016）と同じ規則に揃える。
--
-- 進行中（pending〜scored）を数えるのは 0016 と同じ判断。除くと、紐付け直後の
-- 数え直しが常に0件になる。

CREATE FUNCTION recount_facet_stats_for_post(p_post_id uuid) RETURNS void
LANGUAGE sql
AS $$
    WITH target AS (
        SELECT a.grain_version_id, a.spot_id, a.bearing_sector,
               p.weather, p.timeslot, p.season
          FROM post_spot_assignment a
          JOIN posts p ON p.id = a.post_id
         WHERE a.post_id = p_post_id
    )
    UPDATE spot_facet_stats f
       SET post_count   = c.n,
           last_post_at = c.last_at
      FROM target t,
      LATERAL (
          SELECT count(*)::int AS n, max(p2.captured_at) AS last_at
            FROM post_spot_assignment a2
            JOIN posts p2 ON p2.id = a2.post_id
           WHERE a2.grain_version_id = t.grain_version_id
             AND a2.spot_id          = t.spot_id
             AND a2.bearing_sector IS NOT DISTINCT FROM t.bearing_sector
             AND p2.weather        IS NOT DISTINCT FROM t.weather
             AND p2.timeslot       IS NOT DISTINCT FROM t.timeslot
             AND p2.season         IS NOT DISTINCT FROM t.season
             AND p2.status <> 'hidden'
      ) c
     WHERE f.grain_version_id = t.grain_version_id
       AND f.spot_id          = t.spot_id
       AND f.bearing_sector IS NOT DISTINCT FROM t.bearing_sector
       AND f.weather        IS NOT DISTINCT FROM t.weather
       AND f.timeslot       IS NOT DISTINCT FROM t.timeslot
       AND f.season         IS NOT DISTINCT FROM t.season;
$$;

COMMENT ON FUNCTION recount_facet_stats_for_post IS
    'ファセットの件数を数え直す。非公開を母数から外す（R-06）。spots 側の recount_spot_stats と同じ規則。';


-- ---------------------------------------------------------------------------
-- 可視性トリガに合流させる
-- ---------------------------------------------------------------------------
-- 可視性の変化を検知する場所は1箇所に保つ（0016 / 0018 と同じ判断）。
-- 公開経路ごとに条件を書き写す設計は必ずどこかで漏れる。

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

    -- 0019 で追加。「初」の座とファセットの件数も可視性に追従させる。
    IF NEW.status = 'hidden' THEN
        PERFORM release_facet_first(NEW.id);
    ELSE
        PERFORM reclaim_facet_first(NEW.id);
    END IF;
    PERFORM recount_facet_stats_for_post(NEW.id);

    -- 0018 で追加。非公開化でも復帰でも、その期間の順位・発見ラベルは作り直しが要る。
    PERFORM enqueue_ranking_rebuild(
        NEW.id,
        CASE WHEN NEW.status = 'hidden' THEN 'post_hidden' ELSE 'post_restored' END
    );

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION recount_spots_on_post_visibility IS
    '投稿の可視性が変わったら、スポットとファセットの統計を数え直し、「初」の座を解放/返却し、その期間を再生成キューに積む（0016 / 0018 / 0019）。';
