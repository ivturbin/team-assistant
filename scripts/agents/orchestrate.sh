#!/usr/bin/env bash
# orchestrate.sh — control plane параллельной разработки нескольких GitHub Issues
# (Issue #13). Команды: up, attach, status, watch, replan, retry, doctor, models, set-model.
#
# Принципы (план revision 3):
#  - одна OpenCode-сессия на Issue; Architect и Coder переключаются в ней;
#  - утверждение (agent:approved) выставляет только человек;
#  - оркестратор не делает merge, не удаляет worktree, не применяет destructive Git;
#  - ошибка одного потока не влияет на остальные.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

usage() {
  cat >&2 <<'EOF'
Использование: orchestrate.sh <команда> [аргументы]

Команды:
  up [--ready] [--dry-run] [--architect-model M] [--coder-model M] [N...]
       Пакетный запуск Issues (явные номера = намерение запуска). До MAX_PARALLEL
       активных потоков; лишние — очередь, watch продвигает её автоматически при
       освобождении слотов. Идемпотентно.
  attach            tmux attach к сессии команды.
  status            Состояние всех отслеживаемых Issues.
  watch             Цикл синхронизации GitHub labels/state -> переходы этапов,
                    ПОДТВЕРЖДАЕМАЯ остановка реализации при аннулировании ревизии
                    (interrupt + завершение клиента; при неподтверждении —
                    agent:blocked stop-failed), продвижение очереди.
  replan N          Вернуть Issue на повторное планирование (новая ревизия плана).
  retry N           Повторить blocked/failed поток после устранения причины.
  doctor            Проверить окружение и целостность без изменений.
  models            Список доступных моделей OpenCode.
  set-model N architect|coder provider/model[#variant]
                    Сохранить (и применить, если этап активен) модель для роли.

Переменные окружения: STATE_DIR, WORKTREES_ROOT, TMUX_SESSION, MAX_PARALLEL,
WATCH_INTERVAL, STAGE_TIMEOUT, GH, OPENCODE_BIN, TMUX_BIN, GIT_BIN, REPO_ROOT, GH_REPO.
EOF
  exit 2
}

# ---------------- up ----------------

launch_issue() { # <N> — подготовка worktree/сессии/окна и старт планирования
  local n="$1" title slug branch wt

  issue_is_open "$n" || { warn "Issue #$n не открыт — пропуск"; return 1; }

  if [ "$STATE" = "planning" ] || [ "$STATE" = "plan_review" ] || [ "$STATE" = "implementing" ] \
     || [ "$STATE" = "pr_ready" ] || [ "$STATE" = "review" ] || [ "$STATE" = "ready_to_merge" ]; then
    log "Issue #$n уже в потоке (state=$STATE) — переиспользую, дубликаты не создаю"
    resume_window "$n"
    return 0
  fi

  title="$(issue_title "$n")"
  slug="$(issue_slug "$title")"
  branch="feature/issue-$n-${slug:-task}"
  wt="$(worktree_path "$n")"

  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "dry-run #$n: git fetch origin && git worktree add -b $branch $wt origin/main; сессия+окно issue-$n; label agent:planning"
    return 0
  fi

  # Строгий fetch для НОВОЙ Issue: при недоступном origin база origin/main может быть
  # устаревшей — запуск останавливается с явной диагностикой, а не продолжается вслепую.
  if ! worktree_registered "$wt"; then
    if ! "$GIT_BIN" -C "$REPO_ROOT" fetch origin >/dev/null 2>&1; then
      block_issue "$n" "git-fetch" "git fetch origin не выполнен — запуск остановлен, чтобы не создавать worktree от потенциально устаревшего origin/main. Проверьте сеть/доступ и повторите 'orchestrate.sh up $n'."
      return 1
    fi
  fi
  worktree_add "$n" "$branch"

  WORKTREE="$wt"; BRANCH="$branch"; PR_URL=""; APPROVED_REVISION=""
  local prompt model="${ARCHITECT_MODEL:-}"
  prompt="$(subst "$(prompt_template architect.md)" ISSUE="$n" REPO="$GH_REPO")"
  QUEUE_POSITION=""
  BLOCK_REASON=""; PREV_STATE=""
  state_set_stage "planning"
  state_save "$n"

  if [ -n "$SESSION_ID" ] && oc_session_alive "$SESSION_ID"; then
    log "Issue #$n: существующая сессия $SESSION_ID — продолжаю"
    oc_send_prompt "$n" "$SESSION_ID" "$wt" "$prompt"
  else
    SESSION_ID=""
    oc_start_planning_run "$n" "$wt" "$model" "$prompt"
    local waited=0
    while [ "$waited" -lt "$SESSION_WAIT" ]; do
      SESSION_ID="$(oc_extract_session_id "$RUN_LOG")"
      [ -n "$SESSION_ID" ] && break
      sleep 2; waited=$((waited+2))
    done
    if [ -z "$SESSION_ID" ]; then
      state_set_stage "blocked"; BLOCK_REASON="opencode-service"; PREV_STATE="new"
      add_label "$n" agent:blocked; state_save "$n"
      die "Issue #$n: не удалось создать OpenCode-сессию (см. $RUN_LOG)"
    fi
  fi

  state_save "$n"
  tmux_open_issue_window "$n" "$SESSION_ID" "$wt" issue-architect
  add_label "$n" agent:planning
  remove_label "$n" agent:ready
  log "Issue #$n запущен: worktree=$wt branch=$branch session=$SESSION_ID"
}

resume_window() { # <N> — пересоздать tmux-окно после потери tmux-сервера (перезапуск WSL)
  local n="$1"
  [ -z "$SESSION_ID" ] && return 0
  if ! tmux_window_exists "issue-$n"; then
    if oc_session_alive "$SESSION_ID"; then
      local agent=issue-architect
      case "$STATE" in
        implementing|pr_ready|review|changes_requested|ready_to_merge) agent=issue-coder ;;
      esac
      log "Issue #$n: восстанавливаю tmux-окно для сессии $SESSION_ID (изменения в worktree сохранены)"
      tmux_open_issue_window "$n" "$SESSION_ID" "$WORKTREE" "$agent"
    fi
  fi
}

