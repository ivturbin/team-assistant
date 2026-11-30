# shellcheck shell=bash
# lib.sh — общий код control plane для параллельной работы AI-команды (Issue #13).
# Только определения функций и значений по умолчанию; вызывается из orchestrate.sh.
#
# Инварианты (план revision 3, Issue #13):
#  - оркестратор никогда не выполняет merge;
#  - оркестратор никогда не ставит human-labels (agent:approved, agent:review,
#    agent:changes-requested, agent:ready-to-merge);
#  - утверждение плана привязано к конкретной ревизии;
#  - никаких destructive Git-команд и удаления worktree с изменениями.

set -euo pipefail

# --- Конфигурация (переопределяется окружением; модели в проекте не фиксируются) ---
: "${GH:=gh}"
: "${OPENCODE_BIN:=opencode}"
: "${TMUX_BIN:=tmux}"
: "${GIT_BIN:=git}"
: "${STATE_DIR:=${HOME}/.local/share/team-assistant-agents}"
: "${TMUX_SESSION:=team-assistant-agents}"
: "${MAX_PARALLEL:=3}"
: "${WATCH_INTERVAL:=10}"
: "${STAGE_TIMEOUT:=0}"   # секунд без изменения состояния; 0 = выключено
: "${SESSION_WAIT:=30}"   # ожидание появления session id у стартового run

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${REPO_ROOT:=$(cd "$_LIB_DIR/../.." && pwd)}"
: "${WORKTREES_ROOT:=$(dirname "$REPO_ROOT")/$(basename "$REPO_ROOT")-worktrees}"
: "${PROMPTS_DIR:=$_LIB_DIR/prompts}"

# --- Согласованный набор labels (ровно; создаёт только setup-labels.sh) ---
ALL_LABELS=(
  agent:ready agent:planning agent:plan-review agent:approved
  agent:implementing agent:pr-ready agent:review agent:changes-requested
  agent:ready-to-merge agent:done agent:blocked
)
# Labels, которые оркестратор никогда НЕ выставляет (этап #13 — человек/внешний reviewer).
HUMAN_LABELS=(
  agent:approved agent:review agent:changes-requested agent:ready-to-merge
)
# Метки процесса, снимаемые при закрытии Issue.
ACTIVE_LABELS=(
  agent:ready agent:planning agent:plan-review agent:approved
  agent:implementing agent:pr-ready agent:review agent:changes-requested
  agent:ready-to-merge
)

# --- Логи ---
log()  { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
warn() { log "WARN: $*"; }
die()  { log "ERROR: $*"; exit 1; }

ensure_dirs() {
  mkdir -p "$STATE_DIR/logs" || die "cannot create STATE_DIR=$STATE_DIR"
}

# --- Репозиторий для gh (OWNER/REPO из origin) ---
detect_gh_repo() {
  if [ -n "${GH_REPO:-}" ]; then return 0; fi
  local url
  url="$("$GIT_BIN" -C "$REPO_ROOT" remote get-url origin 2>/dev/null)" \
    || die "REPO_ROOT=$REPO_ROOT не содержит remote origin"
  url="${url%.git}"
  url="${url#https://}"; url="${url#http://}"
  url="${url#ssh://}"; url="${url#git@}"
  url="${url/://}"            # git@github.com:owner/repo -> github.com/owner/repo
  GH_REPO="${url#*/}"         # github.com/owner/repo     -> owner/repo
  [ -n "$GH_REPO" ] && [ "$GH_REPO" != "$url" ] || die "cannot parse origin URL: $url"
}

# --- gh_safe: обёртка gh с жёсткими запретами ---
gh_safe() {
  local joined
  joined=" $* "
  case "$joined" in
    *" pr merge "*|*"gh pr merge"*)
      die "FORBIDDEN: merge PR запрещён оркестратору (args: $*)" ;;
  esac
  case "${1:-}" in
    api) die "FORBIDDEN: прямой gh api в оркестраторе запрещён (используйте явные подкоманды)" ;;
    pr)  case " ${2:-} " in " merge ") die "FORBIDDEN: gh pr merge запрещён" ;; esac ;;
  esac
  detect_gh_repo
  "$GH" --repo "$GH_REPO" "$@"
}

