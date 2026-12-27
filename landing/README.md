# Binzip 랜딩 페이지

[공개 페이지](https://binzip-app.vercel.app/) · [GitHub 저장소](https://github.com/sioaeko/Binzip)

[첫 화면](index.html)에서 파우치를 누르면 파일을 넣고 지퍼를 닫는 장면을 볼 수 있습니다. 운영체제를 바꾸려면 다운로드 버튼 오른쪽의 화살표를 누르세요. 모바일과 지원 여부가 불분명한 환경에서는 전체 다운로드 목록으로 이동합니다.

## 미리보기와 배포

배포 ZIP은 루트에 `index.html`이 있는 정적 사이트입니다. 전부 푼 뒤 그 파일을 열면 오프라인으로도 실행됩니다. 소스에서 다시 만들 때는 저장소 루트에서 Python 3.10 이상으로 다음 명령을 실행합니다.

```bash
python landing/build.py --fetch
python landing/verify.py
python landing/preview.py
```

기본 미리보기 주소는 [127.0.0.1의 4183번 포트](http://127.0.0.1:4183/)입니다. 이 서버는 빌드된 ZIP 내부의 파일만 제공합니다. 종료는 Ctrl+C입니다. 서버 실행 중 Windows에서 ZIP을 교체하려면 먼저 미리보기를 종료하세요.

- 새로 복제한 저장소에서는 `--fetch`로 빠진 파일만 공식 홈페이지에서 받습니다. 각 파일의 SHA-256이 저장소의 목록과 일치해야 미리보기 폴더에 저장합니다. 파일이 모두 있으면 옵션을 빼고 오프라인으로 빌드할 수 있습니다.
- `build.py`는 `dist/`에서 `releases.sha256`에 고정된 7개 파일을 읽습니다. `--source`로 다른 디렉터리도 지정할 수 있습니다. 배포 ZIP에서 꺼낸 `downloads/`도 입력으로 쓸 수 있습니다.
- 검사한 파일은 로컬 미리보기용 `landing/downloads/`로 복사됩니다. 설치 파일과 오프라인 전용 `assets/sample-local.js`는 빌드에서 생성되며 Git에서 제외됩니다.
- 결과물은 `dist/Binzip-landing-0.2.0-r4.zip`입니다. `--out`으로 출력 폴더를 지정할 수 있습니다.
- `verify.py`는 빌드한 ZIP을 루프백 주소에서 읽어 파일과 MIME 형식, 체크섬, 성능 수치, 공유 주소 설정을 검사합니다.
- 공개 도메인이 있으면 빌드 시 `--base-url`에 사이트 루트 URL을 지정하세요. 하위 경로도 지원합니다. 이 옵션이 배포본의 표준 URL과 공유용 이미지의 절대 주소를 추가합니다. 원본 HTML은 그대로 유지됩니다.
- 정적 호스팅에는 배포 ZIP의 내용만 올리세요. `.webp`는 `image/webp`, `.woff2`는 `font/woff2`로 제공하고 `downloads/`는 첨부 파일로 전달합니다. 가장 큰 개별 파일은 약 69.3 MB입니다.

## 편집용 ZIP과 동작 테스트

`Binzip-landing-source.zip`에는 편집용 파일과 예제가 들어 있습니다. 내려받을 설치 파일은 별도의 배포 ZIP에 있습니다. 두 ZIP을 서로 다른 폴더에 푼 경우 편집본의 `landing`이 보이는 위치에서 `python landing/build.py --source "../배포본/downloads"`처럼 실제 경로를 지정하세요. 이후 `python landing/verify.py`로 새 배포본을 검사할 수 있습니다.

버튼과 예제 동작도 검사하려면 Node.js 25.9와 jsdom 26.1.0으로 확인한 다음 명령을 사용하세요. 이 두 도구는 테스트에만 필요합니다. 테스트는 `build.py`로 만든 오프라인 스크립트를 사용합니다. 편집용 ZIP에는 이 스크립트도 포함되어 있습니다.

```bash
npm install --prefix landing/tests --no-save --no-package-lock --ignore-scripts jsdom@26.1.0
node --test landing/tests/landing.test.mjs
```

운영체제 추천, GitHub 링크 세 곳, 메뉴와 키보드 이동, 성능 수치, 애니메이션, 예제 ZIP의 HTTP 및 오프라인 동작을 검사합니다. 파일 저장은 브라우저가 넘겨주는 데이터의 해시까지 확인합니다. 실제 브라우저에서의 저장 위치와 레이아웃은 별도로 확인해야 합니다.

## 배포 파일 교체

현재 Windows 10 1809 이상 x64용 R4 설치 프로그램과 무설치 ZIP, macOS 13 이상 Universal R4 DMG와 빌드용 소스, Linux amd64 R4 DEB와 빌드용 소스, 검증 자료가 포함됩니다. Windows 설치 파일은 코드 서명 전입니다. Mac 앱은 임시 서명 상태이며 Apple 공증은 받지 않았습니다. Intel 실행 파일이 들어 있으며 실행 검증 환경은 Apple Silicon입니다. Linux 패키지에는 Swift 런타임이 들어 있습니다.

파일을 교체할 때는 `index.html`의 파일명과 크기, 플랫폼별 설명, `releases.sha256`을 함께 갱신하세요. `main.js`의 첫 다운로드 버튼은 아래쪽 다운로드 목록의 주소와 설명을 읽어 옵니다.

## 예제와 측정값

- `assets/binzip-sample.zip`은 Binzip Windows R4 CLI로 만든 예제입니다. 웹 체험은 이 예제의 네 항목을 읽고 브라우저의 Deflate 압축 해제 기능과 CRC-32 검사로 결과를 확인합니다. 개인 파일을 입력받거나 외부로 전송하지 않습니다.
- HTTP에서는 사용자가 체험 버튼을 눌렀을 때 ZIP을 읽습니다. 파일로 직접 열면 같은 ZIP에서 생성된 로컬 스크립트를 로드합니다. 지원되지 않는 환경에서도 예제 ZIP을 따로 내려받을 수 있습니다.
- `main.js`의 속도 비교는 검증 자료에 포함된 `benchmarks-zip-r3-r4.json`의 `zip-tree:file`을 사용합니다. 719개 파일을 레벨 6으로 압축한 5회 중앙값입니다. Windows 앱 항목은 앱 엔진 DLL을 CLI에서 호출한 결과입니다. 반디집과의 호환성 수치와 예외는 검증 자료의 `REPORT.md`에 있습니다.
- 사용자가 파우치를 누른 뒤에만 동작 프레임 25장을 읽습니다. 동작 줄이기나 데이터 절약 설정이 켜져 있으면 열림과 닫힘 상태만 보여 줍니다.

## 디자인과 자산

파일을 압축하는 일을 지퍼를 닫는 동작으로 보여 주기 위해 파우치를 직접 모델링했습니다. 앱 화면 중심 구성과 기능 목록 중심 구성도 검토했습니다. 첫 화면의 그래픽으로 파일을 다루는 제품임을 전달하고, 그 아래에 실제 예제를 두어 설치 전에 체험할 수 있게 했습니다.

참고 사이트는 [VBASE](https://vbase.studio/), [Cue](https://www.cuedesign.space/), [Panelo UI](https://www.paneloui.com/), [Tenon UI](https://tenonui.xyz/)입니다. 큰 제목의 리듬과 상호작용, 다운로드와 체험 동작의 배치에 참고했습니다.

- 로고와 툴바 아이콘은 이 저장소의 `assets/icons/`에서 가져왔습니다. 입체 파우치와 확장자 8종은 Blender로 제작했고 구름은 볼륨 렌더링으로 생성했습니다. 편집 파일은 별도의 `Binzip-landing-artwork.zip`에 있습니다.
- 본문은 [Pretendard Variable 1.3.9](https://github.com/orioncactus/pretendard/releases/tag/v1.3.9)의 일부 글자를 추려 이름을 바꾼 Binzip Sans입니다. 영문에는 [Manrope](https://github.com/google/fonts/tree/main/ofl/manrope), 손글씨에는 [Gaegu](https://github.com/google/fonts/tree/main/ofl/gaegu)를 사용했습니다. 라이선스 전문은 `assets/type/`에 있습니다.
- 새 문구를 추가했다면 `fonttools[woff]`가 설치된 Python 환경에서 `python landing/subset-fonts.py 경로/내보낸그래픽/fonts`를 실행한 다음 다시 빌드하세요. `fonts`는 그래픽 ZIP에 포함되어 있습니다.
- 웹페이지 런타임에는 별도 패키지와 외부 CDN이 필요하지 않습니다.
