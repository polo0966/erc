/* ERC 에코러닝크루 Service Worker
 * - PWA(홈 화면 추가) 지원
 * - 웹 푸시 수신(push) · 알림 클릭(notificationclick) 처리
 * - 같은 출처 파일은 네트워크 우선(항상 최신) + 오프라인 시 캐시 폴백
 */
const CACHE_NAME = "erc-shell-v2026-12-25b";
const APP_SHELL = [
  "./",
  "./index.html",
  "./manifest.webmanifest",
  "./privacy.html",
  "./location-terms.html",
  "./guide.html",
  "./erc-logo-white.png",
  "./erc-logo-black.png",
  "./icon-192.png",
  "./icon-512.png"
];

self.addEventListener("install", event => {
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then(cache => cache.addAll(APP_SHELL).catch(() => {}))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", event => {
  event.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE_NAME).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", event => {
  const req = event.request;
  if (req.method !== "GET") return;
  let url;
  try { url = new URL(req.url); } catch (e) { return; }
  if (url.origin !== self.location.origin) return; // Supabase / CDN 요청은 건드리지 않음
  const scopePath = new URL(self.registration.scope).pathname;
  if (!url.pathname.startsWith(scopePath)) return;

  event.respondWith(
    fetch(req)
      .then(res => {
        if (res && res.ok) {
          const copy = res.clone();
          caches.open(CACHE_NAME).then(cache => cache.put(req, copy)).catch(() => {});
        }
        return res;
      })
      .catch(() =>
        caches.match(req).then(hit => hit || caches.match("./index.html"))
      )
  );
});

// 웹 푸시 수신: 백엔드(send-push Edge Function)가 보낸 JSON을 알림으로 표시
self.addEventListener("push", event => {
  let data = {};
  try {
    data = event.data ? event.data.json() : {};
  } catch (e) {
    data = { title: "ERC 에코러닝크루", body: event.data ? event.data.text() : "" };
  }
  const title = data.title || "ERC 에코러닝크루";
  const options = {
    body: data.body || "",
    icon: "./icon-192.png",
    badge: "./icon-192.png",
    tag: data.tag || data.category || "erc-notification",
    renotify: false,
    vibrate: [80, 40, 80],
    data: {
      url: data.url || "./index.html",
      category: data.category || ""
    }
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

// 알림 클릭: 이미 열린 앱 탭이 있으면 포커스 후 이동, 없으면 새 창
self.addEventListener("notificationclick", event => {
  event.notification.close();
  const target = (event.notification.data && event.notification.data.url) || "./index.html";
  let targetUrl;
  try { targetUrl = new URL(target, self.registration.scope).href; }
  catch (e) { targetUrl = self.registration.scope; }

  event.waitUntil((async () => {
    const wins = await clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const win of wins) {
      if (win.url.startsWith(self.registration.scope)) {
        try { await win.focus(); } catch (e) {}
        if ("navigate" in win) {
          try { await win.navigate(targetUrl); return; } catch (e) {}
        }
        try { await win.focus(); return; } catch (e) {}
      }
    }
    await clients.openWindow(targetUrl);
  })());
});

self.addEventListener("message", event => {
  if (event.data && event.data.type === "SKIP_WAITING") self.skipWaiting();
});