# --- State (атомарная запись tmp+mv) ---
state_file() { printf '%s/issue-%s.env' "$STATE_DIR" "$1"; }

state_exists() { [ -f "$(state_file "$1")" ]; }

state_init() {
  local n="$1" f; f="$(state_file "$n")"
  ISSUE="$n"; STATE=""; WORKTREE=""; BRANCH=""; SESSION_ID=""; RUN_LOG=""
  PLAN_COMMENT_ID=""; PLAN_REVISION=""; APPROVED_REVISION=""; PR_URL=""
  ARCHITECT_MODEL=""; CODER_MODEL=""; CURRENT_MODEL=""
  QUEUE_POSITION=""; BLOCK_REASON=""; PREV_STATE=""; STAGE_SINCE=""; UPDATED_AT=""
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    source "$f"
  fi
  ISSUE="$n"
}

state_save() {
  local n="$1" f tmp
  f="$(state_file "$n")"; tmp="$f.tmp.$$"
  ensure_dirs
  {
    printf 'ISSUE=%q\n' "$n"
    printf 'STATE=%q\n' "$STATE"
    printf 'WORKTREE=%q\n' "$WORKTREE"
    printf 'BRANCH=%q\n' "$BRANCH"
    printf 'SESSION_ID=%q\n' "$SESSION_ID"
    printf 'RUN_LOG=%q\n' "$RUN_LOG"
    printf 'PLAN_COMMENT_ID=%q\n' "$PLAN_COMMENT_ID"
    printf 'PLAN_REVISION=%q\n' "$PLAN_REVISION"
    printf 'APPROVED_REVISION=%q\n' "$APPROVED_REVISION"
    printf 'PR_URL=%q\n' "$PR_URL"
    printf 'ARCHITECT_MODEL=%q\n' "$ARCHITECT_MODEL"
    printf 'CODER_MODEL=%q\n' "$CODER_MODEL"
    printf 'CURRENT_MODEL=%q\n' "$CURRENT_MODEL"
    printf 'QUEUE_POSITION=%q\n' "$QUEUE_POSITION"
    printf 'BLOCK_REASON=%q\n' "$BLOCK_REASON"
    printf 'PREV_STATE=%q\n' "$PREV_STATE"
    printf 'STAGE_SINCE=%q\n' "${STAGE_SINCE:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
    printf 'UPDATED_AT=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"$tmp"
  mv -f "$tmp" "$f"
}

state_set_stage() { # <new-state>
  STATE="$1"
  STAGE_SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# --- Блокировки (flock; снимается ядром при падении процесса) ---
with_lock() { # <lock-name> <cmd...>
  local name="$1"; shift
  ensure_dirs
  local lock="$STATE_DIR/lock.$name"
  exec 9>"$lock"
  flock -w 30 9 || { exec 9>&-; die "lock '$name' занят — другой экземпляр оркестратора работает"; }
  local rc=0
  "$@" || rc=$?
  exec 9>&-
  return $rc
}

# --- GitHub: чтение ---
issue_field() { # <N> <json-field> [jq (default .<field>)]
  gh_safe issue view "$1" --json "$2" --jq "${3:-.$2}" 2>/dev/null
}

issue_state()    { issue_field "$1" state; }
issue_title()    { issue_field "$1" title; }
issue_body()     { issue_field "$1" body; }
issue_labels()   { issue_field "$1" labels '.labels[].name'; }
issue_is_open()  { [ "$(issue_state "$1")" = "OPEN" ]; }

# id комментария + тело в одну строку, по одному комментарию на строку.
issue_comment_dump() { # <N> -> "<commentId>\t<body single line>"...
  gh_safe issue view "$1" --json comments \
    --jq '.comments[] | "\(.id)\t\(.body | gsub("\n"; " ") | gsub("\t"; " "))"' 2>/dev/null || true
}

# Отдельный парсер: id и rev из dump'а; тела могут содержать пробелы.
# latest_plan -> "<revision> <commentId>" максимальной ревизии плана для Issue или пусто.
latest_plan() { # <N>
  issue_comment_dump "$1" | parse_latest_plan "$1"
}

parse_latest_plan() {
  awk -v issue="$1" '
    {
      line=$0
      if (match(line, /agent-plan issue=[0-9]+ revision=[0-9]+/)) {
        m  = substr(line, RSTART, RLENGTH)
        split(m, a, " "); split(a[2], k, "="); split(a[3], r, "=")
        if (k[2]+0 == issue+0 && r[2]+0 > best) { best = r[2]+0; bestid = $1 }
      }
    }
    END { if (best > 0) print best, bestid }
  '
}

plan_comment_revision() { # <N> <commentId> -> revision или пусто
  issue_comment_dump "$1" | awk -v id="$2" '
    $1 == id && match($0, /agent-plan issue=[0-9]+ revision=[0-9]+/) {
      m=substr($0,RSTART,RLENGTH); split(m,a," "); split(a[3],r,"="); print r[2]; exit
    }'
}

# Последняя метка остановки/ошибки агента: "replan" | "blocked" | "error" (по Issue), иначе пусто.
latest_stop_marker() { # <N>
  issue_comment_dump "$1" | awk -v issue="$1" '
    {
      line=$0
      if (match(line, /agent-stop issue=[0-9]+ kind=[a-z]+/)) {
        m=substr(line,RSTART,RLENGTH); split(m,a," ")
        split(a[2],iv,"="); split(a[3],kd,"=")
        if (iv[2]+0 == issue+0 && kd[2] != "") { last=kd[2] }
      }
      if (match(line, /agent-error issue=[0-9]+/)) {
        m=substr(line,RSTART,RLENGTH); split(m,a," ")
        if (a[2]+0 == issue+0) { last="error" }
      }
    }
    END { if (last != "") print last }
  '
}

has_label() { # <N> <label>
  issue_labels "$1" | grep -Fxq "$2"
}

# --- GitHub: labels ---
_label_repo_exists() {
  gh_safe label list --json name --jq '.[].name' | grep -Fxq "$1"
}

add_label() { # <N> <label>
  local n="$1" label="$2" hl
  for hl in "${HUMAN_LABELS[@]}"; do
    if [ "$hl" = "$label" ]; then
      die "FORBIDDEN: label '$label' выставляет только человек/внешний reviewer"
    fi
  done
  if ! _label_repo_exists "$label"; then
    warn "label '$label' не создан в репозитории — пропуск (setup-labels.sh после merge)"
    return 0
  fi
  has_label "$n" "$label" || gh_safe issue edit "$n" --add-label "$label" >/dev/null 2>&1 \
    || warn "не удалось добавить label '$label' к Issue $n"
}

remove_label() { # <N> <label>
  local n="$1" label="$2"
  if has_label "$n" "$label"; then
    gh_safe issue edit "$n" --remove-label "$label" >/dev/null || true
  fi
}

comment_issue() { # <N> <text>
  local tmp
  tmp="$(mktemp "$STATE_DIR/.comment.XXXXXX")"
  printf '%s\n' "$2" >"$tmp"
  gh_safe issue comment "$1" --body-file "$tmp" >/dev/null || warn "не удалось опубликовать комментарий к Issue $1"
  rm -f "$tmp"
}

open_issues_with_label() {
  gh_safe issue list --state open --label agent:ready \
    --json number --jq '.[].number' 2>/dev/null || true
}

pr_url_for_head() { # <branch>
  gh_safe pr list --state open --head "$1" --json url --jq '.[0].url' 2>/dev/null || true
}

# --- Зависимости (конвенция: секция "## Зависимости" + ссылки #NNN) ---
deps_of() { # <N>
  issue_body "$1" | awk '/^##[[:space:]]+Зависимости/{f=1;next} /^##[[:space:]]/{f=0} f' \
    | grep -oE '#[0-9]+' | tr -d '#' | sort -un || true
}

blocking_deps() { # <N> -> открытые зависимости (пусто = не блокируют)
  local d out=()
  for d in $(deps_of "$1"); do
    [ "$d" = "$1" ] && continue
    if [ "$(issue_state "$d" 2>/dev/null || echo OPEN)" = "OPEN" ]; then
      out+=("$d")
    fi
  done
  printf '%s\n' "${out[@]:-}" | tr '\n' ' ' | sed 's/^ //; s/ $//'
}

# --- OpenCode: сессии (opencode api выполняет discovery/auth фонового сервиса) ---
oc_session_json() { "$OPENCODE_BIN" api get "/api/session/$1" 2>/dev/null || true; }

oc_session_alive() { # <SID>
  oc_session_json "$1" | grep -q '"id"'
}

oc_set_agent() { # <SID> <agent>
  "$OPENCODE_BIN" api post "/api/session/$1/agent" -d "{\"agent\":\"$2\"}" >/dev/null
}

oc_set_model() { # <SID> provider/model[#variant]
  local spec="$2" provider rest model variant="" payload
  provider="${spec%%/*}"; rest="${spec#*/}"
  case "$rest" in
    *'#'*) model="${rest%%#*}"; variant="${rest#*#}" ;;
    *)     model="$rest" ;;
  esac
  if [ -n "$variant" ]; then
    payload="{\"model\":{\"providerID\":\"$provider\",\"id\":\"$model\",\"variant\":\"$variant\"}}"
  else
    payload="{\"model\":{\"providerID\":\"$provider\",\"id\":\"$model\"}}"
  fi
  "$OPENCODE_BIN" api post "/api/session/$1/model" -d "$payload" >/dev/null
}

