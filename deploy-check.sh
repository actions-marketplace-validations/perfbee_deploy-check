#!/usr/bin/env bash
# PerfBee deploy check: crawl a site after a deploy, compare it with the previous crawl and report what got worse.
#
# Needs bash, curl and jq. Runs in GitHub Actions, GitLab CI, Azure Pipelines or any other runner with a shell.
#   PERFBEE_API_KEY   a key with the `crawl` scope (Settings > API keys). Keep it in your CI secrets, never in the repository.
#   PERFBEE_SITE      the site, as in My Sites: https://your-site.com, or its id
# Optional:
#   PERFBEE_FAIL_ON   never (default: only report), errors or warnings
#   PERFBEE_MODE      full (default) or fast (links and what they answer, not what is on the pages)
#   PERFBEE_MAX_PAGES pages to check at most, default 500
#   PERFBEE_TIMEOUT   seconds to wait for the crawl, default 1800
#   PERFBEE_RUN_KEY   one value per intended crawl; taken from the CI system when it is not set
#   PERFBEE_SUMMARY   a file for the Markdown report; taken from the CI system when it is not set
#
# Exit 0: checked, or the check could not finish (it says so, and a deploy never fails for it).
# Exit 1: something got worse and PERFBEE_FAIL_ON asks to fail. Exit 2: a setting is missing or wrong.
set -euo pipefail

API="${PERFBEE_API:-https://dashboard.perfbee.com/api/v1}"
SITE="${PERFBEE_SITE:-}"
FAIL_ON="${PERFBEE_FAIL_ON:-never}"
MODE="${PERFBEE_MODE:-full}"
MAX_PAGES="${PERFBEE_MAX_PAGES:-500}"
TIMEOUT="${PERFBEE_TIMEOUT:-1800}"
WAIT_SECONDS=25          # the longest ?wait the API accepts
PROCESSING_ASKS=60       # how often to ask, after the crawl, whether its data is ready (DEFAULT_PAUSE apart)
AFTER_CRAWL=720          # seconds the two waits after the crawl may take together, so a job limit 15 minutes above the timeout is enough
READY_ASKS=25            # how often to ask for the comparison: the API may still be asking missing pages what they answer now
MAX_MISSES=30            # answers in a row the API may fail to give before the check stops
DEFAULT_PAUSE=10         # seconds to pause when the API gives no Retry-After
SHOW=10                  # addresses listed per kind of change

umask 077
WORK=""
decided=""               # set where the script chooses its exit code itself

# A command that fails unexpectedly must not fail a deploy: the exit code is then 0, and the log says so.
leave() {
  local code=$?
  [ -z "$WORK" ] || rm -rf "$WORK"
  [ -n "$decided" ] || { echo "PerfBee: not checked, the script stopped with code $code."; exit 0; }
}
trap leave EXIT
WORK="$(mktemp -d)"

# ---- output ----

if [ -n "${GITHUB_ACTIONS:-}" ]; then CI_KIND=github; elif [ -n "${TF_BUILD:-}" ]; then CI_KIND=azure; else CI_KIND=other; fi
SUMMARY="${PERFBEE_SUMMARY:-${GITHUB_STEP_SUMMARY:-}}"

# Text that came from the API or the site: one line, no control characters, nothing a CI system reads as a command.
one_line() {
  jq -Rrs 'explode | map(if . < 32 or (. >= 127 and . < 160) or (. >= 8232 and . <= 8238) or (. >= 8294 and . <= 8297) then 32 else . end)
    | implode | gsub("##+"; "#") | gsub("::"; ": :") | gsub("^ +| +$"; "") | .[0:500]'
}

# leave_with CODE
leave_with() {
  decided=1
  exit "$1"
}

# annotate LEVEL TEXT: LEVEL is error, warning or notice. Shown on the run's page where the CI system can.
annotate() {
  local level="$1" text
  text="$(printf '%s' "$2" | one_line)"
  case "$CI_KIND" in
    github) echo "::$level title=PerfBee deploy check::${text//%/%25}" ;;
    azure)
      if [ "$level" = notice ]; then echo "PerfBee: $text"; else echo "##vso[task.logissue type=$level]PerfBee: ${text//%/%AZP25}"; fi ;;
    *) echo "PerfBee: $text" ;;
  esac
}

