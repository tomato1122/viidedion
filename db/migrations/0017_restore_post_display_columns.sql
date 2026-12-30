-- ---------------------------------------------------------------------------
-- 0017: v_post_display が 0009 で足した4列を落としていたのを戻す
--
-- 0015 で「公開ビューが posts.status を見るようにする」ために v_post_display を
-- 作り直したとき、**0005 の定義を土台にしてしまい、0009 で足した列が消えた。**
-- 失われていたもの:
--
--   - facet_level        どの段で順位が付いたか（docs/01 §9.2 の階段）
--   - facet_label        その段の表示名
--   - spot_identity_id   永続ID（I-4）
--   - spot_slug          スポットのURL
--   - spot_name の COALESCE(i.canonical_name, s.display_name) フォールバック
--
-- 実害は2つある:
--
-- 1. **spot_name が壊れる。** s.display_name は kind='h3_cell' では NULL で、
--    ユーザーが命名した名前は spot_identity.canonical_name に入る（§1.4）。
--    フォールバックを外すと、暫定スポットは名前が NULL になり、
--    改名したスポットは古い名前を出し続ける
-- 2. **画面がスポットに遷移できない。** slug が無いと詳細ページのURLを作れず、
--    facet_level が無いと「どの段の1位か」を出し分けられない
--
-- CREATE OR REPLACE ではなく DROP + CREATE を使ったのに、
-- 差し替え前の定義を確認しなかったのが原因。列を減らす変更は
-- CREATE OR REPLACE が弾いてくれるが、DROP してしまうと弾かれない。
--
-- 再発防止として、db/tests/smoke_test.sql に「公開ビューが持つべき列」の
-- アサーションを置いた（§31）。ビューを作り直したらそこが落ちる。
-- ---------------------------------------------------------------------------

DROP VIEW v_post_display;
CREATE VIEW v_post_display AS
SELECT
    e.post_id,
    e.period_id,
    COALESCE(i.canonical_name, s.display_name)  AS spot_name,
    e.bearing_sector,
    e.weather,
    e.timeslot,
    e.season,
    -- 上位50%に入っているときだけ順位を出す（docs/00 §3・変更禁止）
    CASE WHEN e.top_percentile <= 0.5 THEN e.rank END           AS visible_rank,
    CASE WHEN e.top_percentile <= 0.5 THEN e.top_percentile END AS visible_top_percentile,
    e.facet_post_count,
    -- 「◯◯部門1位」バッジ用
    (e.rank = 1)                                AS is_facet_top,
    e.computed_at,
    -- 0009 で追加。0015 で落ちていたのを 0017 で戻した
    e.facet_level,
    l.label                                     AS facet_label,
    e.spot_identity_id,
    i.slug                                      AS spot_slug
FROM ranking_entries e
JOIN spots                s ON s.id    = e.spot_id
JOIN spot_identity        i ON i.id    = e.spot_identity_id
JOIN ranking_facet_levels l ON l.level = e.facet_level
-- 0015 で追加。非公開の投稿は返さない（SEC-TRUST-02）
JOIN posts                p ON p.id    = e.post_id AND p.status = 'published';

COMMENT ON VIEW v_post_display IS
    '表示ポリシー準拠の公開ビュー。生の合計点と下位順位は含めない（docs/00 §3）。'
    '非公開の投稿は返さない（0015）。0009 の facet_level / spot_slug 等を含む（0017 で復旧）。';
