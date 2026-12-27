/* 路邊配對 2.0 · 輕量 Service Worker（PWA：離線提示頁 + 靜態資源快取） */
const CACHE = 'rd-match-v2-45';
const SHELL = ['./', './index.html', './config.js', './manifest.webmanifest', './offline.html', './assets/logo.jpg', './assets/icon-192.png', './assets/icon-512.png', './assets/apple-touch-icon.png', './assets/share/energetic-male.jpg', './assets/share/energetic-female.jpg', './assets/share/slow_warm-male.jpg', './assets/share/slow_warm-female.jpg', './assets/share/flexible-male.jpg', './assets/share/flexible-female.jpg', './assets/share/independent-male.jpg', './assets/share/independent-female.jpg', './assets/share/clingy-male.jpg', './assets/share/clingy-female.jpg'];

self.addEventListener('install', event => {
  event.waitUntil(
    caches.open(CACHE).then(cache => cache.addAll(SHELL.map(u => new Request(u, { cache: 'reload' })))).then(() => self.skipWaiting()).catch(() => {})
  );
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', event => {
  const req = event.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return; // Supabase / fonts / QR：一律直接上網，唔經 cache

  if (req.mode === 'navigate') {
    // 網絡優先；離線時顯示品牌離線頁
    event.respondWith(
      fetch(req, { cache: 'no-cache' }).then(res => {
        const copy = res.clone();
        caches.open(CACHE).then(c => c.put(req, copy)).catch(() => {});
        return res;
      }).catch(() => caches.match('./offline.html').then(hit => hit || caches.match('./index.html')))
    );
    return;
  }

  event.respondWith(
    caches.match(req).then(hit => hit || fetch(req).then(res => {
      if (res && res.ok) {
        const copy = res.clone();
        caches.open(CACHE).then(c => c.put(req, copy)).catch(() => {});
      }
      return res;
    }))
  );
});