# Стартовый запуск: run создаёт сессию (id генерирует OpenCode) и отправляет
# планирующий промпт; stdout событий — в лог, session id извлекается из лога.
oc_start_planning_run() { # <N> <worktree> <model|EMPTY> <prompt>
  local n="$1" wt="$2" model="$3" prompt="$4" logf
  ensure_dirs
  logf="$STATE_DIR/logs/issue-$n-planning.log"
  (
    cd "$wt"
    if [ -n "$model" ]; then
      nohup "$OPENCODE_BIN" run --agent issue-architect -m "$model" --format json "$prompt" >"$logf" 2>&1 &
    else
      nohup "$OPENCODE_BIN" run --agent issue-architect --format json "$prompt" >"$logf" 2>&1 &
    fi
    printf '%s' $! >"$STATE_DIR/run-issue-$n.pid"
  )
  RUN_LOG="$logf"
}

# Фоновая отправка промпта в существующую сессию (тот же SID — контекст сохраняется).
oc_send_prompt() { # <N> <SID> <worktree> <text>
  local n="$1" sid="$2" wt="$3" text="$4" logf
  ensure_dirs
  logf="$STATE_DIR/logs/issue-$n-$(date -u +%Y%m%dT%H%M%S).prompt.log"
  (
    cd "$wt" 2>/dev/null || cd "$REPO_ROOT"
    nohup "$OPENCODE_BIN" run --session "$sid" --format json "$text" >"$logf" 2>&1 &
    printf '%s' $! >"$STATE_DIR/run-issue-$n.pid"
  )
  RUN_LOG="$logf"
}