cmd_up() {
  local nums=() use_ready=0
  ARCHITECT_MODEL_OPT=""; CODER_MODEL_OPT=""
  DRY_RUN=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --ready) use_ready=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --architect-model) ARCHITECT_MODEL_OPT="$2"; shift ;;
      --coder-model) CODER_MODEL_OPT="$2"; shift ;;
      -h|--help) usage ;;
      ''|*[!0-9]*) die "неожиданный аргумент: $1 (ожидались номера Issues или флаги)" ;;
      *) nums+=("$1") ;;
    esac
    shift
  done
  if [ "$use_ready" = "1" ]; then
    while read -r q; do [ -n "$q" ] && nums+=("$q"); done < <(open_issues_with_label)
  fi
  [ "${#nums[@]}" -gt 0 ] || die "не передано ни одного номера Issue (или use --ready)"
  ensure_dirs
  with_lock up cmd_up_impl "${nums[@]}"
}

cmd_up_impl() {
  local n queued=0
  for n in "$@"; do
    state_init "$n"
    [ -n "${ARCHITECT_MODEL_OPT:-}" ] && ARCHITECT_MODEL="$ARCHITECT_MODEL_OPT"
    [ -n "${CODER_MODEL_OPT:-}" ] && CODER_MODEL="$CODER_MODEL_OPT"
    state_save "$n"
    if [ "$STATE" = "done" ]; then log "Issue #$n уже завершён (done) — пропуск"; continue; fi
    if [ "${DRY_RUN:-0}" = "0" ] && ! issue_is_open "$n"; then
      warn "Issue #$n не открыт в GitHub — запуск пропущен, причина видна в status"
      if [ -z "$STATE" ]; then
        state_set_stage blocked; BLOCK_REASON="issue-not-open"
        add_label "$n" agent:blocked || true
        state_save "$n"
      fi
      continue
    fi
    local active; active="$(count_active_flows)"
    # учсть, что сама Issue может уже быть активна (идемпотентный повторный up)
    if [ "$STATE" != "planning" ] && [ "$STATE" != "plan_review" ] && [ "$STATE" != "implementing" ] \
       && [ "$STATE" != "pr_ready" ] && [ "$STATE" != "review" ] && [ "$STATE" != "ready_to_merge" ] \
       && [ "$active" -ge "$MAX_PARALLEL" ]; then
      queued=$((queued+1))
      QUEUE_POSITION="$queued"
      state_set_stage ready
      state_save "$n"
      add_label "$n" agent:ready
      log "Issue #$n — в очереди (позиция $queued): достигнут лимит параллельных потоков $MAX_PARALLEL"
      continue
    fi
    ( launch_issue "$n" ) || warn "Issue #$n не запущена — остальные потоки продолжают работу"
  done
}

