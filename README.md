# Binzip (빈집)

[홈페이지](https://binzip-app.vercel.app/) · [설치 파일](https://binzip-app.vercel.app/#download) · [호환성 검사](docs/bandizip-format-validation-20261101.md) · [성능 측정](docs/engine-20261227.md) · [빌드 상태](https://github.com/sioaeko/Binzip/actions/workflows/ci.yml)

Binzip은 **Windows, macOS, Linux용 오픈소스 압축 프로그램**입니다. ZIP과 7Z를 만들고 RAR, ALZ, EGG를 포함한 압축 파일을 열 수 있습니다. 압축과 해제는 자체 엔진으로 처리합니다. macOS와 Linux에는 Swift 구현을, Windows에는 C# 구현을 사용합니다.

- **macOS**: SwiftUI/AppKit 네이티브 앱 (`Apps/macOS`)
- **Windows**: C# (.NET 8) + WinUI 3 네이티브 앱 (`Apps/Windows`)
- **Linux**: Swift + GTK 4 네이티브 앱 (`Apps/Linux`)
- **명령줄 도구** `binzip`: macOS/Linux는 Swift (`Sources/binzip`), Windows는 C# (`Apps/Windows/src/Binzip.Cli`)

> Binzip은 독립 프로젝트입니다. 압축 파일을 만들고 풀 때 별도의 압축 프로그램을 설치할 필요가 없습니다.

## 다운로드

| 운영체제 | 설치 파일 | 소스 |
| --- | --- | --- |
| Windows 10 1809 이상 · x64 | [설치 프로그램과 무설치 ZIP](https://binzip-app.vercel.app/#windows) | [WinUI 3 앱과 C# 엔진](Apps/Windows) |
| macOS 13 이상 · Apple Silicon 및 Intel | [Universal DMG](https://binzip-app.vercel.app/#macos) | [macOS 앱](Apps/macOS) · [Swift 엔진](Sources/BinzipEngine) |
| Linux · Debian 및 Ubuntu amd64 | [DEB](https://binzip-app.vercel.app/#linux-build) | [GTK 4 앱](Apps/Linux) · [Swift 엔진](Sources/BinzipEngine) |

홈페이지에서 [예제 ZIP을 미리 보고](https://binzip-app.vercel.app/#features) 원하는 파일을 꺼낼 수 있습니다. 설치 파일을 받은 뒤 [SHA-256 목록](https://binzip-app.vercel.app/downloads/SHA256SUMS.txt)으로 파일을 확인하세요. 웹사이트 소스와 빌드 방법은 [landing](landing/README.md)에 있습니다.

버전 0.2.0은 암호를 입력해 압축 파일을 만들고 여는 기능을 지원합니다. [CI 실행 결과](https://github.com/sioaeko/Binzip/actions/workflows/ci.yml)에서 운영체제별 테스트와 빌드 상태를 확인할 수 있습니다.

## 지원 포맷

| 포맷 | 풀기 | 만들기 | 비고 |
|---|:---:|:---:|---|
| ZIP / ZIPX / JAR / EPUB | ✅ | ✅ | Deflate, Deflate64, BZip2, LZMA, XZ 해제 · ZIP64 · 분할(.z01…) · AES-256/128, ZipCrypto · UTF-8/CP949 이름 |
| 7Z | ✅ | ✅ | LZMA, LZMA2, PPMd, BZip2, Deflate, Copy, BCJ/BCJ2/ARM/ARM64/Delta · AES-256 · 헤더 암호화 · 솔리드 · 분할(.001) · 만들기는 LZMA2(레벨 0은 Copy), 솔리드/비솔리드, AES-256, 파일 이름 암호화 |
| ALZ (알집) | ✅ | – | Store, Deflate, ALZ식 BZip2 · ZipCrypto · 분할(.a00…) · CP949 이름 |
| EGG (알집) | ✅ | – | Store, Deflate, BZip2, LZMA · ZipCrypto, AES-128/256, LEA-128/256 · 분할(.vol1.egg…) · 솔리드 · 주석 |
| RAR (RAR5 / RAR 4.x) | ✅ | – | RAR5 LZ, RAR 2.9/3.x LZ와 PPMd(텍스트), Store · E8/E8E9/Delta/ARM/오디오/트루컬러 필터 · AES-256(RAR5)/AES-128(RAR3) · 헤더 암호화 · 솔리드 · 분할(.part1.rar…, .rar/.r00…) · CRC32/BLAKE2sp 검사 · 주석, 심볼릭 링크 |
| TAR / TGZ / TBZ / TXZ | ✅ | TAR, TGZ, TBZ, TXZ | ustar, GNU 긴 이름, pax |
| GZ / BZ2 / XZ / LZMA | ✅ | GZ, BZ2, XZ | 여러 멤버/스트림을 이어 붙인 파일 지원 · XZ는 LZMA2 + CRC64로 만듭니다 |
| .001 분할 파일 | ✅ | 7Z/TAR | 다른 볼륨을 열어도 첫 볼륨부터 읽습니다 |

아직 지원하지 않는 것: RAR 3.x의 사용자 정의 RarVM 프로그램, RAR 1.5/2.0 압축, EGG의 AZO 압축, ZIP의 PPMd(method 98), ALZ의 "변형 Deflate"(method 3).
EGG는 ESTsoft 명세의 라이선스가 EGG 압축기 개발을 금지하므로 **풀기 전용**입니다. RAR도 unRAR 라이선스 조건에 따라 **풀기 전용**입니다.

## 반디집처럼 쓰기

세 플랫폼이 같은 화면 구성, 같은 명령, 같은 설정, 같은 아이콘을 씁니다.

- 시작 화면: **압축 풀기 / 새로 압축 / 압축 파일 열기** 타일, 끌어다 놓기, 최근 파일(지우기)
- 큰 아이콘 툴바: 열기 · 풀기 ▾ · 새로 압축 · 추가 · 삭제 · 테스트 · 보기 · 코드 페이지 ▾ · 정보, 검색(하위 폴더까지)
- 왼쪽 폴더 트리 + 오른쪽 파일 목록(이름, 원본 크기, 압축 크기, 형식, 수정한 날짜, 방식, CRC32), 오른쪽 클릭 메뉴, 끌어서 꺼내기
- **여기에 풀기 (자동)**: 압축 파일 안에 최상위 항목이 하나면 그대로 풀고, 여러 개면 압축 파일 이름으로 폴더를 만들어 풉니다
- 새로 압축: 형식, 레벨, 분할(CD·FAT32·DVD·직접 입력), 암호(AES-256/128, ZipCrypto), 7Z 파일 이름 암호화와 솔리드
- 진행 창: 일시 정지/계속/취소, 속도와 남은 시간, 덮어쓰기 확인(모두 적용), 암호 다시 묻기
- 설정: 풀 위치, 덮어쓰기, 끝나면 폴더 열기, 진행 창 자동 닫기, 기본 코드 페이지, 테마(시스템/밝게/어둡게), 언어(시스템/English/한국어), 기본 압축 형식·레벨·암호화
- 파일 관리자 메뉴: 여기에 풀기 · 다른 폴더에 풀기 · ZIP으로 압축 · 7Z로 압축 · 새로 압축 (macOS 서비스, Windows 탐색기 오른쪽 클릭, Linux Nautilus 스크립트와 Dolphin 서비스 메뉴)
- 단축키: 열기 Ctrl/⌘+O · 새로 압축 +N · 새 창 +Shift+N · 풀기 +E · 자동 풀기 +Shift+E · 테스트 +T · 정보 +I · 닫기 +W · 검색 +F
- 암호 관리자: 자주 쓰는 암호를 저장해 두면 암호가 걸린 압축 파일을 열 때 묻기 전에 먼저 시도합니다 (Windows는 DPAPI로 암호화, macOS는 로그인 키체인, Linux는 본인만 읽을 수 있는 설정 파일)
- 시스템 파일 무시: 압축할 때와 풀 때 .DS_Store, __MACOSX, ._ 파일, Thumbs.db, desktop.ini 등을 뺍니다 (설정에서 끌 수 있음)
- 한글 파일 이름은 항상 NFC로 저장해 macOS에서 만든 압축 파일도 Windows에서 자모가 분리되지 않습니다
- 오래된 압축 파일의 한글/일본어/중국어 파일 이름 코드 페이지를 자동으로 감지하고 직접 바꿀 수도 있습니다
- 경로 탈출(zip-slip) 차단, Windows 예약 이름 처리, 손상 검사(CRC/MAC)

## 빌드

버전은 저장소 맨 위의 `VERSION` 파일 하나로 정합니다(Swift 쪽은 `Sources/BinzipEngine/Support/Version.swift`가 같은 값이어야 빌드됩니다). 아이콘은 `assets/icons/svg`가 원본이며 `python assets/icons/render.py`로 Windows .ico, macOS .icns, Linux 아이콘과 툴바 PNG를 함께 다시 만듭니다.

macOS와 Linux는 Swift 6 툴체인이 필요합니다.

```bash
swift test
```

macOS: `dist/Binzip.app`과 `dist/Binzip-<버전>-macos.dmg`(Applications 바로가기 포함)를 만듭니다.

```bash
scripts/build-mac-app.sh --universal --dmg
```

범용 앱과 DMG를 빌드하고 Intel·Apple Silicon 코드, 서명, 파일명, ZIP64, 병렬 ZIP 해제 및 macOS 기본 도구와의 호환성까지 확인하려면 `bash scripts/build-and-verify-mac.sh`를 실행하세요. 이미 빌드했다면 `--verify-only`를 붙입니다. 검증에는 Python 3.9 이상과 7-Zip, 임시 디스크 여유 공간 2 GiB가 필요합니다. `7zz` 또는 `7z`가 PATH에 없으면 `BINZIP_7Z`에 실행 파일 경로를 지정하세요.

Linux: 현재 사용자에게 설치하거나(`~/.local`), Debian/Ubuntu용 `dist/binzip_<버전>_<아키텍처>.deb`을 만듭니다. GTK 4 개발 패키지(libgtk-4-dev 또는 gtk4-devel)가 필요하고, .deb에는 Swift 런타임이 함께 들어갑니다. .deb은 빌드한 배포판보다 오래된 glibc에서는 실행되지 않으므로 가장 오래된 대상 배포판에서 만드세요.

```bash
scripts/install-linux.sh
```

```bash
bash scripts/build-linux-deb.sh
```

Arch/Hyprland의 의존 패키지, 파일 연결 확인, Swift 런타임과 배포 시 주의점은 [Linux 빌드·설치 안내](Apps/Linux/BUILDING.md)를 참고하세요.

Windows판은 .NET 8 SDK(또는 그 이상)가 필요합니다. 솔루션 `Apps\Windows\Binzip.sln`을 Visual Studio로 열거나 명령줄에서 테스트합니다.

```bash
dotnet test Apps/Windows/tests/Binzip.Engine.Tests
```

배포용으로는 PowerShell로 다음을 실행해 `dist\windows`에 앱(.NET·Windows App SDK 런타임 포함)과 CLI를 모은 뒤, Inno Setup으로 `packaging\windows\binzip.iss`를 빌드합니다(`dist\Binzip-<버전>-windows-x64-setup.exe`). ARM64용은 `-Runtime win-arm64`를 붙입니다.

```bash
powershell -ExecutionPolicy Bypass -File scripts\stage-windows.ps1
```

Windows CI와 같은 NativeAOT CLI를 만들려면 위 명령에 `-NativeCli`를 붙입니다. Visual Studio의 C++ 데스크톱 빌드 도구가 필요합니다. `-StageName`으로 `dist` 아래의 새 폴더 이름을 지정하면 기존 배포 폴더를 유지할 수 있습니다.

명령줄 도구 예시:

```bash
binzip x -target:auto 사진.egg
```

```bash
binzip a -fmt:zip -p:암호 -v:100m 백업.zip 문서 사진
```

```bash
binzip a -fmt:7z -l:9 -p:암호 -mhe 백업.7z 문서
```

```bash
binzip l -cp:949 오래된.zip
```

## 구조

```
Sources/BinzipEngine/      Swift 압축 엔진 (코덱, 암호, 포맷, 압축 풀기/만들기 작업)
  Codecs/               Inflate/Deflate, BZip2, LZMA/LZMA2 (인코더 포함), XZ 읽기/쓰기, BCJ/BCJ2/Delta, RAR LZ
  Crypto/               SHA-1/256, HMAC, PBKDF2, AES, ZipCrypto, WinZip AES, AES-CBC, BLAKE2sp
  Formats/              ZIP·7Z 읽기/쓰기, ALZ, EGG, RAR, TAR, GZIP
  Archive/              포맷 감지, 분할 볼륨, 코드 페이지, 경로 안전, 작업(Extractor/Compressor/Editor)
Sources/BinzipShared/   Linux UI 공용 (폴더 트리, 한국어/영어 문자열, 설정)
Sources/binzip/         명령줄 도구
Apps/macOS|Linux        네이티브 앱
assets/icons/           세 플랫폼 공용 아이콘 SVG 원본과 렌더러 (.ico, .icns, Linux PNG)
Apps/Windows/           Windows판 (Binzip.sln)
  src/Binzip.Engine/       Windows용 C# 압축 엔진
  src/Binzip.Core/      UI 공용 (폴더 트리, 문자열, 설정, 탐색기 메뉴 등록)
  src/Binzip.App/       WinUI 3 앱
  src/Binzip.Cli/       binzip.exe
  tests/                엔진 테스트 (7-Zip 상호운용 포함)
Tests/BinzipEngineTests/   코덱·암호·작업 회귀 테스트 + 다른 도구(Python, bsdtar, 7-Zip)로 만든 상호운용 픽스처
```

## 엔진 성능 측정

[R4 엔진 성능과 호환성 보고서](docs/engine-20261227.md)에 Windows와 Mac에서 파일 719개를 압축·해제한 시간, ZIP 검사 메모리, 반디집과의 양방향 검증 결과를 정리했습니다. [R3 보고서](docs/engine-20261226.md)에서 앞선 변경과 비교할 수 있습니다. `python3 scripts/check-engine-independence.py`로 Swift와 C# 압축 엔진의 의존성을 검사할 수 있습니다.

아래 명령은 ZIP 압축·편집 및 7z 압축 시간을 비교합니다. 검증할 때 Python과 7-Zip으로 결과를 풀고, 원본과 SHA-256을 대조합니다. `BINZIP_THREADS=1`로 작업 스레드를 하나로 제한할 수 있습니다.

```bash
python3 scripts/benchmark-archive-workloads.py --before /path/to/old/binzip --after /path/to/new/binzip \
  --case zip:source:32 --case edit:source:32 --case 7z:random:128 \
  --repeats 3 --output .build/archives.json
```

`scripts/benchmark-engine.py`는 Python 3.9 이상에서 표준 라이브러리로 고정된 텍스트·난수 데이터를 만들고 릴리스 CLI의 처리 시간을 측정합니다. ZIP/7Z/XZ 압축, ZIP/BZip2/XZ 해제, AES ZIP, 저장 ZIP 추출, 1,000개 소형 파일 검사, 512 MiB TAR 목록 읽기를 포함합니다. 워밍업 후 중앙값과 개별 측정값, 실행 파일·입력 해시, 압축 결과 크기를 JSON으로 저장하고, 생성한 압축 파일은 측정 시간 밖에서 풀어 원본과 비교합니다.

```bash
swift build -c release
python3 scripts/benchmark-engine.py --binary .build/release/binzip --output .build/benchmark.json
```

이전 실행 파일을 보존해 두면 두 버전을 번갈아 실행할 수 있습니다.

```bash
python3 scripts/benchmark-engine.py --binary .build/release/binzip --compare-binary /path/to/binzip-before --repeats 7 --output .build/comparison.json
```

기본 입력은 4 MiB이며 `--size-mib`로 변경할 수 있습니다. 저장 ZIP은 이 크기의 4배입니다. 수치는 프로세스 시작과 파일 입출력을 포함하며, OS 캐시·기기·백그라운드 작업의 영향을 받습니다. TAR 목록 벤치마크는 실제로 데이터를 모두 읽는 처리량이 아니라, 희소 파일의 논리적 크기에 대한 목록 생성 비용을 측정합니다.

## 구현 근거와 호환성 검증

- 압축 알고리즘과 컨테이너 포맷은 공개 명세(RFC 1951/1952, PKWARE APPNOTE, 7z 포맷 문서, xz 명세, ESTsoft EGG 명세, FIPS-197/180-4 등)와 공개된 포맷 설명을 보고 구현했습니다.
- ALZ의 BZip2 변형과 암호 검사 바이트 규칙은 공개 샘플 파일을 블랙박스로 분석해 알아냈습니다. 다른 구현의 소스 코드는 참고하지 않았습니다.
- RAR5 컨테이너는 RARLAB의 "RAR 5.0 archive format" 문서로, RAR 4.x 컨테이너와 압축 해제는 공개된 포맷 설명과 RAR 자체로 만든 아카이브의 블랙박스 분석으로 구현했습니다. unrar/7-Zip/libarchive 소스는 보지 않았습니다.
- 테스트 픽스처 출처는 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)에 있습니다.

## 라이선스

MIT. [LICENSE](LICENSE)를 보세요.
