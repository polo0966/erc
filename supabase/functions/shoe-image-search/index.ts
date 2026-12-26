// ERC — 러닝화 웹 사진 검색 (Brave Image Search API 프록시 · verify_jwt = true)
//
//  · 호출자: 로그인한 크루원(본인 JWT 필수 · verify_jwt=true 가 먼저 걸러내고, 함수 안에서도 getUser 검증)
//  · 요청:   POST { query: string, offset?: number }  (예: "슈블3", "노바블라스트 5", "asics superblast 3")
//  · 응답:   { results: [{ title, thumbnail_url, image_url, source_domain }], offset, has_more }
//      - v1.16: RESULT_COUNT 6 → 18 (호출 1회당 과금이라 18장 받아도 추가 비용 0원)
//      - offset(기본 0 · 정수 0~180 클램프)으로 다음 18장 구간을 돌려준다.
//        Brave Image Search API에는 pagination(offset) 파라미터가 없어서
//        count = offset + 18 (최대 72장 = MAX_TOTAL) 로 한 번에 받아 offset 구간만 잘라 반환한다.
//      - has_more: 이번 구간에서 18장을 다 채웠고 상한(72장) 전이면 true
//  · Brave ToS 준수: 검색 결과를 DB·파일·서버 캐시에 저장하지 않는다.
//      - 응답 헤더 Cache-Control: no-store
//      - 서버 메모리에도 결과를 남기지 않는다(요청 제한 카운트만 잠시 보관)
//      - 화면에서 후보 썸네일을 잠깐 보여주고, 사용자가 고른 사진만 그 사용자의 gears 행에 저장
//  · BRAVE_SEARCH_API_KEY 는 Supabase Edge Function secret 으로만 읽는다(로그·응답에 절대 포함하지 않음)
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const BRAVE_ENDPOINT = "https://api.search.brave.com/res/v1/images/search";
const RESULT_COUNT = 18;
const MAX_OFFSET = 180;   // 요청 offset 안전 상한
const MAX_TOTAL = 72;     // 화면에서 최대로 보여 주는 사진 수 (18 × 4)
const MAX_QUERY_LEN = 80;

// 간단한 요청 제한(같은 엣지 인스턴스 안에서만 적용) — 무료 크레딧(월 $5 ≈ 1,000건) 보호
const RATE_WINDOW_MS = 10 * 60 * 1000;
const RATE_MAX_PER_WINDOW = 20;
const rateHits = new Map<string, number[]>();

function allowRate(userId: string): boolean {
  const now = Date.now();
  const list = (rateHits.get(userId) || []).filter((t) => now - t < RATE_WINDOW_MS);
  if (list.length >= RATE_MAX_PER_WINDOW) {
    rateHits.set(userId, list);
    return false;
  }
  list.push(now);
  rateHits.set(userId, list);
  if (rateHits.size > 500) {
    for (const [k, v] of rateHits) {
      if (!v.length || now - v[v.length - 1] >= RATE_WINDOW_MS) rateHits.delete(k);
    }
  }
  return true;
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function buildQuery(raw: unknown): string {
  const q = String(raw ?? "")
    .replace(/[\u0000-\u001F\u007F]+/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, MAX_QUERY_LEN);
  if (!q) return "";
  // 모델 이름만 짧게 들어오면 러닝화 사진이 잘 나오도록 보조어를 붙인다
  const hasShoeWord = /(shoe|sneaker|footwear|running|신발|러닝화|런닝화|운동화)/i.test(q);
  return hasShoeWord ? q : `${q} running shoe`;
}

function parseOffset(raw: unknown): number {
  const n = Math.floor(Number(raw));
  if (!Number.isFinite(n) || n <= 0) return 0;
  return Math.min(MAX_OFFSET, n);
}

function domainOf(r: Record<string, unknown>): string {
  const src = typeof r.source === "string" ? r.source.trim() : "";
  if (src) return src.toLowerCase().replace(/^www\./, "");
  try {
    const u = new URL(String(r.url || ""));
    return u.hostname.toLowerCase().replace(/^www\./, "");
  } catch (_e) {
    return "";
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  try {
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const BRAVE_KEY = Deno.env.get("BRAVE_SEARCH_API_KEY") || "";
    if (!BRAVE_KEY) return json({ error: "search_not_configured" }, 500);

    // 로그인한 크루원만 (verify_jwt=true + 본인 JWT 검증)
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    if (!token) return json({ error: "not_authenticated" }, 401);
    const { createClient } = await import("npm:@supabase/supabase-js@2");
    const admin = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
    const { data: userData, error: userErr } = await admin.auth.getUser(token);
    const user = userData?.user;
    if (userErr || !user) return json({ error: "not_authenticated" }, 401);

    let body: Record<string, unknown> = {};
    try {
      body = (await req.json()) || {};
    } catch (_e) {
      body = {};
    }
    const q = buildQuery(body.query);
    if (!q) return json({ error: "missing_query" }, 400);
    const offset = parseOffset(body.offset);

    if (!allowRate(user.id)) return json({ error: "rate_limited", retry_after_s: 600 }, 429);

    if (offset >= MAX_TOTAL) {
      return json({ results: [], offset, has_more: false });
    }
    // Brave Image Search 에는 offset 파라미터가 없다 → offset 구간까지 한 번에 받아 잘라 낸다 (최대 72장)
    const fetchCount = Math.min(MAX_TOTAL, Math.max(RESULT_COUNT, offset + RESULT_COUNT));

    const url = new URL(BRAVE_ENDPOINT);
    url.searchParams.set("q", q);
    url.searchParams.set("count", String(fetchCount));
    url.searchParams.set("safesearch", "strict");

    const res = await fetch(url.toString(), {
      method: "GET",
      headers: {
        "Accept": "application/json",
        "X-Subscription-Token": BRAVE_KEY,
      },
    });
    if (!res.ok) {
      // 업스트림 상태만 전달한다(키·본문은 로그에도 남기지 않음)
      const status = res.status;
      const code = status === 429 ? "search_busy" : status === 401 || status === 403 ? "search_auth_failed" : "search_upstream_error";
      return json({ error: code, upstream_status: status }, status === 429 ? 429 : 502);
    }
    const data = await res.json().catch(() => null);
    const rows = Array.isArray(data?.results) ? data.results : [];
    const all = rows
      .map((r: Record<string, unknown>) => {
        const th = (r.thumbnail || {}) as Record<string, unknown>;
        const props = (r.properties || {}) as Record<string, unknown>;
        const thumb = typeof th.src === "string" ? th.src : "";
        const full = typeof props.url === "string" && props.url ? props.url : thumb;
        return {
          title: String(r.title ?? "").slice(0, 120),
          thumbnail_url: thumb,
          image_url: full,
          source_domain: domainOf(r),
        };
      })
      .filter((x: { thumbnail_url: string }) => /^https?:\/\//i.test(x.thumbnail_url))
      .slice(0, fetchCount);
    const results = all.slice(offset, offset + RESULT_COUNT);
    const has_more = results.length >= RESULT_COUNT && offset + RESULT_COUNT < MAX_TOTAL && all.length >= offset + RESULT_COUNT;

    return json({ results, offset, has_more });
  } catch (e) {
    console.error("shoe-image-search:", e instanceof Error ? e.message : String(e));
    return json({ error: "unexpected_error" }, 500);
  }
});
