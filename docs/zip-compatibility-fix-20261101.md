# ZIP 손상 오류 수정 — 2026-11-01

Windows와 Mac에서 만든 일반 ZIP을 반디집이 손상으로 판정한다는 보고를 조사했다.
암호와 분할을 사용하지 않은 합성 입력에서도 같은 오류를 재현했다.
사용자의 실제 실패 ZIP은 제공받지 않았으므로, 그 파일 자체의 원인까지 확정한 것은 아니다.

## 원인과 수정

Swift `huffmanLengths`와 C# `HuffmanBuilder.Lengths`는 깊은 허프먼 코드를 길이 제한에
맞게 자른 뒤, 개별 코드를 늘려 코드 중복만 제거했다. 이 과정에서 Kraft 합이 정확히
1이 되지 않아 불완전한 코드표를 만들 수 있었다. Binzip의 자체 해제기는 이를 허용했지만,
반디집과 zlib는 거부했다. zlib의 [코드표 검증](https://github.com/madler/zlib/blob/master/inftrees.c)은
중복된 코드표와 불완전한 코드표를 각각 거부한다.

두 구현 모두 길이별 리프 개수를 재배치해 초과량을 한 단위씩 줄이도록 수정했다.
다중 심볼 트리는 완전한 상태를 유지하며, 제한을 넘지 않는 기존 트리는 바뀌지 않는다.
같은 함수를 쓰는 BZip2를 포함해 전체 엔진 테스트를 실행했다.

## 재현과 검증

- 기존 2026-10-22 Windows CLI: 합성 입력 400개 중 7개를 반디집이
  `0xa0000016: Data Error - This file is broken`으로 거부했다.
- Python zlib: 같은 7개를 `invalid code lengths set`으로 거부했다.
- 새 Windows 회귀 테스트: 수정 전 6개 실패·1개 통과, 수정 후 7개 통과.
- Windows Release 전체 엔진 테스트: 262개 통과, 실패·건너뜀 0개.
- 실제 macOS의 Swift Release 전체 테스트: 118개 통과, 실패·건너뜀 0개.
- 수정된 Windows CLI가 만든 400개 ZIP 항목: 반디집·7-Zip·Python 검사 통과.
  반디집으로 해제한 400개 모두 원본과 SHA-256 일치.
- 수정된 Mac ARM64 CLI가 만든 동일 400개 ZIP 항목: Windows로 가져와
  반디집·7-Zip·Python 검사 통과. 반디집으로 해제한 400개 모두 SHA-256 일치.
- Windows 앱과 자체 런타임을 포함하는 포터블 빌드 생성.
- Mac Universal 앱·CLI·DMG 생성, ad-hoc 코드 서명 검증 통과.
  DMG 내부 앱과 CLI 각각 x86_64와 arm64를 포함하며 Mach-O 최소 OS는 모두 13.0.

검증 대상 반디집은 이 PC에 설치된 7.43 Beta x64의 `bz.exe`다.
실제 화면을 조작하는 GUI 검증은 수행하지 않았다. Mac 빌드 호스트는 ARM64이며
`arch -x86_64` 실행은 `Bad CPU type in executable`로 거부됐다.
따라서 Intel 바이너리는 빌드·포함 확인까지이며 Intel 실행 검증은 아직 없다.
Windows의 Swift 테스트는 로컬 MSVC 링크 라이브러리 부족으로 실행하지 못했으며,
대신 사용자가 승인한 기존 Mac의 분리된 작업 폴더에서 Swift 전체 테스트를 수행했다.

## 산출물과 로그

- `dist/Binzip-0.2.0-windows-x64-zipfix-20261101.zip`
- `dist/Binzip-0.2.0-macos-universal-zipfix-20261101.dmg`
- `dist/Binzip-zipfix-20261101.SHA256SUMS.txt`
- `dist/Binzip-macos-zip-fix-source-20261101.tar.gz`
- `dist/zip-compat-20261101/`: 이전 실패 ZIP, 수정 ZIP, 반디집 검사·해제 로그,
  SHA-256 대조 결과 JSON, Windows TRX, Mac 테스트·빌드 로그.

앱 표시 버전은 0.2.0을 유지한다. 배포 파일명의 `zipfix-20261101`로 수정본을 구별한다.
이전 DMG와 설치 파일은 보존했으며 수정본으로 덮어쓰지 않았다.
기존에 생성한 ZIP은 자동으로 수정되지 않으므로 원본 입력으로 다시 압축해야 한다.
회귀 입력은 `Tests/BinzipEngineTests/Fixtures/regressions/`에 재현 방법과 함께 보관했다.
