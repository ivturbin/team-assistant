#!/usr/bin/env bash
# plan-guard — технический барьер оркестратора (устанавливается как pre-commit/pre-push
# в git-директорию worktree; НЕ попадает в коммиты). Проверяет актуальность утверждения
# НЕЗАВИСИМО от того, следует ли агент тексту промпта.
# Fail-closed: если состояние GitHub недоступно — действие запрещено.
# Реализация по устаревшему плану блокируется уже на первой git-операции,
# ещё до шага watch.

ISSUE="{{ISSUE}}"
REVISION="{{REVISION}}"
REPO="{{REPO}}"
GH="${GH:-{{GH}}}"

guard_note() {
  echo "plan-guard: $*" >&2
  echo "plan-guard: изменения сохраняются (откат запрещён); реализация остановлена до нового утверждения плана." >&2
}

# 1) Актуальная ревизия плана в Issue
comments="$("$GH" --repo "$REPO" issue view "$ISSUE" --json comments --jq '.comments[] | "\(.body)"' 2>/dev/null)" \
  || { guard_note "не удалось прочитать комментарии Issue #$ISSUE (fail-closed)"; exit 1; }
max_rev="$(printf '%s\n' "$comments" | grep -oE "agent-plan issue=${ISSUE} revision=[0-9]+" \
  | grep -oE 'revision=[0-9]+' | cut -d= -f2 | sort -n | tail -1)"
max_rev="${max_rev:-0}"
if [ "$max_rev" -gt "$REVISION" ]; then
  guard_note "опубликована revision $max_rev > утверждённой $REVISION — commit/push по устаревшему плану запрещён"
  exit 1
fi

# 2) Фаза реализации ещё активна (labels отражают состояние оркестратора)
labels="$("$GH" --repo "$REPO" issue view "$ISSUE" --json labels --jq '.labels[].name' 2>/dev/null)" \
  || { guard_note "не удалось прочитать labels Issue #$ISSUE (fail-closed)"; exit 1; }
if printf '%s\n' "$labels" | grep -Fxq "agent:plan-review"; then
  guard_note "Issue возвращена в agent:plan-review — утверждение аннулировано, работа по старой ревизии запрещена"
  exit 1
fi
if ! printf '%s\n' "$labels" | grep -Fxq "agent:implementing"; then
  guard_note "фаза agent:implementing не активна — commit/push вне утверждённого этапа запрещены"
  exit 1
fi

exit 0