summary() {
  cat >> "${SUMMARY:-/dev/null}"      # it always reads: a closed pipe would stop the command that writes
}

# result NAME ERRORS WARNINGS: the step's outputs in GitHub Actions.
result() {
  [ -z "${GITHUB_OUTPUT:-}" ] || {
    echo "result=$1"
    echo "errors=$2"
    echo "warnings=$3"
    echo "report-url=${report:-}"
  } >> "$GITHUB_OUTPUT"
}

# not_checked TEXT: the check has no verdict. A deploy never fails for it.
not_checked() {
  local text
  text="$(printf '%s' "$1" | one_line)"
  annotate warning "Not checked: $text"
  printf '## PerfBee deploy check\n\n**Not checked.** `%s`\n' "${text//\`/\'}" | summary
  finish not_checked 0 0
  leave_with 0
}

wrong_setting() {
  annotate error "$1"
  leave_with 2
}

finish() {
  result "$1" "$2" "$3"
  if [ "$CI_KIND" = azure ] && [ -n "$SUMMARY" ] && [ -f "$SUMMARY" ]; then echo "##vso[task.uploadsummary]$SUMMARY"; fi
}

# ---- settings ----

for tool in curl jq; do
  command -v "$tool" > /dev/null 2>&1 || { echo "PerfBee: $tool is required" >&2; leave_with 2; }
done
[ -n "${PERFBEE_API_KEY:-}" ] || wrong_setting "PERFBEE_API_KEY is not set."
case "$PERFBEE_API_KEY" in *[!A-Za-z0-9_-]*) wrong_setting "PERFBEE_API_KEY does not look like a PerfBee key." ;; esac
[ -n "$SITE" ] || wrong_setting "PERFBEE_SITE is not set. Give the site's address, for example https://your-site.com."
case "$FAIL_ON" in never | errors | warnings) ;; *) wrong_setting "PERFBEE_FAIL_ON must be never, errors or warnings." ;; esac
case "$MODE" in full | fast) ;; *) wrong_setting "PERFBEE_MODE must be full or fast." ;; esac
case "$MAX_PAGES" in '' | 0* | *[!0-9]*) wrong_setting "PERFBEE_MAX_PAGES must be a number from 1 up." ;; esac
case "$TIMEOUT" in '' | *[!0-9]*) wrong_setting "PERFBEE_TIMEOUT must be a number of seconds." ;; esac

if [ -z "$SUMMARY" ] && [ "$CI_KIND" = azure ]; then
  SUMMARY="${AGENT_TEMPDIRECTORY:-$PWD}/perfbee-deploy-check.md"
  : > "$SUMMARY"
fi

# One key per run and attempt: a request sent again never starts a second crawl.
RUN_KEY="${PERFBEE_RUN_KEY:-}"
if [ -z "$RUN_KEY" ]; then
  if [ -n "${GITHUB_RUN_ID:-}" ]; then RUN_KEY="github-$GITHUB_RUN_ID-${GITHUB_RUN_ATTEMPT:-1}-${GITHUB_JOB:-job}"
  elif [ -n "${CI_JOB_ID:-}" ]; then RUN_KEY="gitlab-$CI_JOB_ID"
  elif [ -n "${BUILD_BUILDID:-}" ]; then RUN_KEY="azure-$BUILD_BUILDID-${SYSTEM_JOBATTEMPT:-1}"
  else RUN_KEY="run-$(date +%s)-$$"; fi
  RUN_KEY="$RUN_KEY-$(printf '%s' "$SITE $MODE $MAX_PAGES" | cksum | cut -d ' ' -f 1)"      # two sites in one job are two crawls
fi

# ---- the API ----

printf 'Authorization: Bearer %s\n' "$PERFBEE_API_KEY" > "$WORK/auth"     # a file, so the key is not in the process list

# api METHOD PATH [curl options]: sets $status ("000": no answer); the answer is in $WORK/body, its headers in $WORK/headers.
api() {
  local method="$1" path="$2"
  shift 2
  : > "$WORK/body"
  : > "$WORK/headers"
  status="$(curl --silent --max-time $((WAIT_SECONDS + 15)) --request "$method" --header "@$WORK/auth" \
    --header "Accept: application/json" --output "$WORK/body" --dump-header "$WORK/headers" --write-out '%{http_code}' \
    "$@" "$API$path")" || status=000
}

