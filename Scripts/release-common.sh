# Shared by the archive and cask scripts.
validate_version() {
  case "$1" in
    ''|*[!0-9.]*|.*|*.|*..*|*.*.*.*) ;;
    *.*.*) return 0 ;;
  esac
  echo "expected a MAJOR.MINOR.PATCH version, got: $1" >&2
  return 2
}

archive_sha256() {
  # A pipeline ending in awk would hide shasum failures under /bin/sh.
  [ -s "$1" ] && [ -f "$1" ] || {
    echo "missing or empty archive: $1" >&2
    return 1
  }
  digest=$(shasum -a 256 < "$1") || return 1
  printf '%s\n' "${digest%% *}"
}
