/* ERC 에코러닝크루 Service Worker
 * - PWA(홈 화면 추가) 지원
 * - 웹 푸시 수신(push) · 알림 클릭(notificationclick) 처리
 * - 같은 출처 파일은 네트워크 우선(항상 최신) + 오프라인 시 캐시 폴백
 * - 독립 정적 문서(guide.html / privacy.html / location-terms.html)는
 *   절대 index.html로 fallback 하지 않는다 (인앱 문서 뷰어 인셉션 방지)
 */
const CACHE_NAME = "erc-shell-v2026-12-26t";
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
  "./icon-512.png",
  "./og-image.png",
  "./assets/erc-crew-banner.jpg",
  "./assets/erc-jersey-pattern.jpg"
];
const STATIC_DOCS = ["guide.html", "privacy.html", "location-terms.html"];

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

  const isDoc = STATIC_DOCS.some(name => url.pathname === scopePath + name || url.pathname.endsWith("/" + name));
  const isAppShell = url.pathname === scopePath || url.pathname === scopePath + "index.html" || url.pathname === scopePath + "index.html/";
  const isNav = req.mode === "navigate" || (req.headers.get("accept") || "").includes("text/html");

  event.respondWith((async () => {
    try {
      const res = await fetch(req);
      if (res && res.ok) {
        const copy = res.clone();
        caches.open(CACHE_NAME).then(cache => cache.put(req, copy)).catch(() => {});
      }
      return res;
    } catch (e) {
      const hit = await caches.match(req);
      if (hit) return hit;
      // 앱 셸(index.html) 요청만 index.html 캐시로 폴백
      if (!isDoc && (isAppShell || (isNav && !isDoc && !STATIC_DOCS.some(n => url.pathname.endsWith(n)) && url.pathname === scopePath))) {
        const shell = await caches.match("./index.html");
        if (shell) return shell;
      }
      if (isDoc || isNav) {
        return new Response("<!DOCTYPE html><meta charset=\"utf-8\"><title>오프라인</title><p style=\"font-family:sans-serif;padding:24px;line-height:1.6\">오프라인 상태라 문서를 불러오지 못했어요. 연결 후 다시 시도해 주세요.</p>", {
          status: 503,
          headers: { "Content-Type": "text/html; charset=utf-8" }
        });
      }
      return Response.error();
    }
  })());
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

// 알림/공유 딥링크 URL을 앱 스코프 안으로 안전하게 해석한다.
//   ?share=latest · /?share=latest · /erc/?share=latest · /erc/index.html?run=<id> 모두 허용
function resolveAppUrl(target) {
  const scope = new URL(self.registration.scope);
  let t = (target || "").trim();
  if (!t) return new URL("./index.html", scope).href;
  if (t.startsWith("?") || t.startsWith("#")) return new URL("./" + t, scope).href;
  try {
    const u = new URL(t, scope);
    if (u.origin !== scope.origin) return new URL("./index.html", scope).href;
    if (u.pathname === "/" || u.pathname === "/index.html") {
      // 사이트 루트로 들어온 링크 → 프로젝트 하위 경로(예: /erc/)로 옮긴다
      return new URL(u.pathname.slice(1) + u.search + u.hash, scope).href;
    }
    if (u.pathname.startsWith(scope.pathname)) return u.href;
    // "/erc?share=latest" 처럼 슬래시만 빠진 경우
    if (u.pathname === scope.pathname.replace(/\/$/, "")) {
      return u.origin + u.pathname + "/" + u.search + u.hash;
    }
    return new URL("./index.html", scope).href;
  } catch (e) {
    return new URL("./index.html", scope).href;
  }
}

// 알림 클릭: 이미 열린 앱 탭이 있으면 포커스 후 이동, 없으면 새 창
self.addEventListener("notificationclick", event => {
  event.notification.close();
  const target = (event.notification.data && event.notification.data.url) || "./index.html";
  let targetUrl;
  try { targetUrl = resolveAppUrl(target); }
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
