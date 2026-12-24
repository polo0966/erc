// ERC 네이티브 푸시 브리지 (@capacitor/push-notifications ↔ native_push_tokens)
//  · iOS: APNs 디바이스 토큰, Android: FCM 토큰을 받아 Supabase `native_push_tokens` 에 upsert
//  · 웹앱(index.html)은 빌드 도구 없이 동작하도록 `window.Capacitor.Plugins.PushNotifications`를
//    직접 호출한다(알림 설정 마스터 스위치). 이 파일은 동일 기능의 번들러용 래퍼다.

import { Capacitor } from '@capacitor/core';
import { PushNotifications } from '@capacitor/push-notifications';

export async function ensureNativePushPermission() {
  if (!Capacitor.isNativePlatform()) return { granted: false, reason: 'not_native' };
  let perm = await PushNotifications.checkPermissions();
  if (perm.receive !== 'granted') perm = await PushNotifications.requestPermissions();
  return { granted: perm.receive === 'granted', reason: perm.receive };
}

/**
 * 푸시 등록 시작. 등록 토큰이 오면 Supabase native_push_tokens 에 저장한다.
 * @param {{ from: Function, upsert: Function }} sb Supabase JS client
 * @param {() => string | null} getUserId 로그인한 사용자 id(getter)
 */
export async function initNativePush(sb, getUserId) {
  if (!Capacitor.isNativePlatform()) return;

  await PushNotifications.addListener('registration', async (tok) => {
    const userId = getUserId && getUserId();
    if (!userId || !tok || !tok.value) return;
    try {
      await sb.from('native_push_tokens').upsert({
        user_id: userId,
        platform: Capacitor.getPlatform() === 'android' ? 'android' : 'ios',
        token: tok.value,
        device_info: {
          user_agent: navigator.userAgent || '',
          language: navigator.language || '',
          platform: Capacitor.getPlatform(),
        },
        is_active: true,
      }, { onConflict: 'token' });
    } catch (e) {
      console.warn('native_push_tokens upsert failed', e);
    }
  });

  await PushNotifications.addListener('registrationError', (err) => {
    console.warn('native push registration error', err);
  });

  const perm = await ensureNativePushPermission();
  if (perm.granted) await PushNotifications.register();
}