oc_extract_session_id() { # <log>
  grep -oE 'ses_[A-Za-z0-9]+' "$1" 2>/dev/null | head -1 || true
}

: "${STOP_WAIT:=8}"   # секунд ожидания подтверждения остановки

# Активные исполнения на сервере: /api/session/active -> {"data":{"ses_x":{"type":"running"}}}
# Разбор — настоящий JSON-парсер (python3), НЕ подстроки grep:
#   - тело ответа читается отдельно, stderr — отдельно (диагностика в ACTIVE_LAST_ERROR);
#   - успех (0/1) возможен только при валидном JSON: корень — object, поле "data"
#     существует и является object, значения data — objects;
#   - активность = наличие SID именно среди КЛЮЧЕЙ data.
# Три состояния (код возврата):
#   0 — API ответил успешно, структура валидна, сессия активна;
#   1 — API ответил успешно, структура валидна, сессия НЕ активна (подтверждённое
#       отсутствие среди ключей data);
#   2 — API недоступен, ответ невалиден/структурно некорректен или парсер недоступен
#       (состояние не определимо — НЕ трактуется как «не активна»).
ACTIVE_LAST_ERROR=""
oc_session_running() { # <SID>
  local out prc=2
  ACTIVE_LAST_ERROR=""
  local errf=""
  if [ -d "$STATE_DIR" ]; then
    errf="$STATE_DIR/active-get.stderr.tmp"
  fi
  if [ -n "$errf" ]; then
    if ! out="$("$OPENCODE_BIN" api get /api/session/active 2>"$errf")"; then
      ACTIVE_LAST_ERROR="$(head -c 300 "$errf" 2>/dev/null || true)"
      return 2
    fi
  else
    if ! out="$("$OPENCODE_BIN" api get /api/session/active 2>/dev/null)"; then
      ACTIVE_LAST_ERROR="api call failed (no STATE_DIR for stderr capture)"
      return 2
    fi
  fi
  if printf '%s' "$out" | python3 -c '
import json, sys
sid = sys.argv[1]
try:
    doc = json.loads(sys.stdin.read())
except Exception:
    sys.exit(2)
if not isinstance(doc, dict):
    sys.exit(2)
if "data" not in doc:
    sys.exit(2)
data = doc["data"]
if not isinstance(data, dict):
    sys.exit(2)
for v in data.values():
    if not isinstance(v, dict):
        sys.exit(2)
sys.exit(0 if sid in data else 1)
' "$1" 2>/dev/null; then
    prc=0
  else
    prc=$?
  fi
  case "$prc" in
    0|1) return "$prc" ;;
    *)   ACTIVE_LAST_ERROR="${ACTIVE_LAST_ERROR:+$ACTIVE_LAST_ERROR; }json parse/structure rejected (rc=$prc)"
         return 2 ;;
  esac
}

