# Binzip Windows 아이콘

UI 아이콘 16개와 앱·압축 문서 아이콘 2개입니다. SVG가 원본이며 PNG와 ICO는 `render.py`로 재생성합니다. 현재 앱 코드와 기존 Assets는 변경하지 않았습니다.

## 결과물

- `svg/`: SVG 원본 18개. 외부 참조, 비트맵, 폰트, `<text>` 없음.
- `png/`: 투명 RGBA PNG 272개. 크기는 16, 20, 24, 32, 48, 64, 96, 256px.
  - 기본: `<name>-<size>.png`
  - UI 다크 테마: `<name>-dark-<size>.png`
  - 앱·문서 아이콘은 두 테마에서 같은 색상을 사용합니다.
- `ico/Binzip.ico`, `ico/Archive.ico`: 각각 16, 20, 24, 32, 40, 48, 64, 96, 128, 256px 프레임.
- `preview.png`: 모든 아이콘의 48px 라이트·다크 비교와 주요 아이콘의 실제 소형 크기.
- `preview-sizes.png`: 모든 아이콘의 실제 16–64px 비교.
- `manifest.json`: 출력 개수, ICO 크기, 생성 파일 SHA-256과 검증 결과.

## 이름과 용도

| SVG 이름 | 용도 | 색상 |
|---|---|---|
| open | 압축 파일 열기, 주황 폴더 | orange |
| extract | 압축 해제, 트레이 밖으로 올라가는 화살표 | green |
| new-archive | 새 압축, 손잡이 홈이 있는 보관함 | blue |
| add | 파일 추가, 겹친 사각형과 + | teal |
| delete | 삭제, 뚜껑과 세 개의 홈이 있는 휴지통 | red |
| test | 무결성 검사, 방패와 체크 | purple |
| view | 파일 미리보기, 눈 | indigo |
| code-page | 파일명 인코딩 선택, A가 있는 사전 | brown |
| info | 압축 파일 정보, i | gray |
| settings | 설정, 톱니바퀴 | gray |
| success | 작업 완료, 체크 원 | green |
| cancelled | 작업 취소, × 원 | gray |
| warning | 경고·부분 성공, 느낌표 삼각형 | orange |
| modify | 압축 파일 수정, 사각형 위 연필 | blue |
| lock | 암호화, 자물쇠 | orange |
| folder-small | 파일 목록 폴더 | folder |
| app | 앱·작업 표시줄 아이콘 | 공통 브랜드 색상 |
| archive-document | 연결된 압축 파일 형식 아이콘 | 공통 브랜드 색상 |

## 색상과 그리드

두 톤은 불투명한 명시적 색상입니다. 작은 기호의 흰색은 `#FFFFFF`이며, UI 아이콘에는 외곽선·그림자·그라데이션이 없습니다.

| 색상 | 라이트 주색 | 라이트 보조색 | 다크 주색 | 다크 보조색 |
|---|---|---|---|---|
| orange | #FF9500 | #FFD194 | #FF9F0A | #FFCC80 |
| green | #28B04B | #A5E5B4 | #30D158 | #9DE9B1 |
| blue | #007AFF | #9ACBFF | #0A84FF | #9CCFFF |
| teal | #1FA2B8 | #A5E1EA | #40C8E0 | #A1E7F2 |
| red | #FF3B30 | #FFB3AE | #FF453A | #FFB8B3 |
| purple | #AF52DE | #DCB5F0 | #BF5AF2 | #E2B8F8 |
| indigo | #5856D6 | #BBB9EE | #7D7AFF | #C7C5FF |
| brown | #A2845E | #D8C9B5 | #AC8E68 | #DCCDBB |
| gray | #8E8E93 | #CFCFD4 | #98989D | #D3D3D8 |
| folder | #F4B400 | #F9DB87 | #FFC433 | #FFDE8A |

- UI는 `viewBox="0 0 24 24"`, 사방 2px 안전 영역, 좌표 0.5px 간격을 따릅니다. 주된 사각형 모서리는 반경 2–3px이고, 작은 홈과 톱니의 반경은 크기에 맞게 줄였습니다.
- 원·방패·삼각형은 형태에 맞게 면적을 조정했습니다. 가로로 긴 눈과 폴더를 억지로 정사각형 안에 늘리지 않았습니다.
- 앱·문서는 256 그리드입니다. 앱 타일과 문서의 하단 밴드는 `#3366FA → #7342ED` 대각 그라데이션, 지퍼는 `#FF9E1A`, 이빨은 `#DB6B00`, 손잡이는 `#21294D`입니다.
- 앱은 흰 보관함과 옅은 회색 뚜껑을, 문서는 흰 종이와 접힌 모서리를 사용합니다. 앱 내부 깊이 표현만 약한 그림자를 사용합니다.
- 앱·문서 SVG의 `@media (max-width: 24px)`는 `.detail` 대신 `.compact` 지퍼를 표시합니다. 16/20/24px 프레임에는 굵은 지퍼 이빨 3개만 남기며, ICO도 각 크기를 개별 렌더링해 이 처리를 보존합니다.

## 다시 만들기

저장소 루트에서 실행합니다. Python 3.12와 Pillow 12.2만 사용하며 패키지 설치나 외부 실행 파일은 필요하지 않습니다.

```console
python assets/icons/render.py
python assets/icons/render.py --verify-only
```

렌더러는 SVG XML을 직접 읽습니다. 절대 좌표 `M/L/H/V/C/Q/Z`, 둥근 rect, circle/ellipse, 그룹의 fill, fill-opacity, nonzero/evenodd 채움과 두 스톱의 linearGradient를 지원합니다. 곡선을 세분화하고 스캔라인의 winding으로 면을 채운 뒤 4배 크기 이미지를 Lanczos로 줄입니다. 아이콘마다 별도의 Pillow 도형을 다시 정의하지 않으므로 SVG를 고치면 PNG와 ICO에도 같은 도형이 반영됩니다.

다크 색상은 각 UI SVG의 `data-primary`/`data-secondary`와 `data-dark-primary`/`data-dark-secondary` 쌍으로 치환합니다. SVG를 직접 앱에 사용하는 경우에도 이 색상 쌍을 사용하면 됩니다. SVG 외의 폰트 사용은 미리보기의 이름표에만 있습니다.

매 실행 시 PNG의 크기·RGBA·투명 영역을 확인하고, 모든 PNG 및 ICO 내부 20개 프레임의 픽셀을 해당 SVG의 크기별 렌더링과 대조합니다. 지원하지 않는 SVG 기능은 오류로 처리합니다. 범용 SVG 엔진이 아니므로 원본 수정 시 지원하는 요소만 사용하세요.

## 적용 경계

이번 작업은 이 `icons/` 디렉터리의 제작·검증만 포함합니다. `Pictogram.cs`, 기존 앱 Assets, 파일 연결, 테마 전환 코드는 아직 연결하지 않았습니다. 적용할 때 `PictogramKind`와 위 이름을 매핑하고, 테마별 PNG 선택 및 `Binzip.ico`·`Archive.ico` 교체를 수행하면 됩니다. 설치·커밋·푸시는 수행하지 않았습니다.
