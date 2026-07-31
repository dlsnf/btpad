# btpad

iPhone을 **BLE HID 마우스·트랙패드**로 쓰는 iOS 앱입니다.  
호스트 앱 없이 **시스템 Bluetooth**로 페어링합니다 (갤럭시 등).

| | Tracepad | btpad |
|--|----------|--------|
| Mac 전용 제스처 모드 | Mac 앱 필요 | 해당 없음 |
| Universal Keyboard & Mouse | BLE HID | **이 방식** |

## 요구 사항

- 실제 iPhone (시뮬레이터 BLE 주변장치 불가)
- Xcode 15+ / iOS 17+
- 호스트: Android(갤럭시 권장) 등 BLE HID 지원 기기  
  - **다른 iPhone 설정 → Bluetooth 목록에는 잘 안 뜨는 것이 정상** (Apple 제한)

## 빌드

1. `btpad.xcodeproj` 를 Xcode로 연다  
2. 팀·번들 ID 확인 후 실기기 실행  
3. Bluetooth 권한 허용

## 사용 (갤럭시)

1. iPhone에서 **btpad** 실행 → 연결 대기 (광고 이름 **`btpad-m`**)  
2. 갤럭시 → **설정 → 연결 → Bluetooth**  
3. 예전 `btpad` / `btpad-m` 있으면 삭제  
4. **사용 가능한 기기**에서 **`btpad-m`** 연결  
5. 연결되면 트랙패드 화면

## 기능

- 커서 이동, 좌/우 클릭, 스크롤  
- 홈 / 뒤로 / 최근앱 (Android consumer HID)  
- 시스템 키보드 입력, 한/영 전환 시도  

## 안 보일 때

1. iPhone 앱을 **포그라운드**로 유지  
2. 호스트에서 예전 기기 삭제 후 재검색  
3. 양쪽 Bluetooth 끄기/켜기  
4. 갤럭시에서 다시 검색 (다른 iPhone 목록 기대는 비추천)

## 라이선스

개인/학습용. 필요 시 저장소에 라이선스를 추가하세요.
