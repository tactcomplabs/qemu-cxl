#!/usr/bin/env bash
# PostToolUse hook: after Write/Edit, run the qemu/ submodule's checkpatch.pl
# against C/C++ files under qemu/ and surface any findings as a warning.
# Never blocks the tool call (see CLAUDE.md's checkpatch.pl note).
set -u

QEMU_ROOT="${CLAUDE_PROJECT_DIR:?CLAUDE_PROJECT_DIR not set}/qemu"

input="$(cat)"
file="$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null)"
[ -z "$file" ] && exit 0

case "$file" in
  *.c|*.h|*.cc|*.cpp|*.cxx|*.hpp|*.hh) ;;
  *) exit 0 ;;
esac

case "$file" in
  "$QEMU_ROOT"/*) rel="${file#"$QEMU_ROOT"/}" ;;
  *) exit 0 ;;
esac

output="$(cd "$QEMU_ROOT" && ./scripts/checkpatch.pl -f --no-tree "$rel" 2>&1)"
status=$?

if [ "$status" -ne 0 ]; then
  jq -n --arg msg "checkpatch.pl flagged issues in qemu/$rel:
$output" '{systemMessage: $msg}'
fi
exit 0
