#!/bin/bash
# /bin/bash tests/mktemp-portable.test.sh
# GNU mktemp refuses a template without X's, so `mktemp -t name` works on macOS only; `mktemp -t name.XXXXXX`
# works on both, and on macOS still uses the per-user temp folder whatever TMPDIR says. No script may use the first form,
# codex-review.sh must run with a mktemp that refuses it (stub codex, no model is called), and on macOS the
# rm-to-trash hook must still rewrite with an unusable TMPDIR, since an rm it does not rewrite is a real one.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/mktemp-portable.XXXXXX") || exit 2
trap 'rm -r "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

hits=$(cd "$REPO" && grep -rnE 'mktemp( +-[a-z]+)* +-[a-z]*t +[^ )]*' megavibe install.sh setup.sh init.sh scripts template | grep -v 'XXX')
[ -z "$hits" ] && ok || bad "mktemp -t without X's: $hits"

mkdir -p "$T/bin" "$T/home"
cat > "$T/bin/mktemp" <<EOF
#!/bin/bash
case "\$*" in ''|-d|*XXX*) exec "$(command -v mktemp)" "\$@" ;; esac
echo "mktemp: too few X's in template" >&2; exit 1
EOF
cat > "$T/bin/codex" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do if [ "$1" = -o ]; then echo "stub answer" > "$2"; fi; shift; done
EOF
chmod +x "$T/bin/mktemp" "$T/bin/codex"
out=$(cd "$T" && HOME="$T/home" PATH="$T/bin:$PATH" bash "$REPO/scripts/codex-review.sh" --prompt x 2>&1); rc=$?
[ $rc -eq 0 ] && [[ "$out" == *"stub answer"* ]] && ok || bad "codex-review.sh runs with GNU's mktemp rule (rc=$rc): $out"
if [ "$(uname)" = Darwin ]; then
  printf '#!/bin/bash\n' > "$T/bin/rmtrash"; chmod +x "$T/bin/rmtrash"
  in=$(printf '{"tool_name":"Bash","tool_input":{"command":"%s %s/x"}}' rm "$T")
  out=$(cd "$T" && HOME="$T/home" TMPDIR=/nonexistent PATH="$T/bin:$PATH" bash "$REPO/template/.claude/hooks/rm-to-trash.sh" <<< "$in" 2>&1)
  [[ "$out" == *updatedInput* ]] && ok || bad "the hook rewrites with an unusable TMPDIR: $out"
fi
echo "mktemp-portable tests: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]
