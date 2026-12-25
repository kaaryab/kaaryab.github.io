// Keeps the app shell available on weak or lost connections.
// Job data always comes fresh from the network; the app keeps its own saved copy.
const CACHE = 'app-v54';
const SHELL = ['./', './index.html', './manifest.webmanifest', './icons/icon-192.png', './icons/icon-512.png', './fonts/vazirmatn-400.woff2', './fonts/vazirmatn-800.woff2', './icons/favicon-32.png'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET' || new URL(req.url).origin !== self.location.origin) return;
  e.respondWith(
    fetch(req)
      .then(res => { const copy = res.clone(); caches.open(CACHE).then(c => c.put(req, copy)); return res; })
      .catch(() => caches.match(req).then(r => r || caches.match('./index.html')))
  );
});

// 8.21: notifications
self.addEventListener('push', e => {
  let d = {}; try { d = e.data ? e.data.json() : {}; } catch (x) { d = {}; }
  e.waitUntil(self.registration.showNotification(d.t || 'کارا', { body: d.b || '', icon: 'icons/icon-192.png', badge: 'icons/badge-96.png', tag: d.g || 'kara', silent: !!d.q, lang: d.l || 'fa', dir: d.l === 'en' ? 'ltr' : 'rtl', data: { u: /^#[A-Za-z0-9-]{1,80}$/.test(d.u || '') ? d.u : '#home' } }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close(); const u = new URL('./?n=1' + e.notification.data.u, self.registration.scope).href;
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(l => { const c = l.find(x => 'focus' in x); return c ? c.focus().then(f => (f || c).navigate ? (f || c).navigate(u) : self.clients.openWindow(u)) : self.clients.openWindow(u); }));
});
