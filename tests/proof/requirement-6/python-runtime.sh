# Select a real Python >= 3.10, including Git Bash hosts with Windows Store aliases on PATH.
select_python() {
  local candidate resolved
  for candidate in "${PYTHON_BIN:-}" python3 python; do
    [[ -n $candidate ]] || continue
    resolved=$(type -P "$candidate" 2>/dev/null || true)
    [[ -n $resolved ]] || continue
    case "$resolved" in */Microsoft/WindowsApps/*) continue ;; esac
    if "$resolved" -c 'import sys; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1; then
      PYTHON_BIN=$resolved
      export PYTHON_BIN
      return 0
    fi
  done
  printf 'Python 3.10+ is required; set PYTHON_BIN to a real Python executable.\n' >&2
  return 1
}