value() { jq -r "$1 // empty" "$WORK/body" 2> /dev/null || true; }

problem() {
  local detail
  detail="$(value .detail)"
  echo "${detail:-no answer from the PerfBee API (HTTP $status)}"
}

# pause_from_answer SECONDS: sleeps as long as the API asked (Retry-After), or SECONDS when it did not say.
pause_from_answer() {
  local pause
  pause="$(tr -d '\r' < "$WORK/headers" | awk -F': *' 'tolower($1) == "retry-after" { found = $2 } END { print found }')"
  case "$pause" in '' | *[!0-9]*) pause="$1" ;; esac
  [ "$pause" -eq 0 ] || sleep "$pause"
}

# worth_asking_again: the answer was a passing trouble (no answer, a busy server), not a refusal.
worth_asking_again() {
  case "$status" in 000 | 429 | 5??) return 0 ;; *) return 1 ;; esac
}

# ---- 1. start the crawl ----

case "$SITE" in
  *[!0-9]*)
    case "$SITE" in http://* | https://*) ;; *) SITE="https://$SITE" ;; esac
    target="$(jq -n --arg url "$SITE" '{url: $url}')" ;;
  *) target="$(jq -n --argjson id "$SITE" '{site_id: $id}')" ;;
esac
payload="$(printf '%s' "$target" | jq --arg mode "$MODE" --argjson pages "$MAX_PAGES" '. + {mode: $mode, max_pages: $pages}')"
for attempt in 1 2 3 4; do
  api POST /crawls --header "Content-Type: application/json" --header "Idempotency-Key: $RUN_KEY" --data "$payload"
  case "$status:$(value .code)" in
    000:* | 5??:* | *:idempotency_in_progress | *:rate_limited) [ "$attempt" = 4 ] || pause_from_answer "$DEFAULT_PAUSE" ;;
    *) break ;;
  esac
done
case "$status" in 200 | 202) ;; *) not_checked "$(problem)" ;; esac
crawl_id="$(value .id)"
report="$(value .report_url | one_line)"
case "$crawl_id" in '' | *[!A-Za-z0-9-]*) not_checked "The PerfBee API gave an answer this script does not know." ;; esac
echo "PerfBee: crawling $(printf '%s' "$SITE" | one_line). Report: $report"

# ---- 2. wait for the crawl, then for its data ----

started="$(date +%s)"
state=pending
misses=0
while :; do
  api GET "/crawls/$crawl_id?wait=$WAIT_SECONDS"
  if [ "$status" = 200 ]; then
    state="$(value .status)"
    case "$state" in completed | failed | cancelled | partial) break ;; esac
    misses=0
    pause_from_answer 0      # the server had no free wait: ask again after what it said
  elif worth_asking_again && [ "$misses" -lt "$MAX_MISSES" ]; then
    misses=$((misses + 1))
    pause_from_answer "$DEFAULT_PAUSE"
  else
    not_checked "$(problem)"
  fi
  [ $(($(date +%s) - started)) -lt "$TIMEOUT" ] || not_checked "The crawl was not over after $TIMEOUT seconds. It goes on: $report"
done
if [ "$state" != completed ]; then
  why="$(value .error)"
  not_checked "${why:-The crawl ended as $state.} Report: $report"
fi
over="$(date +%s)"
in_time() { [ $(($(date +%s) - over)) -lt "$AFTER_CRAWL" ]; }
asks=0
while [ "$(value .processing.inventory)" = pending ] && [ "$asks" -lt "$PROCESSING_ASKS" ] && in_time; do
  asks=$((asks + 1))
  sleep "$DEFAULT_PAUSE"
  api GET "/crawls/$crawl_id"
  [ "$status" = 200 ] || worth_asking_again || break
  [ "$status" = 200 ] || echo '{"processing": {"inventory": "pending"}}' > "$WORK/body"
done

# ---- 3. compare ----

asks=0
while :; do
  asks=$((asks + 1))
  api GET "/crawls/$crawl_id/deploy-check?limit=$SHOW"
  [ "$status" = 409 ] || worth_asking_again || break
  if [ "$asks" -ge "$READY_ASKS" ] || ! in_time; then break; fi
  pause_from_answer "$DEFAULT_PAUSE"