# ---------------- actions: запуск Coder ----------------

start_coder() { # <N> — переключение сессии на роль Coder и старт реализации
  local n="$1" prompt
  issue_is_open "$n" || return 0
  local deps; deps="$(blocking_deps "$n")"
  if [ -n "$deps" ]; then
    block_issue "$n" "dependency" "Открыты блокирующие зависимости: $(printf '#%s ' $deps). Реализация не запущена."
    return 0
  fi
  if [ -z "$SESSION_ID" ] || ! oc_session_alive "$SESSION_ID"; then
    block_issue "$n" "session-lost" "OpenCode-сессия недоступна; worktree и изменения сохранены. Выполните retry после проверки сервиса."
    return 0
  fi
  oc_set_agent "$SESSION_ID" issue-coder
  if [ -n "$CODER_MODEL" ]; then
    oc_set_model "$SESSION_ID" "$CODER_MODEL"
    CURRENT_MODEL="$CODER_MODEL"
  fi
  # Технический барьер: git guard в worktree отклоняет commit/push по устаревшему плану
  # независимо от следования промпту. Fail-closed: без guard реализация не стартует.
  if ! install_plan_guards "$n" "$WORKTREE" "$APPROVED_REVISION" "$GH_REPO"; then
    block_issue "$n" "guard-failed" "Не удалось установить плановые guard'ы (pre-commit/pre-push) в worktree $WORKTREE — реализация не начата, чтобы не допустить незащищённый commit/push по устаревшему плану. Исправьте доступность git-директории и выполните retry."
    return 0
  fi
  prompt="$(subst "$(prompt_template coder.md)" \
    ISSUE="$n" REPO="$GH_REPO" REVISION="$APPROVED_REVISION" \
    PLAN_COMMENT_ID="$PLAN_COMMENT_ID" WORKTREE="$WORKTREE" BRANCH="$BRANCH")"
  oc_send_prompt "$n" "$SESSION_ID" "$WORKTREE" "$prompt"
  tmux_open_issue_window "$n" "$SESSION_ID" "$WORKTREE" issue-coder
  state_save "$n"
  log "Issue #$n: сессия переключена на issue-coder, реализация ревизии $APPROVED_REVISION запущена"
}

coder_fix_prompt() { # <N>
  local prompt
  prompt="$(subst "$(prompt_template review-fix.md)" \
    ISSUE="$n" REPO="$GH_REPO" REVISION="$APPROVED_REVISION" PLAN_COMMENT_ID="$PLAN_COMMENT_ID")"
  # Fail-closed: без guard не запускаем; режим fix — approval штатно снят при создании PR,
  # авторизуют этап метки оркестратора + совпадение ревизии (см. plan-guard.sh).
  if ! install_plan_guards "$n" "$WORKTREE" "$APPROVED_REVISION" "$GH_REPO" fix; then
    block_issue "$n" "guard-failed" "Не удалось установить плановые guard'ы перед исправлениями review — работа не начата. Выполните retry после проверки worktree."
    return 1
  fi
  oc_send_prompt "$n" "$SESSION_ID" "$WORKTREE" "$prompt"
  tmux_open_issue_window "$n" "$SESSION_ID" "$WORKTREE" issue-coder
}

