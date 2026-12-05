#!/usr/bin/env bash
# Private, opt-in reset reminders. No provider CLI or network calls.
# See docs/README-reset-reminders.md; --help lists the commands.
set -euo pipefail
exec python3 "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/quota-resets.py" "$@"