done
[ "$status" = 200 ] || not_checked "$(problem)"
verdict="$(value .result)"
errors="$(value .summary.errors)"
warnings="$(value .summary.warnings)"
for number in "$errors" "$warnings"; do
  case "$number" in '' | *[!0-9]*) not_checked "The PerfBee API gave an answer this script does not know." ;; esac
done
if [ "$verdict" = not_checked ]; then
  not_checked "The site refused the PerfBee crawler ($(value .not_checked_reason)). See https://perfbee.com/bot to let it in."
fi

# ---- 4. report ----

# Site text (addresses, titles) is cut, made one line, and in Markdown put into code spans, so it is only ever shown.
SHARED='
  def clean: tostring | explode
    | map(if . < 32 or (. >= 127 and . < 160) or (. >= 8232 and . <= 8238) or (. >= 8294 and . <= 8297) then 32 else . end)
    | implode | gsub("##+"; "#") | gsub("::"; ": :") | if length > 300 then .[0:300] + "..." else . end;
  def code: clean | gsub("`"; "\u0027") | if test("^ *$") then "(empty)" else "`" + . + "`" end;
  def more: if .truncated then .count - (.items | length) else 0 end;
'
headline="$(jq -r "$SHARED"'
  if .result == "no_previous" then "First crawl of this site in this mode: \(.current.pages) pages. The next deploy is compared with it."
  elif .result == "ok" then "Nothing got worse on \(.current.pages) pages."
    + ([.changes[] | select(.code == "pages_refused") | " \(.label | clean)."] | join(""))
  else ([(.summary.errors | select(. > 0) | "\(.) error" + (if . == 1 then "" else "s" end)),
        (.summary.warnings | select(. > 0) | "\(.) warning" + (if . == 1 then "" else "s" end))] | join(", "))
       + (if .previous then " since the previous crawl." else "." end) end' "$WORK/body")"
jq -r "$SHARED"'
  def text: "  - " + (.url | clean)
    + (if .previous != null and .current != null then " (was: \(.previous | clean), now: \(.current | clean))"
       elif .current != null then " (\(.current | clean))" else "" end)
    + (if .found_on then ", linked from " + (.found_on | clean) else "" end);
  .changes[] | "\(.severity | ascii_upcase | clean): \(.label | clean)", (.items[] | text),
    (if more > 0 then "  - and \(more) more" else empty end)' "$WORK/body"
jq -r --arg headline "$headline" --arg report "$report" "$SHARED"'
  def line: "- " + (.url | code)
    + (if .previous != null and .current != null then ": was \(.previous | code), now \(.current | code)"
       elif .current != null then ": \(.current | code)" else "" end)
    + (if .found_on then ", linked from " + (.found_on | code) else "" end);
  "## PerfBee deploy check", "", "**\($headline)**", "",
  (.changes[] | select(.severity != "info")
    | "### \(if .severity == "error" then "Error" else "Warning" end): \(.label | clean)", "", (.items[] | line),
      (if more > 0 then "- and \(more) more in the report" else empty end), "", (.fix | clean), ""),
  ([.changes[] | select(.severity == "info")] | select(length > 0)
    | "<details><summary>Other changes: \(map(.label | clean) | join(", "))</summary>", "",
      (.[] | "**\(.label | clean)**", "", (.items[] | line), (if more > 0 then "- and \(more) more in the report" else empty end), ""),
      "</details>", ""),
  (select(.pages_compared == false) | "Only broken links were compared. \(.pages_note // "" | clean)", ""),
  (select((.not_reached // 0) > 0) | "\(.not_reached) pages of the previous crawl were not reached this time, so they were not compared.", ""),
  "[Open the report](\($report))"' "$WORK/body" | summary

case "$verdict" in
  errors) annotate "$([ "$FAIL_ON" = never ] && echo warning || echo error)" "$headline Report: $report" ;;
  warnings) annotate "$([ "$FAIL_ON" = warnings ] && echo error || echo warning)" "$headline Report: $report" ;;
  *) annotate notice "$headline" ;;
esac
finish "$verdict" "$errors" "$warnings"
case "$FAIL_ON:$verdict" in errors:errors | warnings:errors | warnings:warnings) leave_with 1 ;; esac
leave_with 0