block_issue() { # <N> <reason> <text>
  local n="$1" reason="$2" text="$3"
  if ! stop_active_run "$n" "$SESSION_ID"; then
    text="$text ВНИМАНИЕ: остановка активного агента НЕ подтверждена (сессия/клиент могут быть живы); плановые guard'ы оставлены — git отклонит commit/push. Проверьте 'opencode api get /api/session/active' и tmux-окно. Изменения не откатывать."
    reason="$reason;stop-unconfirmed"
  fi
  PREV_STATE="$STATE"
  state_set_stage blocked
  BLOCK_REASON="$reason"
  add_label "$n" agent:blocked || true
  remove_label "$n" agent:plan-review
  remove_label "$n" agent:implementing
  comment_issue "$n" "$text"
  state_save "$n"
  log "Issue #$n: blocked ($reason)"
}

# ---------------- watch ----------------

watch_tick() { # <N> — один шаг конечного автомата
  local n="$1"
  state_init "$n"

  local remote_state
  remote_state="$(issue_state "$n" 2>/dev/null || true)"
  # 1) закрытая Issue -> done; недоступная (ошибка gh) — пропустить такт, не ломать поток
  if [ "$remote_state" = "CLOSED" ]; then
    if [ "$STATE" != "done" ]; then
      finalize_done "$n"
    fi
    return 0
  fi
  if [ -z "$remote_state" ]; then
    warn "Issue #$n: состояние в GitHub не определено — такт пропущен, остальные потоки не затронуты"
    return 0
  fi

  # 2) обнаружение (нового) плана — во всех активных состояниях
  detect_plan "$n" || true

  # 3) переходы по состояниям
  case "$STATE" in
    planning)
      if [ -n "$PLAN_COMMENT_ID" ]; then
        remove_label "$n" agent:planning
        add_label "$n" agent:plan-review
        state_set_stage plan_review
        state_save "$n"
        log "Issue #$n: план revision $PLAN_REVISION опубликован — ожидание проверки человеком"
      fi ;;
    plan_review)
      local rev; rev="$(plan_comment_revision "$n" "$PLAN_COMMENT_ID")"
      if has_label "$n" agent:approved; then
        if [ -n "$PLAN_COMMENT_ID" ] && [ "$rev" = "$PLAN_REVISION" ]; then
          start_impl_from_approval "$n"
        else
          remove_label "$n" agent:approved
          log "Issue #$n: agent:approved не соответствует текущей ревизии — утверждение аннулировано"
        fi
      fi ;;
    implementing)
      handle_implementing "$n" ;;
    pr_ready)
      if has_label "$n" agent:review; then
        remove_label "$n" agent:pr-ready
        state_set_stage review
        state_save "$n"
        log "Issue #$n: review начат"
      elif has_label "$n" agent:ready-to-merge; then
        remove_label "$n" agent:pr-ready
        state_set_stage ready_to_merge
        state_save "$n"
        log "Issue #$n: review пройден без отдельного agent:review; merge выполняет только человек"
      fi ;;
    review)
      if has_label "$n" agent:changes-requested; then
        remove_label "$n" agent:changes-requested
        remove_label "$n" agent:review
        add_label "$n" agent:implementing
        state_set_stage implementing
        state_save "$n"
        coder_fix_prompt "$n" || log "Issue #$n: запуск исправлений остановлен (см. блокировку)"
        log "Issue #$n: исправления review запущены в рамках утверждённой ревизии"
      elif has_label "$n" agent:ready-to-merge; then
        remove_label "$n" agent:review
        state_set_stage ready_to_merge
        state_save "$n"
        log "Issue #$n: review пройден; merge выполняет только человек"
      fi ;;
    ready_to_merge)
      : ;; # ждём закрытия Issue (см. шаг 1)
    blocked)
      if [ "$BLOCK_REASON" = "dependency" ]; then
        local deps; deps="$(blocking_deps "$n")"
        if [ -z "$deps" ]; then
          unblock_restore "$n"
        fi
      fi ;;
    ready)
      local active; active="$(count_active_flows)"
      if [ "$active" -lt "$MAX_PARALLEL" ]; then
        log "Issue #$n: освободился слот — автоматически запускаю из очереди"
        cmd_up_impl "$n"
      fi ;;
    new|done|approved|changes_requested|failed)
      : ;;
  esac

  # 4) таймаут этапа (опционально; изменения не трогаем)
  if [ "${STAGE_TIMEOUT:-0}" -gt 0 ] && [ -n "$STAGE_SINCE" ]; then
    case "$STATE" in
      planning|implementing)
        local now since
        now="$(date -u +%s)"
        since="$(date -u -d "$STAGE_SINCE" +%s 2>/dev/null || echo "$now")"
        if [ $((now - since)) -gt "$STAGE_TIMEOUT" ]; then
          block_issue "$n" "timeout" "Этап $STATE превышает настроенный таймаут ${STAGE_TIMEOUT}s. Worktree и изменения сохранены."
        fi ;;
    esac
  fi
}