# Безопасная остановка активной работы агента в сессии.
# Согласованная семантика (fail-safe):
#   return 0 — ТОЛЬКО если остановка ПОДТВЕРЖДЕНА: interrupt выполнен без ошибки
#     (или останавливать нечего), клиентский процесс фактически завершён, и
#     GET /api/session/active УСПЕШНО ответил, что сессия не активна.
#   return 1 — остановка НЕ подтверждена: ошибка interrupt, живой клиент, сессия
#     числится активной, либо состояние сессии НЕ УДАЛОСЬ подтвердить (ошибка или
#     некорректный ответ GET). Неопределимость никогда не трактуется как «не активна».
# Изменения в worktree не трогаются никогда: прерывается только исполнение.
stop_active_run() { # <N> <SID>
  local n="$1" sid="$2" pid="" err interrupt_failed=0
  local pidf="$STATE_DIR/run-issue-$n.pid"
  if [ -f "$pidf" ]; then
    pid="$(cat "$pidf" 2>/dev/null || true)"
  fi

  # Нечего останавливать: нет ни сессии, ни живого клиента
  if [ -z "$sid" ] && { [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; }; then
    rm -f "$pidf"
    return 0
  fi

  # 1) Серверный interrupt — ошибку НЕ игнорируем; она решающая (см. семантику выше)
  if [ -n "$sid" ]; then
    if err="$("$OPENCODE_BIN" api post "/api/session/$sid/interrupt" 2>&1)"; then
      log "Issue #$n: interrupt сессии $sid выполнен: $(printf '%s' "$err" | head -c 120)"
    else
      warn "Issue #$n: interrupt сессии $sid завершился ошибкой (остановка не может считаться подтверждённой): $(printf '%s' "$err" | head -c 200)"
      interrupt_failed=1
    fi
  fi

  # 2) Завершение клиентского процесса (TERM -> KILL)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    sleep 1
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi

  # 3) Подтверждение: процесс завершён И сессия ПОДТВРЖДЁННО не активна (state=1)
  #    И interrupt не падал. state=2 (GET недоступен/некорректен) — не подтверждение.
  local i alive state
  state=2
  i=0
  while [ "$i" -lt "$STOP_WAIT" ]; do
    alive=0
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && alive=1
    state=1
    if [ -n "$sid" ]; then
      oc_session_running "$sid" && state=0 || state=$?
    fi
    if [ "$alive" = "0" ] && [ "$state" = "1" ]; then
      if [ "$interrupt_failed" = "1" ]; then
        warn "Issue #$n: косвенные признаки покоя есть, но interrupt завершился ошибкой — остановка НЕ подтверждена"
        return 1
      fi
      rm -f "$pidf"
      log "Issue #$n: остановка агента подтверждена (сессия не активна по данным API, клиент завершён)"
      return 0
    fi
    sleep 1
    i=$((i+1))
  done
  case "$state" in
    2) warn "Issue #$n: состояние сессии НЕ УДАЛОСЬ подтвердить за ${STOP_WAIT}s (GET /api/session/active недоступен или ответил невалидно) — остановка НЕ подтверждена${ACTIVE_LAST_ERROR:+; детали: ${ACTIVE_LAST_ERROR}}" ;;
    0) warn "Issue #$n: остановка НЕ подтверждена за ${STOP_WAIT}s (сессия ${sid:-?} всё ещё активна)" ;;
    *) warn "Issue #$n: остановка НЕ подтверждена за ${STOP_WAIT}s (клиентский процесс ${pid:-?} не завершён)" ;;
  esac
  return 1
}

