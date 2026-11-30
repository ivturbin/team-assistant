#!/usr/bin/env bash
# setup-labels.sh — идемпотентное создание ровно согласованного набора labels (Issue #13).
# Единственный скрипт, создающий labels; orchestrate.sh/create-операции этого не делают.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
source "$SCRIPT_DIR/lib.sh"
detect_gh_repo

# label|цвет|описание
LABEL_DEFS=(
  "agent:ready|1d76db|Готова к запуску оркестратором (маркер очереди)"
  "agent:planning|bfd4f2|Этап: Architect исследует задачу и готовит план"
  "agent:plan-review|5319e7|План опубликован, ждёт проверки человеком"
  "agent:approved|006b75|План конкретной ревизии утверждён человеком"
  "agent:implementing|fbca04|Этап: Coder реализует утверждённый план"
  "agent:pr-ready|d4c5f9|PR создан, ждёт review"
  "agent:review|f9d0c4|Идёт review PR (ставит человек/внешний reviewer)"
  "agent:changes-requested|e9969a|Review требует изменений (ставит человек/внешний reviewer)"
  "agent:ready-to-merge|0e8a16|Review пройден, готово к merge (merge выполняет только человек)"
  "agent:done|4caf50|Issue закрыта, работа завершена"
  "agent:blocked|e11d48|Техническая блокировка: зависимость, ошибка или повторное согласование"
)

main() {
  ensure_dirs
  local existing
  existing="$(gh_safe label list --json name --jq '.[].name')"
  local def name color desc
  for def in "${LABEL_DEFS[@]}"; do
    name="${def%%|*}"
    rest="${def#*|}"
    color="${rest%%|*}"
    desc="${rest#*|}"
    if printf '%s\n' "$existing" | grep -Fxq "$name"; then
      echo "exists  $name"
    else
      gh_safe label create "$name" --color "$color" --description "$desc" >/dev/null
      echo "created $name"
    fi
  done
  echo "Готово: набор agent:* labels синхронизирован (ровно ${#LABEL_DEFS[@]} меток процесса)."
}

with_lock setup-labels main