detect_plan() { # <N> — обновить PLAN_REVISION/PLAN_COMMENT_ID; аннулирование устаревшего approved
  local n="$1" out rev cid changed=0 old_state="$STATE" old_rev="$PLAN_REVISION"
  out="$(latest_plan "$n")"
  [ -z "$out" ] && return 1
  read -r rev cid <<<"$out"
  if [ "$rev" != "$PLAN_REVISION" ] || [ "$cid" != "$PLAN_COMMENT_ID" ]; then
    if [ -n "$PLAN_REVISION" ] && [ "$rev" -gt "$PLAN_REVISION" ] 2>/dev/null; then
      changed=1
    fi
    PLAN_REVISION="$rev"
    PLAN_COMMENT_ID="$cid"
    state_save "$n"
    if [ "$changed" = "1" ]; then
      remove_label "$n" agent:approved
      APPROVED_REVISION=""
      # Плановые guard'ы СОХРАНЯются: при подтверждённой остановке они бесполезны, но
      # безопасны (фаза implementing снята -> fail-closed), а при неподтверждённой —
      # единственный барьер против «зомби»-коммитов. При старте новой реализации
      # start_coder перезапишет их для актуальной ревизии.
      if [ "$old_state" = "implementing" ] || [ "$old_state" = "review" ]; then
        if stop_active_run "$n" "$SESSION_ID"; then
          add_label "$n" agent:plan-review
          state_set_stage plan_review
          state_save "$n"
          comment_issue "$n" "Реализация revision $old_rev остановлена (остановка ПОДТВЕРЖДЕНА: сессия idle, клиент завершён). Опубликована revision $rev, прежнее утверждение аннулировано. Незакоммиченные изменения в worktree сохранены. Требуется утверждение актуальной ревизии."
          log "Issue #$n: опубликована revision $rev — утверждение аннулировано, остановка подтверждена, требуется повторное согласование"
        else
          # Остановка не подтверждена — безопасное блокирующее состояние, НЕ plan_review,
          # без заявления об успешной остановке.
          PREV_STATE="$old_state"
          state_set_stage blocked
          BLOCK_REASON="stop-failed"
          remove_label "$n" agent:implementing
          add_label "$n" agent:blocked || true
          state_save "$n"
          comment_issue "$n" "ВНИМАНИЕ: опубликована revision $rev, утверждение revision $old_rev аннулировано, но оркестратор НЕ смог подтвердить остановку агента (сессия или клиентский процесс всё ещё активны). Реализация по старому плану недопустима: git guard в worktree отклоняет commit/push, метка agent:implementing снята. Требуется ручная проверка: tmux-окно Issue, 'opencode api get /api/session/active', процессы run. Изменения в worktree не откатывать."
          log "Issue #$n: revision $rev — остановка НЕ подтверждена, Issue переведена в blocked (stop-failed)"
        fi
        return 0
      fi
      add_label "$n" agent:plan-review
      state_set_stage plan_review
      state_save "$n"
      log "Issue #$n: опубликована revision $rev — прежнее утверждение аннулировано, требуется повторное согласование"
    fi
  fi
  return 0
}

