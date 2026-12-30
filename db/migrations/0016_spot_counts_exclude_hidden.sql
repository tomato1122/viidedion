-- ---------------------------------------------------------------------------
-- 0016: 非公開の投稿がスポットの統計に残り続ける問題を塞ぐ
--
-- 0015 で保留帯（trust_score < 0.40）の投稿を posts.status='hidden' に落とす
-- ようにしたことで、hidden は「転載検出でまれに起きること」から
-- 「日常的に起きること」に変わった。
--
-- ところが spots.post_count / distinct_user_count は post_spot_assignment を
-- posts.status で絞らずに数え直していたため、非公開にした投稿がスポットの
-- 統計に残る。効いてしまう先が4つある:
--
--   1. calc_rarity_score の p_spot_post_count（希少性②の対数逓減の母数）
--   2. rebuild_ranking_entries の new_scenery 判定（s.post_count <= 閾値）
--   3. v_spot_public.post_count / distinct_user_count（公開ビュー）
--   4. v_grain_health の粒度判断指標（posts_per_spot_p50 等）
--
-- 3 は「見えない投稿の存在が件数として見える」ので情報漏洩にあたる
-- （docs/04 SEC-PRIV-01 / SEC-API-03）。distinct_user_count が増えることで
-- 「誰かがここに来た」ことまで漏れる。
--
-- 1・2 のほうが重い。**攻撃者の投稿だけが消えて被害がスポットに残る**形になる:
-- 他人のスポットに投稿を流し込んで自分が保留帯に落ちても、そのスポットの
-- 累計投稿数は増えたままなので、希少性ボーナスは全員に対して下がり続け、
-- 「新しい景色を発見」の判定からも外れる。非公開化が攻撃の抑止にならない。
--
-- 進行中の投稿（pending / uploaded / ingested / scored）は数え続ける。
-- これらは公開に向かっている途中で、除くと解決フローが投稿を紐付けた直後の
-- 数え直しが常に0件になり、カウンタが公開のたびに飛ぶ。
-- 除くのは「公開経路から取り下げた」hidden だけ。
-- ---------------------------------------------------------------------------

-- 数え直しの本体。Python 側（core/spots.py の refresh_spot_counters）と
-- 二重に持つと片方だけ直す事故が起きるので、SQL をひとつの正とし
-- Python からはこの関数を呼ぶ。
CREATE FUNCTION recount_spot_stats(p_spot_id uuid) RETURNS void
LANGUAGE sql
AS $$
    UPDATE spots s SET
        post_count          = COALESCE(c.n, 0),
        distinct_user_count = COALESCE(c.u, 0),
        first_post_at       = c.first_at,
        last_post_at        = c.last_at
      FROM (
        SELECT count(*) AS n, count(DISTINCT p.author_id) AS u,
               min(p.captured_at) AS first_at, max(p.captured_at) AS last_at
          FROM post_spot_assignment a
          JOIN posts p ON p.id = a.post_id
         WHERE a.spot_id = p_spot_id
           AND p.status <> 'hidden'
      ) c
     WHERE s.id = p_spot_id;
$$;

COMMENT ON FUNCTION recount_spot_stats IS
    'spots の非正規化カウンタを紐付けから数え直す。hidden は除く（0016）。'
    '加算ではなく数え直しなのは、冪等性と DBSCAN 昇格の張り替えを同時に満たすため。';


-- 非公開になった瞬間にカウンタを直す。次の解決フローや再計算を待たない。
-- 待つと、その間ずっと公開ビューが「見えない投稿」を数え続ける。
CREATE FUNCTION recount_spots_on_post_visibility() RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_spot_id uuid;
BEGIN
    -- hidden への出入りだけが統計に効く。ほかの遷移では母数が変わらない。
    IF (OLD.status = 'hidden') = (NEW.status = 'hidden') THEN
        RETURN NEW;
    END IF;

    -- 粒度バージョンをまたいで紐付いているので、全部の実体を直す。
    -- active だけにすると shadow 側の検証（docs/01 §4.2 の差分レポート）が
    -- 非公開の投稿を数えたままになる。
    FOR v_spot_id IN
        SELECT DISTINCT a.spot_id
          FROM post_spot_assignment a
         WHERE a.post_id = NEW.id
    LOOP
        PERFORM recount_spot_stats(v_spot_id);
    END LOOP;

    RETURN NEW;
END;
$$;

CREATE TRIGGER posts_recount_spots_on_visibility
    AFTER UPDATE OF status ON posts
    FOR EACH ROW
    EXECUTE FUNCTION recount_spots_on_post_visibility();

COMMENT ON FUNCTION recount_spots_on_post_visibility IS
    '投稿が hidden に出入りしたらスポットのカウンタを数え直す（0016）。'
    '非公開化が希少性②と new_scenery 判定に残らないようにするため。';
