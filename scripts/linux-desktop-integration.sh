#!/bin/bash
# Sourced by install-linux.sh. Desktop Exec values and shell words use different quoting.

binzip_desktop_exec_path() {
  local value="$1"
  case "$value" in
    /*) ;;
    *) echo "Desktop executable path must be absolute: $value" >&2; return 1 ;;
  esac
  case "$value" in
    *'='*|*$'\n'*|*$'\r'*|*$'\t'*)
      echo "Desktop executable path contains an unsupported character" >&2; return 1 ;;
  esac
  # First quote the Exec argument, then escape backslashes for the desktop string value.
  # https://specifications.freedesktop.org/desktop-entry/latest/exec-variables.html
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//\`/\\\`}
  value=${value//\$/\\\$}
  value=${value//\\/\\\\}
  value=${value//%/%%}
  printf '"%s"' "$value"
}

binzip_install_desktop() {
  local source="$1" destination="$2" executable="$3" quoted line
  quoted="$(binzip_desktop_exec_path "$executable")" || return 1
  install -Dm644 /dev/null "$destination"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      'Exec=binzip-gtk'|'Exec=binzip-gtk '*)
        printf 'Exec=%s%s\n' "$quoted" "${line#Exec=binzip-gtk}" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$source" > "$destination"
}

binzip_install_nautilus_script() {
  local destination="$1" executable="$2" action="$3" quoted
  # POSIX shell single quoting, including installation paths containing apostrophes.
  quoted="'${executable//\'/\'\\\'\'}'"
  install -Dm755 /dev/null "$destination"
  {
    printf '#!/bin/sh\n'
    # Nautilus supplies newline-separated paths. Disable glob expansion when splitting them.
    printf 'set -f\nIFS="\n"\n'
    printf 'exec %s %s $NAUTILUS_SCRIPT_SELECTED_FILE_PATHS\n' "$quoted" "$action"
  } > "$destination"
}
