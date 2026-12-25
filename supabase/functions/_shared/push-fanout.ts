// ERC — send-push Edge Function 을 여러 수신자에게 순서대로 호출하는 공용 헬퍼
//  · send-push 가 알림 설정(push_enabled + category)과 활성 구독을 한 번 더 확인한다
//  · 한 수신자 호출이 실패해도 다음 수신자로 계속 진행한다
//  · 반환값: attempted(호출한 수신자 수) · notified(실제 발송된 수신자 수) · devices(발송된 구독 수)
export async function sendPushToUsers(supabaseUrl, serviceKey, userIds, category, payload) {
  const list = Array.from(new Set((userIds || []).filter(Boolean)));
  const details = [];
  let notified = 0;
  let skipped = 0;
  let failed = 0;
  let devices = 0;
  for (const userId of list) {
    let ok = false;
    let sent = 0;
    let reason = null;
    try {
      const res = await fetch(`${supabaseUrl}/functions/v1/send-push`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": `Bearer ${serviceKey}`,
        },
        body: JSON.stringify({
          user_id: userId,
          category,
          title: payload.title,
          body: payload.body,
          url: payload.url,
          tag: payload.tag,
        }),
      });
      const data = await res.json().catch(() => ({}));
      if (res.ok && data && data.ok) {
        ok = true;
        sent = Number(data.sent) || 0;
        reason = data.skipped || null;
      } else {
        reason = (data && (data.error || data.message)) || `http_${res.status}`;
      }
    } catch (e) {
      reason = e instanceof Error ? e.message : String(e);
    }
    if (ok && sent > 0) {
      notified += 1;
      devices += sent;
    } else if (ok) {
      skipped += 1;
    } else {
      failed += 1;
    }
    details.push({ user_id: userId, ok, sent, reason });
  }
  return { attempted: list.length, notified, devices, skipped, failed, details };
}

// 한 줄로 정리하고 max 글자에서 자른다 (줄바꿈 → 공백)
export function truncateText(value, max) {
  const t = String(value == null ? "" : value).replace(/\s+/g, " ").trim();
  if (t.length <= max) return t;
  return t.slice(0, Math.max(1, max - 1)).trimEnd() + "…";
}

// ISO 시각 → KST(UTC+9) 구성요소 (서버 타임존과 무관)
export function kstParts(iso) {
  const ms = Date.parse(iso);
  if (!Number.isFinite(ms)) return null;
  const d = new Date(ms + 9 * 3600 * 1000);
  return {
    y: d.getUTCFullYear(),
    m: d.getUTCMonth() + 1,
    d: d.getUTCDate(),
    dow: d.getUTCDay(),
    hh: d.getUTCHours(),
    mm: d.getUTCMinutes(),
  };
}

export function hhmmKst(iso) {
  const kp = kstParts(iso);
  if (!kp) return "";
  return `${String(kp.hh).padStart(2, "0")}:${String(kp.mm).padStart(2, "0")}`;
}
