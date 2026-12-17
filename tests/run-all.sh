#!/bin/bash
# Syntax checks, ShellCheck and the namespace end-to-end suite.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
FILES=(bin/ssh-manager lib/*.sh remote/sshm-remote remote/bootstrap.sh install.sh uninstall.sh tests/*.sh)
rc=0
echo "== bash -n"; for f in "${FILES[@]}"; do bash -n "$f" || { echo "syntax error: $f"; rc=1; }; done
echo "== shellcheck"
if command -v shellcheck >/dev/null; then shellcheck -S warning "${FILES[@]}" && echo "clean" || rc=1
else echo "shellcheck not installed (apt-get install shellcheck)"; rc=1; fi
echo "== end-to-end (network namespaces)"
bash tests/e2e.sh || rc=1
exit "$rc"
