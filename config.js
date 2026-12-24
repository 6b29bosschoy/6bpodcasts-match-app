// 路邊配對 2.0 (App 化 Web 版) · 瀏覽器設定
// 注意：呢度絕不能放 Supabase secret / service-role key / 個人 token。
//
// DEMO_MODE:
//   true  -> 示範模式（用內建假數據，適合俾投資者 / 設計師 / 測試員睇版面，
//            唔會寫入正式資料庫）。預設開啟，出街 UAT 用呢個最安全。
//   false -> 正式模式（連接真實 Supabase 後台，可真正報名 + 配對）。
//            ⚠️ 正式模式要等 12/26 聖誕屆結束、跑完 v170-nye-2026-migration.sql 之後先開。
window.ROADSIDE_CONFIG = {
  DEMO_MODE: true,

  PUSH_PUBLIC_KEY: 'BB1ylUcwZ_fjP_P5DgG_QMKCjTQId2OBHh3HDQ3hofy316RaiIkKFxZXH6T1G0fKbT8ceGi3RaCAYLeJAZXocH8',
  PUBLIC_SITE_URL: 'https://match.6bpodcasts.com/',
  SUPABASE_URL: 'https://qbvopipfiohkmsyhwfws.supabase.co',
  SUPABASE_ANON_KEY: 'sb_publishable_RM6WlB0y32gIPLeu_1FPRg_rAMkNoRl',

  ROUND_KEY: 'nye_2026',
  MATCH_EVENT_TIME: '2026-12-31T20:00:00+08:00',
  REVEAL_TIME: '2026-12-31T20:00:00+08:00',
  SIGNUP_CLOSES_AT: '2026-12-31T23:59:59+08:00',
  MUTUAL_CLOSES_AT: '2027-01-02T23:59:59+08:00',

  STATS_MIN_THRESHOLD: 10,
  STATS_OFFSET_MALE: 0,
  STATS_OFFSET_FEMALE: 0,
  STATS_OFFSET_MUTUAL: 0
};
