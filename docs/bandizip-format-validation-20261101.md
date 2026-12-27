# 반디집 압축 형식 호환성 검증 — 2026-11-01

ZIP 손상 수정 빌드로 Windows와 실제 Mac에서 각각 생성한 압축 파일을 Windows의 설치된 반디집으로 검사하고 해제했다. **총 126개 조합 모두 통과했고, 해제한 파일 1,470건의 SHA-256이 원본과 일치했다.** 이번 자료와 옵션 범위에서 추가 손상 오류는 발견되지 않았다.

## 결과

| 생성 형식 | Windows 생성 | Mac 생성 | 검사 옵션 |
|---|---:|---:|---|
| ZIP | 13/13 | 13/13 | 레벨 0/1/6/9, AES-128/256·ZipCrypto, 영문·유니코드 암호, 일반·암호 분할 |
| 7z | 18/18 | 18/18 | 레벨 0/1/6/9, 솔리드 켜기·끄기, 영문·유니코드 암호, 헤더 암호화 켜기·끄기, 분할 |
| TAR | 2/2 | 2/2 | 일반·분할 |
| TAR.GZ (TGZ) | 5/5 | 5/5 | 레벨 0/1/6/9, 분할 |
| TAR.BZ2 (TBZ) | 5/5 | 5/5 | 레벨 0/1/6/9, 분할 |
| TAR.XZ (TXZ) | 5/5 | 5/5 | 레벨 0/1/6/9, 분할 |
| GZ | 5/5 | 5/5 | 레벨 0/1/6/9, 빈 파일 |
| BZ2 | 5/5 | 5/5 | 레벨 0/1/6/9, 빈 파일 |
| XZ | 5/5 | 5/5 | 레벨 0/1/6/9, 빈 파일 |
| **합계** | **63/63** | **63/63** | 실패·건너뜀·해시 불일치 0 |

레벨은 Binzip CLI에 전달한 값이다. 형식별 내부 매핑은 다를 수 있다. 모든 옵션의 데카르트 곱을 검사한 것은 아니며, 정확한 조합은 각 생성 폴더의 `cases.json`에 있다. 분할 크기는 128 KiB이다.

## 실제 검증 방법

1. Windows C# 엔진 및 Mac의 Swift 엔진으로 각각 63개 압축을 생성했다.
2. Mac 결과를 Windows로 복사하고 전송 전후 아카이브 SHA-256을 대조했다.
3. 각 파일에 설치된 반디집 콘솔 `bz t`와 `bz x`를 실행했다. 필요한 중간 TAR 파일도 반디집으로 검사·해제했다.
4. 원본과 해제 결과의 파일·폴더 목록을 비교하고, 모든 파일의 SHA-256을 대조했다. 파일명은 Unicode NFC로 정규화하여 비교했다.
5. 최종 126개 검사는 매번 새 해제 폴더에서 실행했다. 이전 PASS 결과나 기존 해제 파일을 재사용하지 않았다.

다중 파일 입력에는 파일 15개와 하위 폴더 3개가 있다. 빈 파일·빈 폴더, 1바이트 파일, 한글·일본어·이모지 이름, 긴 파일명, 65,535/65,536/1,048,577바이트 난수 파일, 약 2 MiB 반복 데이터, 이전 ZIP 오류를 재현했던 편향 분포 입력 7개를 포함한다. 단일 스트림에는 약 2.1 MB의 혼합 데이터와 빈 파일을 사용했다.

Windows와 Mac의 실제 입력 파일 내용은 모두 동일하다. `tree-manifest.json`은 운영체제의 줄바꿈 차이로 파일 해시는 다르지만 JSON 내용은 동일하다. 플랫폼당 파일 비교 횟수는 735건이다.

### 반디집의 중간 아카이브 처리

반디집 콘솔은 일부 TAR 계열을 한 번에 최종 파일까지 해제하지 않는다. 이번 실행에서 일반 TBZ/TXZ는 중간 `tree.tar`가 나왔고, 분할 TAR/TBZ/TXZ의 `.001`은 병합된 `tree.tar`, `tree.tar.bz2`, `tree.tar.xz`가 나왔다. 해당 중간 파일을 반디집으로 다시 해제하면 원본과 일치했다.