start_impl_from_approval() { # <N>
  local n="$1"
  APPROVED_REVISION="$PLAN_REVISION"
  remove_label "$n" agent:plan-review
  add_label "$n" agent:implementing
  state_set_stage implementing
  state_save "$n"
  start_coder "$n"
  log "Issue #$n: план revision $APPROVED_REVISION утверждён человеком — реализация начата"
}

handle_implementing() { # <N>
  local n="$1" stop pr
  pr="$(pr_url_for_head "$BRANCH")"
  if [ -n "$pr" ]; then
    PR_URL="$pr"
    # Guard НЕ снимаем: без agent:implementing он fail-closed отклоняет любые
    # коммиты «зомби», а при changes-requested снова разрешит работу той же ревизии.
    remove_label "$n" agent:implementing
    remove_label "$n" agent:approved
    add_label "$n" agent:pr-ready
    state_set_stage pr_ready
    state_save "$n"
    log "Issue #$n: PR создан — $PR_URL (agent:pr-ready)"
    return 0
  fi
  stop="$(latest_stop_marker "$n")"
  case "$stop" in
    replan)
      stop_active_run "$n" "$SESSION_ID"
      remove_label "$n" agent:approved
      remove_label "$n" agent:implementing
      APPROVED_REVISION=""
      add_label "$n" agent:plan-review
      state_set_stage plan_review
      state_save "$n"
      log "Issue #$n: агент запросил повторное согласование плана — возвращено agent:plan-review" ;;
    blocked|error)
      block_issue "$n" "agent-stop" "Агент остановился (метка $stop в комментарии Issue). Требуется реакция человека." ;;
  esac
}

finalize_done() { # <N>
  local n="$1" label
  remove_plan_guards "$WORKTREE" || true
  for label in "${ACTIVE_LABELS[@]}"; do
    remove_label "$n" "$label"
  done
  add_label "$n" agent:done
  state_set_stage done
  state_save "$n"
  log "Issue #$n закрыта — проставлен agent:done (merge выполняет человек)"
}

unblock_restore() { # <N>
  local n="$1" back="${PREV_STATE:-plan_review}"
  remove_label "$n" agent:blocked
  BLOCK_REASON=""; PREV_STATE=""
  case "$back" in
    plan_review) add_label "$n" agent:plan-review ;;
    implementing) add_label "$n" agent:implementing ;;
    pr_ready) add_label "$n" agent:pr-ready ;;
    ready) add_label "$n" agent:ready ;;
  esac
  state_set_stage "$back"
  state_save "$n"
  if [ "$back" = "implementing" ] && [ -z "$(pr_url_for_head "$BRANCH")" ]; then
    start_coder "$n"
  fi
  log "Issue #$n: блокировка снята, возврат к этапу $back"
}

cmd_watch() {
  ensure_dirs
  log "watch: интервал ${WATCH_INTERVAL}s, таймаут этапа ${STAGE_TIMEOUT}s (0 = выкл). Ctrl-C для остановки."
  while :; do
    local n rc
    for n in $(tracked_issues); do
      rc=0
      ( with_lock "issue-$n" watch_tick "$n" ) || rc=$?
      [ "$rc" -ne 0 ] && warn "Issue #$n: шаг watch завершился с ошибкой (rc=$rc) — остальные потоки продолжают работу"
    done
    sleep "$WATCH_INTERVAL"
  done
}

# ---------------- status / attach / replan / retry / doctor / models / set-model ----------------

cmd_status() {
  ensure_dirs
  local n
  printf '%-5s %-15s %-22s %-10s %-30s %s\n' ISSUE STATE LABELS-GH QUEUE SESSION PR
  for n in $(tracked_issues); do
    state_init "$n"
    local labels=""
    labels="$(issue_labels "$n" 2>/dev/null | tr '\n' ',' | sed 's/,$//')" || labels="?"
    local q=""
    [ -n "$QUEUE_POSITION" ] && q="pos=$QUEUE_POSITION"
    [ -n "$BLOCK_REASON" ] && q="$q reason=$BLOCK_REASON"
    printf '%-5s %-15s %-22s %-10s %-30s %s\n' \
      "$n" "${STATE:-—}" "${labels:-—}" "${q:-—}" "${SESSION_ID:-—}" "${PR_URL:-—}"
  done
  if tmux_has_session; then
    echo "tmux окна: $("$TMUX_BIN" list-windows -t "$TMUX_SESSION" -F '#{window_name}' | tr '\n' ' ')"
  else
    echo "tmux: сессия '$TMUX_SESSION' не запущена (после перезапуска WSL выполните up)"
  fi
}

