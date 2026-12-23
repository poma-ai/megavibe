#!/bin/bash
# Bash 3.2 wrapper; every object and model stub lives in a private scratch HOME.
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/trash-arrival-test.XXXXXX")
T=$(cd "$T" && pwd -P)
trap '/bin/rm -rf "$T"' EXIT
export HOME="$T/home" MEGAVIBE_HOME="$T/home/.megavibe" CLAUDE_CONFIG_DIR="$T/home/.claude"
mkdir -p "$T/no-volumes"; export MEGAVIBE_VOLUMES_DIR="$T/no-volumes"   # status never looks at this machine's volumes
export MEGAVIBE_TRASH_DIR="$HOME/.Trash" MEGAVIBE_TRASH_LEDGER_DIR="$HOME/.megavibe/trash" MEGAVIBE_TRASH_BACKUP_DIR="$HOME/backup"
export MEGAVIBE_TRASH_MODEL=0
export MEGAVIBE_TRASH_WORKER=0
mkdir -p "$HOME" "$MEGAVIBE_TRASH_DIR"
python3 -B "$REPO/tests/trash-arrival.py" "${TRASH_REVIEW_SOURCE:-$REPO/scripts/trash-review.py}"