처음 검증 스크립트가 분할 파일의 중간 아카이브를 최종 결과로 판단해 3개를 실패로 표시했지만, 당시 반디집 자체 오류는 없었다. 중간 파일을 처리하도록 검증 스크립트를 보강한 뒤 전체를 새 폴더에서 재검사했다. 이는 이번에 발견한 압축 엔진 손상 오류가 아니다. 초기 결과는 해당 케이스의 `verification-initial.json`에 보존했다.

### 오류 검출 대조 검사

정상 ZIP·7z·TXZ를 별도 복사하고 압축 데이터 1바이트씩 변경했다. 반디집은 3개 모두 종료 코드 2로 거부했다. 정상 검증용 아카이브는 변경하지 않았다.

## 사용한 빌드

- 반디집: `C:\Program Files\Bandizip\bz.exe`, **7.43 Beta x64**, 파일 버전 `7.43.0.1`.
- Windows 생성기: `dist/windows-cli-zip-fix-20261101/binzip.exe`.
- Mac 생성기: 기존 Mac의 `dist/Binzip.app/Contents/Helpers/binzip`. Universal 실행 파일의 ARM64 부분을 실제 실행했다.
- 두 생성기 모두 [ZIP 호환성 수정](zip-compatibility-fix-20261101.md)이 포함된 빌드이다. 이번 추가 검증에서는 압축 엔진을 변경하지 않았다.

| 실행 파일 | SHA-256 |
|---|---|
| 반디집 bz.exe | `3e0216ba4c24e46b9096264c71125f0fbcbf2869ac8be0ac4aa8d3eb6ca835b9` |
| Windows binzip.exe | `57af83d196c57d9beeaaa64d7adac8a709062aebe4e4815eda1e210f0f4f2b1f` |
| Mac Universal binzip | `454362fe7f76f59608a5e0dd026413d03bd48318f41a5aa08508fe4f45eb2506` |

## 로그와 재실행

- [Windows 전체 결과](../dist/format-compat-20261101/windows/verification-results.json)
- [Mac 전체 결과](../dist/format-compat-20261101/format-compat/verification-results.json)
- [손상 파일 대조 결과](../dist/format-compat-20261101/negative-controls/results.json)
- [검증 스크립트](../scripts/verify-bandizip-formats.py)

각 결과의 `verification_directory`에는 이번 실행의 검사·해제 로그와 해제 파일이 있다. `creation.json`에는 생성 옵션, 종료 코드, 생성 실행 파일과 각 분할 볼륨의 SHA-256이 있다. 암호는 이 테스트를 위한 공개 합성 문자열이다.

저장소 루트에서 아래 순서로 실행한다. 새 빌드나 입력 자료를 검증할 때는 반드시 새 출력 폴더를 사용한다.

```powershell
python scripts/verify-bandizip-formats.py prepare dist/format-compat-new/windows
python scripts/verify-bandizip-formats.py create dist/format-compat-new/windows --exe dist/windows-cli-zip-fix-20261101/binzip.exe
python scripts/verify-bandizip-formats.py verify dist/format-compat-new/windows --bz "C:\Program Files\Bandizip\bz.exe"
```

Mac에서는 `prepare`와 `create`를 Python 3으로 실행한 뒤 해당 출력 폴더 전체를 Windows로 복사하여 `verify`를 실행한다. `create`는 동일 실행 파일로 생성한 기존 결과를 재사용할 수 있고, `verify`는 항상 새 해제 폴더에서 실제 검사한다.

## 검증 경계

이번 결과는 위 합성 자료와 126개 조합에 대한 실제 호환성 증거이다. 4 GiB 초과 파일·ZIP64 경계, 65,535개 초과 엔트리, 대용량 사전, 심볼릭 링크·권한 보존, 앱 GUI 조작은 이번 검사에 포함하지 않았다. Mac Intel 실행과 Linux 생성 결과도 이번에는 검사하지 않았다. RAR·ALZ·EGG는 생성 지원 형식이 아니므로 생성 호환성 표에 포함하지 않았다.
