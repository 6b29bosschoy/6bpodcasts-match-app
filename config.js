// 路邊配對 · 2026 除夕戀愛盲盒（App 版 Web）· 瀏覽器設定
// 注意：呢度絕不能放 Supabase secret / service-role key / 個人 token。
//
// 全真後端：所有數字同配對都來自 Supabase（無示範模式、無假數據、無底數）。
// 活動日期（招募 / 開盒 / 截止）由後端 `rounds` 表提供（get_active_round），
// 換屆時喺後台改設定即可，唔使改前端。
window.ROADSIDE_CONFIG = {
  PUBLIC_SITE_URL: 'https://match.6bpodcasts.com/',
  SUPABASE_URL: 'https://qbvopipfiohkmsyhwfws.supabase.co',
  SUPABASE_ANON_KEY: 'sb_publishable_RM6WlB0y32gIPLeu_1FPRg_rAMkNoRl',
  PUSH_PUBLIC_KEY: 'BB1ylUcwZ_fjP_P5DgG_QMKCjTQId2OBHh3HDQ3hofy316RaiIkKFxZXH6T1G0fKbT8ceGi3RaCAYLeJAZXocH8'
};
