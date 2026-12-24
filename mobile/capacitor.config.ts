import type { CapacitorConfig } from '@capacitor/cli';

/**
 * ERC 에코러닝크루 — Capacitor 설정
 *  · webDir 는 같은 저장소의 erc-site/web (= gh-pages 라이브와 동일한 정적 웹앱)
 *  · iOS 로컬 플러그인 ERCHealthKit(HealthKit) + @capacitor/push-notifications(APNs) 사용
 *  · 회원 탈퇴(delete-account Edge Function) · 가민 자동 연동은 웹앱 코드 그대로 동작
 */
const config: CapacitorConfig = {
  appId: 'kr.erc.runningclub',
  appName: 'ERC 에코러닝크루',
  webDir: '../web',
  backgroundColor: '#121212',
  ios: {
    contentInset: 'automatic',
    scheme: 'ERC',
    allowsLinkPreview: false,
  },
  plugins: {
    PushNotifications: {
      presentationOptions: ['badge', 'sound', 'alert'],
    },
    SplashScreen: {
      launchShowDuration: 800,
      launchAutoHide: true,
      backgroundColor: '#121212',
      showSpinner: false,
    },
  },
};

export default config;