cmd_attach() {
  tmux_has_session || die "tmux-сессия '$TMUX_SESSION' не запущена — начните с 'orchestrate.sh up ...'"
  exec "$TMUX_BIN" attach -t "$TMUX_SESSION"
}

cmd_replan() {
  local n="${1:-}"; [ -n "$n" ] || usage
  with_lock "issue-$n" cmd_replan_impl "$n"
}

cmd_replan_impl() {
  local n="$1"
  state_init "$n"
  case "$STATE" in
    plan_review|implementing|pr_ready|review|blocked) : ;;
    *) die "replan невозможен из состояния '$STATE'" ;;
  esac
  [ -n "$SESSION_ID" ] && oc_session_alive "$SESSION_ID" || die "сессия Issue #$n недоступна"
  stop_active_run "$n" "$SESSION_ID" || die "Issue #$n: не удалось подтвердить остановку агента — replan остановлен (безопасно); разберитесь с активной сессией/процессом и повторите"
  remove_label "$n" agent:approved
  APPROVED_REVISION=""
  remove_label "$n" agent:implementing
  remove_label "$n" agent:plan-review
  add_label "$n" agent:planning
  local prompt
  prompt="$(subst "$(prompt_template replan.md)" ISSUE="$n" REPO="$GH_REPO" REVISION=$((PLAN_REVISION+1)))"
  oc_set_agent "$SESSION_ID" issue-architect
  if [ -n "$ARCHITECT_MODEL" ]; then oc_set_model "$SESSION_ID" "$ARCHITECT_MODEL"; fi
  oc_send_prompt "$n" "$SESSION_ID" "$WORKTREE" "$prompt"
  tmux_open_issue_window "$n" "$SESSION_ID" "$WORKTREE" issue-architect
  state_set_stage planning
  state_save "$n"
  log "Issue #$n: отправлен на повторное планирование (ожидается revision $((PLAN_REVISION+1)))"
}

cmd_retry() {
  local n="${1:-}"; [ -n "$n" ] || usage
  with_lock "issue-$n" cmd_retry_impl "$n"
}

cmd_retry_impl() {
  local n="$1"
  state_init "$n"
  case "$STATE" in
    blocked|failed) : ;;
    *) die "retry применим только к blocked/failed (текущее: $STATE)" ;;
  esac
  # Сбой на этапе запуска (нет предыдущего этапа): полный повторный запуск с нуля,
  # включая строгий git fetch.
  if [ -z "$PREV_STATE" ]; then
    stop_active_run "$n" "$SESSION_ID" || die "Issue #$n: старый агент не остановлен — повторный запуск отменён (безопасно)"
    remove_label "$n" agent:blocked
    cmd_up_impl "$n"
    return 0
  fi
  # stop-failed — следствие аннулирования ревизии: сначала подтверждаем остановку,
  # затем завершаем прерванный переход в plan_review (а не перезапускаем реализацию).
  if [ "$BLOCK_REASON" = "stop-failed" ]; then
    stop_active_run "$n" "$SESSION_ID" || die "Issue #$n: остановка по-прежнему не подтверждена; retry повторите после ручной проверки (GET /api/session/active)"
    APPROVED_REVISION=""
    remove_label "$n" agent:implementing
    remove_label "$n" agent:blocked
    add_label "$n" agent:plan-review
    state_set_stage plan_review
    state_save "$n"
    log "Issue #$n: остановка подтверждена — возобновлён прерванный переход в plan_review"
    return 0
  fi
  local deps; deps="$(blocking_deps "$n")"
  if [ "$BLOCK_REASON" = "dependency" ] && [ -n "$deps" ]; then
    die "зависимости всё ещё открыты: $deps"
  fi
  unblock_restore "$n"
}

cmd_models() {
  "$OPENCODE_BIN" models
}