# --- Технические guard'ы в worktree (pre-commit/pre-push) ---
# Работают независимо от следования агента промпту: git сам выполняет хуки.
# Хранятся локально в worktree (core.hooksPath через extensions.worktreeConfig),
# в коммиты не попадают, на другие worktree не влияют.
install_plan_guards() { # <N> <worktree> <revision> <repo> [mode=approve|fix]
  local n="$1" wt="$2" rev="$3" repo="$4" mode="${5:-approve}" gd hooks
  [ -n "$wt" ] && [ -d "$wt" ] || { warn "guard: worktree '$wt' недоступен"; return 1; }
  case "$mode" in approve|fix) : ;; *) warn "guard: неизвестный режим '$mode'"; return 1 ;; esac
  "$GIT_BIN" -C "$wt" config extensions.worktreeConfig true >/dev/null 2>&1 || return 1
  gd="$("$GIT_BIN" -C "$wt" rev-parse --git-dir 2>/dev/null)" || return 1
  case "$gd" in /*) : ;; *) gd="$wt/$gd" ;; esac
  hooks="$gd/guards"
  mkdir -p "$hooks" || return 1
  local tmpl rendered name
  tmpl="$PROMPTS_DIR/plan-guard.sh"
  [ -f "$tmpl" ] || { warn "guard: шаблон $tmpl не найден"; return 1; }
  rendered="$(subst "$(cat "$tmpl")" ISSUE="$n" REVISION="$rev" REPO="$repo" GH="$GH" MODE="$mode")"
  for name in pre-commit pre-push; do
    printf '%s\n' "$rendered" > "$hooks/$name" || return 1
    chmod +x "$hooks/$name" || return 1
  done
  "$GIT_BIN" -C "$wt" config --worktree core.hooksPath "$hooks" >/dev/null 2>&1 || return 1
  log "Issue #$n: технические guard'ы плана установлены (mode=$mode, revision $rev, pre-commit/pre-push)"
  return 0
}

remove_plan_guards() { # <worktree>
  local wt="$1" gd hooks
  [ -n "$wt" ] && [ -d "$wt" ] || return 0
  gd="$("$GIT_BIN" -C "$wt" rev-parse --git-dir 2>/dev/null)" || return 0
  case "$gd" in /*) : ;; *) gd="$wt/$gd" ;; esac
  hooks="$gd/guards"
  rm -f "$hooks/pre-commit" "$hooks/pre-push" 2>/dev/null || true
  "$GIT_BIN" -C "$wt" config --worktree --unset core.hooksPath >/dev/null 2>&1 || true
}

# --- Git / worktree (без destructive-команд, чужие ветки не трогаем) ---
issue_slug() {
  echo "$1" | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-40 | sed -E 's/-+$//'
}

worktree_path() { printf '%s/issue-%s' "$WORKTREES_ROOT" "$1"; }

worktree_registered() {
  "$GIT_BIN" -C "$REPO_ROOT" worktree list --porcelain 2>/dev/null | grep -Fxq "worktree $1"
}

worktree_add() { # <N> <branch>
  local n="$1" branch="$2" wt
  wt="$(worktree_path "$n")"
  if worktree_registered "$wt"; then
    return 0
  fi
  if "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$branch" \
     || "$GIT_BIN" -C "$REPO_ROOT" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    die "ветка '$branch' уже существует; переиспользование чужих веток запрещено — проверьте вручную"
  fi
  mkdir -p "$(dirname "$wt")"
  "$GIT_BIN" -C "$REPO_ROOT" worktree add -b "$branch" "$wt" origin/main >/dev/null
}

# --- tmux ---
tmux_has_session() { "$TMUX_BIN" has-session -t "$TMUX_SESSION" 2>/dev/null; }

tmux_window_exists() { # <window-name>
  tmux_has_session \
    && "$TMUX_BIN" list-windows -t "$TMUX_SESSION" -F '#{window_name}' 2>/dev/null | grep -Fxq "$1"
}

# Открывает (пересоздаёт) окно issue-<N> с клиентом mini, прикреплённым к сессии SID.
tmux_open_issue_window() { # <N> <SID> <worktree> <agent>
  local name="issue-$1" sid="$2" wt="$3" agent="$4" pane_log
  ensure_dirs
  pane_log="$STATE_DIR/logs/tmux-$name-$(date -u +%Y%m%dT%H%M).log"
  tmux_has_session || "$TMUX_BIN" new-session -d -s "$TMUX_SESSION" -n control "sleep infinity"
  if tmux_window_exists "$name"; then
    "$TMUX_BIN" kill-window -t "$TMUX_SESSION:$name" 2>/dev/null || true
  fi
  "$TMUX_BIN" new-window -t "$TMUX_SESSION" -n "$name" -c "$wt" \
    "$OPENCODE_BIN mini --session $sid --agent $agent; exec bash"
  "$TMUX_BIN" set -t "$TMUX_SESSION:$name" remain-on-exit on 2>/dev/null || true
  "$TMUX_BIN" pipe-pane -t "$TMUX_SESSION:$name" -o "cat >> '$pane_log'" 2>/dev/null || true
}

# --- Прочее ---
require_cmd() { command -v "$1" >/dev/null 2>&1; }

prompt_template() { cat "$PROMPTS_DIR/$1"; }

subst() { # <template> KEY=VALUE...
  local text="$1"; shift
  local kv key val
  for kv in "$@"; do
    key="${kv%%=*}"; val="${kv#*=}"
    text="${text//"{{$key}}"/$val}"
  done
  printf '%s' "$text"
}

count_active_flows() {
  local f s active=0
  for f in "$STATE_DIR"/issue-*.env; do
    [ -e "$f" ] || continue
    s="$(grep -m1 '^STATE=' "$f" | cut -d= -f2- | tr -d '"')"
    case "$s" in
      planning|plan_review|approved|implementing|pr_ready|review|changes_requested|ready_to_merge)
        active=$((active+1)) ;;
    esac
  done
  echo "$active"
}

tracked_issues() {
  local f
  for f in "$STATE_DIR"/issue-*.env; do
    [ -e "$f" ] || continue
    basename "$f" | sed -E 's/^issue-([0-9]+)\.env$/\1/'
  done
}
