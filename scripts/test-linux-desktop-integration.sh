#!/bin/bash
# Checks launcher generation with stub binaries; does not build Swift or install system files.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
source "$ROOT/scripts/linux-desktop-integration.sh"
mkdir -p "$ROOT/dist"
TEST_ROOT="$(mktemp -d "$ROOT/dist/linux-integration-test.XXXXXX")"
cleanup() {
  # Only remove the exact temporary directory created inside this checkout.
  case "$TEST_ROOT" in "$ROOT"/dist/linux-integration-test.*) rm -rf -- "$TEST_ROOT" ;; esac
}
trap cleanup EXIT
assert_equal() {
  if [ "$1" != "$2" ]; then
    printf 'FAIL: %s\nExpected: %s\nActual:   %s\n' "$3" "$2" "$1" >&2
    exit 1
  fi
}

assert_equal "$(binzip_desktop_exec_path '/usr/bin/binzip-gtk')" '"/usr/bin/binzip-gtk"' 'system executable'
assert_equal "$(binzip_desktop_exec_path "/home/test user/O'Brien/binzip-gtk")" '"/home/test user/O'"'"'Brien/binzip-gtk"' 'spaces and apostrophe'
assert_equal "$(binzip_desktop_exec_path '/home/$cash/`tick`/100%/binzip-gtk')" '"/home/\\$cash/\\`tick\\`/100%%/binzip-gtk"' 'desktop command and field escaping'
assert_equal "$(binzip_desktop_exec_path '/home/a\b"c/binzip-gtk')" '"/home/a\\\\b\\"c/binzip-gtk"' 'desktop two-layer escaping'
for invalid in 'relative/binzip-gtk' '/home/a=b/binzip-gtk' $'/home/a\nb/binzip-gtk'; do
  if binzip_desktop_exec_path "$invalid" >/dev/null 2>&1; then
    printf 'FAIL: accepted invalid desktop executable\n' >&2; exit 1
  fi
done

# Read every action independently from the template and check the rendered command's suffix.
check_desktop() {
  local template="$1" rendered="$2" executable="$3" expected actual line
  expected=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in Exec=binzip-gtk*)
      expected+="Exec=\"$executable\"${line#Exec=binzip-gtk}"$'\n' ;;
    esac
  done < "$template"
  actual="$(grep '^Exec=' "$rendered")"$'\n'
  assert_equal "$actual" "$expected" "all actions in $(basename "$template")"
  # All non-Exec lines, including MIME registrations, must remain intact.
  cmp <(grep -v '^Exec=' "$template") <(grep -v '^Exec=' "$rendered")
}
for template in "$ROOT"/Apps/Linux/data/*.desktop; do
  rendered="$TEST_ROOT/$(basename "$template")"
  binzip_install_desktop "$template" "$rendered" "/home/test user/O'Brien/.local/bin/binzip-gtk"
  check_desktop "$template" "$rendered" "/home/test user/O'Brien/.local/bin/binzip-gtk"
done

# Execute real generated Nautilus scripts with filenames that would expand as shell globs.
fake_executable="$TEST_ROOT/user's bin \$cash%/binzip-gtk"
mkdir -p "$(dirname "$fake_executable")" "$TEST_ROOT/input"
cat > "$fake_executable" <<'EOF'
#!/bin/sh
printf '%s\0' "$@" > "$BINZIP_TEST_ARGS"
EOF
chmod +x "$fake_executable"
touch "$TEST_ROOT/input/a.zip" "$TEST_ROOT/input/b.zip" "$TEST_ROOT/input/real.egg"
selected=("$TEST_ROOT/input/with spaces.zip" "$TEST_ROOT/input/[ab].zip" "$TEST_ROOT/input/*.egg" "$TEST_ROOT/input/O'Brien.rar")
selection="$(printf '%s\n' "${selected[@]}")"$'\n'
for action in --extract-smart --extract-to --compress-zip --compress-7z --compress; do
  launcher="$TEST_ROOT/nautilus-script"
  binzip_install_nautilus_script "$launcher" "$fake_executable" "$action"
  NAUTILUS_SCRIPT_SELECTED_FILE_PATHS="$selection" BINZIP_TEST_ARGS="$TEST_ROOT/actual-args" sh "$launcher"
  printf '%s\0' "$action" "${selected[@]}" > "$TEST_ROOT/expected-args"
  cmp "$TEST_ROOT/expected-args" "$TEST_ROOT/actual-args"
done

# Exercise the complete installer in staging mode. The Swift stub only supplies fixture paths.
mkdir -p "$TEST_ROOT/stubs" "$TEST_ROOT/build"
printf '#!/bin/sh\nexit 0\n' > "$TEST_ROOT/build/binzip"
cp "$TEST_ROOT/build/binzip" "$TEST_ROOT/build/binzip-gtk"
cat > "$TEST_ROOT/stubs/swift" <<'EOF'
#!/bin/sh
for arg do
  if [ "$arg" = --show-bin-path ]; then printf '%s\n' "$BINZIP_TEST_BUILD"; fi
done
EOF
chmod +x "$TEST_ROOT/stubs/swift"
PATH="$TEST_ROOT/stubs:$PATH" BINZIP_TEST_BUILD="$TEST_ROOT/build" bash "$ROOT/scripts/install-linux.sh" --stage "$TEST_ROOT/stage" > "$TEST_ROOT/install.log"
check_desktop "$ROOT/Apps/Linux/data/io.github.binzip.Binzip.desktop" "$TEST_ROOT/stage/usr/share/applications/io.github.binzip.Binzip.desktop" /usr/bin/binzip-gtk
check_desktop "$ROOT/Apps/Linux/data/binzip.servicemenu.desktop" "$TEST_ROOT/stage/usr/share/kio/servicemenus/binzip.desktop" /usr/bin/binzip-gtk
check_desktop "$ROOT/Apps/Linux/data/binzip-compress.servicemenu.desktop" "$TEST_ROOT/stage/usr/share/kio/servicemenus/binzip-compress.desktop" /usr/bin/binzip-gtk
if [ -e "$TEST_ROOT/stage/usr/share/nautilus/scripts" ]; then
  printf 'FAIL: staging created per-user Nautilus scripts\n' >&2; exit 1
fi
printf 'PASS: desktop quoting, all app/Dolphin actions, five Nautilus actions, staged installer paths\n'