cmd_set_model() {
  local n="${1:-}" role="${2:-}" model="${3:-}"
  { [ -n "$n" ] && [ -n "$role" ] && [ -n "$model" ]; } || usage
  case "$role" in
    architect|coder) : ;;
    *) die "роль должна быть architect|coder" ;;
  esac
  with_lock "issue-$n" cmd_set_model_impl "$n" "$role" "$model"
}

cmd_set_model_impl() {
  local n="$1" role="$2" model="$3"
  state_init "$n"
  if [ "$role" = "architect" ]; then ARCHITECT_MODEL="$model"; else CODER_MODEL="$model"; fi
  if [ -n "$SESSION_ID" ] && oc_session_alive "$SESSION_ID"; then
    if { [ "$role" = "architect" ] && [ "$STATE" = "planning" ]; } \
       || { [ "$role" = "coder" ] && [ "$STATE" = "implementing" ]; }; then
      oc_set_model "$SESSION_ID" "$model"
      CURRENT_MODEL="$model"
      log "Issue #$n: модель роли $role переключена на $model"
    else
      log "Issue #$n: модель $model сохранена для роли $role (будет применена при старте этапа)"
    fi
  else
    log "Issue #$n: модель $model сохранена для роли $role"
  fi
  state_save "$n"
}

cmd_doctor() {
  local fail=0
  check() { # <label> <cmd...>
    if "${@:2}"; then
      echo "OK    $1"
    else
      echo "FAIL  $1"; fail=1
    fi
  }
  gh_repo_probe() { ( GH_REPO=""; detect_gh_repo >/dev/null 2>&1 ); }
  quiet() { "$@" >/dev/null 2>&1; }
  check "bash >= 4"              test "${BASH_VERSINFO[0]}" -ge 4
  check "git"                    require_cmd "$GIT_BIN"
  check "gh"                     require_cmd "$GH"
  check "tmux"                   require_cmd "$TMUX_BIN"
  check "opencode"               require_cmd "$OPENCODE_BIN"
  check "flock"                  require_cmd flock
  check "timeout"                require_cmd timeout
  check "gh auth"                quiet "$GH" auth status
  check "opencode service (api)" quiet "$OPENCODE_BIN" api get /api/info
  check "repo origin"            "$GIT_BIN" -C "$REPO_ROOT" remote get-url origin >/dev/null 2>&1
  check "GH_REPO из origin"      gh_repo_probe
  check "state dir writable"     bash -c "mkdir -p '$STATE_DIR' && touch '$STATE_DIR/.doctor'" 
  rm -f "$STATE_DIR/.doctor" 2>/dev/null || true
  local n
  for n in $(tracked_issues); do
    state_init "$n"
    if [ -n "$WORKTREE" ] && ! worktree_registered "$WORKTREE"; then
      echo "WARN  issue $n: worktree '$WORKTREE' не зарегистрирован"
    fi
    if [ -n "$SESSION_ID" ] && ! oc_session_alive "$SESSION_ID"; then
      echo "WARN  issue $n: сессия $SESSION_ID недоступна"
    fi
  done
  [ "$fail" -eq 0 ] && echo "doctor: окружение готово" || { echo "doctor: есть проблемы (см. FAIL)"; exit 1; }
}

# ---------------- main ----------------

# Тестовый хук: ORCH_LIB_ONLY=1 подключает только функции (для smoke-тестов).
if [ "${ORCH_LIB_ONLY:-0}" = "1" ]; then
  return 0 2>/dev/null || true
fi

[ $# -ge 1 ] || usage
CMD="$1"; shift || true
case "$CMD" in
  up)        cmd_up "$@" ;;
  attach)    cmd_attach ;;
  status)    cmd_status ;;
  watch)     cmd_watch ;;
  replan)    cmd_replan "$@" ;;
  retry)     cmd_retry "$@" ;;
  doctor)    cmd_doctor ;;
  models)    cmd_models ;;
  set-model) cmd_set_model "$@" ;;
  -h|--help|help) usage ;;
  *) die "неизвестная команда: $CMD" ;;
esac
