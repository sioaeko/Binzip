# Linux 빌드와 설치

저장소 루트에서 실행합니다. Swift 6 툴체인과 GTK 4 개발 파일이 필요합니다.

## Arch Linux / Hyprland 준비

```bash
sudo pacman -Syu --needed base-devel clang gtk4 pkgconf shared-mime-info desktop-file-utils xdg-utils perl-file-mimeinfo 7zip
swift --version
pkg-config --modversion gtk4
command -v 7z
```

Swift는 별도로 준비해야 합니다. [Swift의 Linux 설치 안내](https://www.swift.org/install/linux/)를 참고하되, 선택한 툴체인과 현재 배포판의 라이브러리가 호환되는지 확인하세요. 보고된 Arch 설치에서는 사용자 폴더의 **Swift 6.1.3과 빌드용 호환 라이브러리**로 빌드했습니다. 해당 호환 라이브러리의 목록과 경로는 이 저장소에 없으므로, 위 패키지 설치만으로 같은 환경이 완성된다고 보장하지 않습니다.

[perl-file-mimeinfo](https://archlinux.org/packages/extra/any/perl-file-mimeinfo/)는 `mimetype`과 `mimeopen`을 제공합니다. Arch의 [xdg-utils](https://archlinux.org/packages/extra/any/xdg-utils/)는 이를 `xdg-open`의 일반 데스크톱 지원용 선택 의존성으로 명시합니다. Hyprland 설치 사례에서는 이 패키지가 없을 때 ALZ·EGG가 일반 바이너리로 판별됐습니다. `7zip`은 외부 도구 호환성 테스트에 사용합니다.

Debian/Ubuntu에서는 GTK 개발 패키지가 `libgtk-4-dev`, Fedora에서는 `gtk4-devel`입니다. `.deb` 생성에는 Debian/Ubuntu의 `dpkg-dev`도 필요합니다.

## 테스트와 Release 빌드

```bash
swift test
swift build -c release --product binzip
swift build --package-path Apps/Linux -c release
```

`SevenZipWriterTests`는 `7zz` 경로들과 `/usr/bin/7z`를 찾습니다. 도구가 없으면 외부 호환성 테스트가 건너뛰어지므로 성공 개수뿐 아니라 skip 메시지도 확인하세요. Arch의 [7zip 패키지](https://archlinux.org/packages/extra/x86_64/7zip/)를 설치한 뒤 다음처럼 따로 실행할 수 있습니다.

```bash
swift test --filter SevenZipWriterTests
```

## 설치와 실행 경로

```bash
bash scripts/install-linux.sh
"$HOME/.local/bin/binzip-gtk"
```

설치 스크립트는 Release 빌드 후 앱, CLI, 아이콘, MIME 등록, Dolphin 메뉴와 사용자용 Nautilus 스크립트를 설치합니다. 생성된 실행 항목에는 절대경로를 기록하므로 그래픽 세션의 PATH에 `~/.local/bin`이 없어도 실행 파일을 찾을 수 있습니다.

| 설치 모드 | 실행 항목에 기록되는 경로 |
|---|---|
| 기본 사용자 설치 | 현재 사용자의 `$HOME/.local/bin/binzip-gtk` 절대경로 |
| `--system` | `/usr/local/bin/binzip-gtk` |
| `--stage DIR`로 `.deb` 준비 | `/usr/bin/binzip-gtk` |

시스템 설치에는 해당 위치의 쓰기 권한과 설치 명령에서 사용할 수 있는 Swift 툴체인이 필요합니다. `--stage`는 패키징용 디렉터리에 파일을 모으며, 그 임시 디렉터리를 실행 경로에 넣지 않습니다. Nautilus 스크립트는 기본 사용자 설치에서만 생성합니다.

주 창에는 GTK 헤더바가 있어 Hyprland에서도 제목과 창 제어 버튼을 표시합니다. 제목은 열린 압축 파일명을 따르고 버튼 배치는 GTK 설정을 따릅니다. 설정·암호·진행 창 등에 사용하는 공통 `makeWindow()`에는 이 변경을 적용하지 않았습니다.

## 파일 연결 확인

사용자 설치 후, 아래 파일명은 실제 검사할 파일 경로로 바꿉니다.

```bash
update-mime-database "$HOME/.local/share/mime"
update-desktop-database "$HOME/.local/share/applications"
desktop-file-validate "$HOME/.local/share/applications/io.github.binzip.Binzip.desktop"
mimetype --brief "/path/to/sample.alz"
xdg-mime query filetype "/path/to/sample.alz"
xdg-mime query default application/x-alz
xdg-mime query default application/vnd.rar
```

ALZ·EGG가 `application/octet-stream`으로 나오면 MIME 등록 파일(`~/.local/share/mime/packages/binzip.xml`), 캐시 갱신 결과, `perl-file-mimeinfo` 설치 상태부터 확인하세요. 앱과 Dolphin의 해제 메뉴는 RAR 별칭 `application/vnd.rar`, `application/x-rar`, `application/x-rar-compressed`도 등록합니다.

설치 스크립트는 기존 기본 앱을 변경하지 않습니다. Binzip을 기본 앱으로 선택하려면 파일 관리자의 “다른 프로그램으로 열기/기본 프로그램” 메뉴를 사용하거나, 원하는 MIME만 명시적으로 지정합니다. 예를 들어 다음 명령은 ALZ의 기본 앱만 변경합니다.

```bash
xdg-mime default io.github.binzip.Binzip.desktop application/x-alz
xdg-open "/path/to/sample.alz"
```

## Swift 런타임과 배포

일반 사용자·시스템 설치는 빌드에 사용한 툴체인의 Swift 런타임을 참조할 수 있습니다. 빌드 성공 뒤에도 툴체인이나 호환 라이브러리를 옮기거나 삭제하기 전에 설치된 바이너리의 의존성을 확인해야 합니다.

```bash
ldd "$HOME/.local/bin/binzip-gtk"
ldd "$HOME/.local/bin/binzip"
readelf -d "$HOME/.local/bin/binzip-gtk" | grep -E 'NEEDED|RPATH|RUNPATH'
```

`not found`가 없어야 하며, `ldd`에 나온 사용자 폴더 경로가 실행 시에도 유지되는지 확인하세요. 터미널에서만 설정한 라이브러리 환경 변수가 필요한 경우에는 파일 관리자에서도 직접 실행해 확인해야 합니다. 절대 실행 경로는 프로그램을 찾는 문제를 해결하지만 라이브러리 의존성을 대신 설치하지는 않습니다.

Debian/Ubuntu 배포 패키지는 별도 스크립트로 만듭니다.

```bash
bash scripts/build-linux-deb.sh
```

이 스크립트는 Swift 런타임 라이브러리를 `/usr/lib/binzip`에 모으고 Binzip의 RUNPATH를 `$ORIGIN/../lib/binzip`으로 설정합니다. GTK·glibc 등 배포판 라이브러리는 여전히 필요합니다. Arch에서 준비한 호환 라이브러리까지 자동으로 패키징된다고 가정하지 마세요. 가장 오래된 대상 배포판에서 만들고, 빌드 툴체인이 없는 대상 환경에서 CLI·GTK 실행과 파일 관리자 실행을 확인해야 합니다. `.deb`은 Arch 설치 패키지가 아닙니다.

## 확인된 범위

2026-10-27에 전달받은 Linux 설치 보고에서는 초기 엔진 테스트 **109개 통과·6개 건너뜀·실패 0개**, ZIP·7Z·TAR 계열 압축·해제와 외부 도구 호환성을 확인했습니다. 주 창 헤더바 추가 후에는 Release 빌드, 파일명 제목 표시, 닫기 버튼으로 정상 종료를 확인했습니다.

위 결과는 외부 Linux PC에서 전달받은 검증 기록입니다. 원본 저장소에 설치 스크립트·MIME·테스트 탐색 보강을 반영한 현재 변경본 전체를 Windows 작업 환경에서 Linux로 다시 빌드하거나 실행한 결과는 아닙니다. 특히 `/usr/bin/7z` 탐색 추가 후에는 이전에 건너뛴 테스트가 실제로 실행되는지 Linux에서 다시 확인해야 합니다.
