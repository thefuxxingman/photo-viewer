# photo-viewer

개인용 아이폰 사진·동영상 뷰어 (SwiftUI + PhotoKit, iOS 27+)

## 빌드와 설치
1. GitHub → Actions → Build IPA → Run workflow
2. 완료 후 `PhotoViewer-ipa` 아티팩트 다운로드, 압축 해제
3. SideStore에서 `PhotoViewer.ipa` 설치

## 기능
- 탭: 보관함(메모 검색), 즐겨찾기, 동영상, 움직이는 항목(GIF·WebP), 앨범
- 필터: 미디어 유형(사진·동영상·스크린샷·움직이는 항목), 앨범에 포함되지 않음
- 여러 장 선택(가로로 끌어 연속 선택) → 앨범 추가·이동·제거, 즐겨찾기
- 앨범 생성·이름 변경·삭제 (사진 앱 앨범과 동일)
- 메모: 사진 앱 캡션과 연동
- 아래로 쓸어 닫기, 동영상 끊김 없는 반복 재생

## 다음
- [ ] 별점 1~5와 필터 (iOS 27 PHAsset.rating)
- [ ] 동영상 차례대로 자동 재생
- [ ] 비슷한 영상 묶기
