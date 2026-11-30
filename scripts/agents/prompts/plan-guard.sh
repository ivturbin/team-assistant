#!/usr/bin/env bash
# plan-guard — технический барьер оркестратора (pre-commit/pre-push в git-директории
# worktree; НЕ попадает в коммиты). Работает независимо от следования агента промпту.
#
# Семантика режимов:
#   MODE=approve — стартовая реализация утверждённой ревизии: требуется живой
#                  агентом-человеком выставленный label agent:approved.
#   MODE=fix     — цикл исправлений review: agent:approved был штатно снят при
#                  создании PR; авторизацией этапа являются метки оркестратора
#                  (agent:implementing без agent:plan-review/agent:blocked)
#                  и совпадение ревизии guard с актуальной ревизией плана.
#
# Fail-closed: при недоступном GitHub операция отклоняется.
# TOCTOU: проверка отделена от выполнения git-операции миллисекундами; отклонение
# approval за это окно не атомарно (задокументированный остаточный риск в PR #15).

ISSUE="{{ISSUE}}"
REVISION="{{REVISION}}"
REPO="{{REPO}}"
MODE="{{MODE}}"
GH="${GH:-{{GH}}}"

guard_note() {
  echo "plan-guard($MODE): $*" >&2
  echo "plan-guard: изменения в worktree сохраняются (откат запрещён); операция остановлена до нового утверждения." >&2
  exit 1
}

# 1) Актуальная ревизия плана (публикация большей ревизии блокирует мгновенно)
comments="$("$GH" --repo "$REPO" issue view "$ISSUE" --json comments --jq '.comments[] | "\(.body)"' 2>/dev/null)" \
  || guard_note "не удалось прочитать комментарии Issue #$ISSUE (GitHub недоступен, fail-closed)"
max_rev="$(printf '%s\n' "$comments" | grep -oE "agent-plan issue=${ISSUE} revision=[0-9]+" \
  | grep -oE 'revision=[0-9]+' | cut -d= -f2 | sort -n | tail -1)"
max_rev="${max_rev:-0}"

# 2) Метки состояний
labels="$("$GH" --repo "$REPO" issue view "$ISSUE" --json labels --jq '.labels[].name' 2>/dev/null)" \
  || guard_note "не удалось прочитать labels Issue #$ISSUE (GitHub недоступен, fail-closed)"

if printf '%s\n' "$labels" | grep -Fxq "agent:blocked"; then
  guard_note "активна метка agent:blocked — человек/оркестратор приостановили поток"
fi
if printf '%s\n' "$labels" | grep -Fxq "agent:plan-review"; then
  guard_note "Issue возвращена в agent:plan-review — утверждение аннулировано"
fi
# 3) Guard обязан относиться именно к актуальной ревизии (привязка approval -> revision):
#    оркестратор гарантирует: живой agent:approved всегда соответствует максимальной
#    ревизии; значит равенство max_rev == REVISION — необходимое условие действующего утверждения.
if [ "$max_rev" != "$REVISION" ]; then
  guard_note "guard установлен для revision $REVISION, актуальная в Issue: $max_rev — утверждение не относится к этой ревизии"
fi
if ! printf '%s\n' "$labels" | grep -Fxq "agent:implementing"; then
  guard_note "фаза agent:implementing не активна — операция вне утверждённого этапа"
fi
# 4) Живой approval для стартовой реализации
if [ "$MODE" = "approve" ]; then
  if ! printf '%s\n' "$labels" | grep -Fxq "agent:approved"; then
    guard_note "agent:approved снят (или отсутствовал) — commit/push по этой ревизии заблокирован, несмотря на agent:implementing"
  fi
fi

exit 0
