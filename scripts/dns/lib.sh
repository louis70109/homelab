#!/usr/bin/env bash
# scripts/dns 共用函式。由其他腳本 source，不要直接執行。
#
# 相容 macOS 內建的 bash 3.2：不用關聯陣列、${var,,}、mapfile。
# 只在人類自己的電腦上執行（AGENTS.md 第 7 條：agent 不能碰網域和雲端帳號）。

set -euo pipefail

DNS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_ROOT="${DNS_DIR}/.state"
AWS_DOMAINS_REGION="us-east-1"   # route53domains 只在 us-east-1
CF_API="https://api.cloudflare.com/client/v4"

DRY_RUN="${DRY_RUN:-0}"
DOMAIN="${DOMAIN:-}"
ASSUME_YES=0

# ---------- 輸出 ----------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'; C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YLW=""; C_DIM=""; C_OFF=""
fi
info() { printf '%s\n' "$*" >&2; }
ok()   { printf '%s✔ %s%s\n' "$C_GRN" "$*" "$C_OFF" >&2; }
warn() { printf '%s! %s%s\n' "$C_YLW" "$*" "$C_OFF" >&2; }
die()  { printf '%s✘ %s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
step() { printf '\n%s== %s ==%s\n' "$C_DIM" "$*" "$C_OFF" >&2; }

# ---------- 共用參數 ----------
# 用法：parse_common_args "$@"
#   --domain <網域>   預先指定網域（仍會驗證並要求確認）
#   --dry-run         只印出會做什麼，不真的改任何東西
#   --yes             跳過一般確認；「輸入網域確認」的危險步驟仍然會問
parse_common_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain) [ $# -ge 2 ] || die "--domain 後面要接網域"; DOMAIN="$2"; shift 2 ;;
      --domain=*) DOMAIN="${1#--domain=}"; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "不認得的參數：$1（用 --help 看用法）" ;;
    esac
  done
  if [ "$DRY_RUN" = "1" ]; then
    warn "DRY RUN：只會讀取和顯示，不會修改 AWS 或 Cloudflare 上的任何東西"
  fi
}

# ---------- 互動 ----------
# 從終端機讀輸入，即使 stdin 被導向（例如 curl | bash）也能互動。
prompt() {  # prompt "問題" 變數名稱
  local __q="$1" __var="$2" __ans=""
  if [ -r /dev/tty ]; then
    printf '%s' "$__q" > /dev/tty
    IFS= read -r __ans < /dev/tty || true
  else
    die "需要互動輸入，但找不到終端機（/dev/tty）"
  fi
  printf -v "$__var" '%s' "$__ans"
}

confirm() {  # confirm "要繼續嗎？" → 回答 y 才回傳 0
  [ "$ASSUME_YES" = "1" ] && return 0
  local ans=""
  prompt "$1 [y/N] " ans
  case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# 危險步驟：要操作人員把網域完整打一次才繼續，--yes 也不能跳過。
confirm_by_typing_domain() {  # confirm_by_typing_domain "要做的事"
  local typed=""
  warn "$1"
  prompt "請輸入網域「${DOMAIN}」確認（輸入其他內容會取消）：" typed
  typed="$(normalize_domain "$typed")"
  [ "$typed" = "$DOMAIN" ] || die "輸入的網域不一致，已取消。"
  ok "已確認"
}

# ---------- 網域驗證 ----------
# 把使用者輸入整理成乾淨的網域：去空白、轉小寫、去掉 http(s)://、路徑、port、結尾的點。
normalize_domain() {
  local d="$1"
  d="$(printf '%s' "$d" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
  d="${d#http://}"; d="${d#https://}"
  d="${d%%/*}"; d="${d%%\?*}"; d="${d%%#*}"
  d="${d%%:*}"
  while [ "${d%.}" != "$d" ]; do d="${d%.}"; done
  printf '%s' "$d"
}

# 檢查格式。回傳 0 = 合法；不合法時把原因印到 stderr。
validate_domain_format() {
  local d="$1" label rest
  if [ -z "$d" ]; then info "網域不能是空的"; return 1; fi
  if [ "${#d}" -gt 253 ]; then info "網域太長（最多 253 個字元）"; return 1; fi
  case "$d" in
    *..*) info "不能有連續的點"; return 1 ;;
    .*)   info "不能用點開頭"; return 1 ;;
    *.*)  : ;;
    *)    info "至少要有一個點，例如 example.com"; return 1 ;;
  esac
  case "$d" in
    \*.*) info "不能用萬用字元（*）"; return 1 ;;
  esac
  rest="$d"
  while [ -n "$rest" ]; do
    label="${rest%%.*}"
    if [ "$label" = "$rest" ]; then rest=""; else rest="${rest#*.}"; fi
    if [ -z "$label" ] || [ "${#label}" -gt 63 ]; then
      info "「${label}」這一段長度要在 1 到 63 個字元之間"; return 1
    fi
    if ! [[ "$label" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
      info "「${label}」只能用英文小寫、數字和連字號，而且不能用連字號開頭或結尾（中文網域請先轉成 xn-- 開頭的 punycode）"
      return 1
    fi
  done
  label="${d##*.}"
  if ! [[ "$label" =~ ^([a-z]{2,63}|xn--[a-z0-9-]{1,59})$ ]]; then
    info "最後一段（${label}）不是有效的網域後綴"; return 1
  fi
  return 0
}

# 要求輸入網域並驗證：格式 → 顯示 → 操作人員確認。
# 已經用 --domain 或 DOMAIN 環境變數給過時，一樣要驗證和確認。
ask_domain() {
  local raw="${DOMAIN:-}" norm="" tries=0
  while :; do
    if [ -z "$raw" ]; then
      prompt "請輸入要處理的網域（例如 example.com，不要加 www 或 ai）：" raw
    fi
    norm="$(normalize_domain "$raw")"
    if validate_domain_format "$norm"; then
      break
    fi
    tries=$((tries + 1))
    [ "$tries" -lt 3 ] || die "連續 3 次輸入無效，結束。"
    warn "「${raw}」不是有效的網域，請重新輸入。"
    raw=""
  done
  case "$norm" in
    www.*|ai.*) warn "你輸入的是子網域（${norm}）。這些腳本要的是主網域，例如 ${norm#*.}"
                confirm "確定要用「${norm}」嗎？" || die "已取消。" ;;
  esac
  if [ "$norm" != "$raw" ]; then
    info "已整理成：${norm}"
  fi
  DOMAIN="$norm"
  info "網域：${C_GRN}${DOMAIN}${C_OFF}"
  # setup.sh 已經確認過同一個網域時，不重複問
  if [ "${DOMAIN_CONFIRMED:-}" != "$DOMAIN" ]; then
    confirm "這個網域正確嗎？" || die "已取消。"
  fi
  STATE_DIR="${STATE_ROOT}/${DOMAIN}"
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_ROOT" "$STATE_DIR"
}

# 公開 DNS 查詢：確認網域真的存在，並顯示目前的 nameserver。
show_public_ns() {
  local ns=""
  if command -v dig >/dev/null 2>&1; then
    ns="$(dig +short NS "$DOMAIN" @1.1.1.1 2>/dev/null | sed 's/\.$//' | sort | tr '\n' ' ')"
  fi
  if [ -n "$ns" ]; then
    info "目前公開的 nameserver：${ns}"
  else
    warn "查不到 ${DOMAIN} 的 NS 紀錄（網域可能不存在、打錯，或 dig 沒裝）"
  fi
  printf '%s' "$ns"
}

# 確認網域註冊在目前這個 AWS 帳號裡（避免打成別人的網域）。
verify_domain_in_aws() {
  local out
  if ! out="$(aws route53domains get-domain-detail --domain-name "$DOMAIN" \
      --region "$AWS_DOMAINS_REGION" --output json 2>&1)"; then
    info "$out"
    die "${DOMAIN} 不在這個 AWS 帳號的 Route 53 Registered domains 裡。請確認網域拼字和 AWS_PROFILE。"
  fi
  printf '%s' "$out" > "${STATE_DIR}/aws-domain-detail.json"
  ok "AWS 帳號裡找得到 ${DOMAIN}（到期日：$(printf '%s' "$out" | jq -r '.ExpirationDate // "未知"')）"
}

# ---------- 工具檢查 ----------
require_cmds() {
  local c missing=""
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing="${missing} ${c}"; done
  [ -z "$missing" ] || die "缺少指令：${missing}（macOS 可以用 brew install 安裝）"
}

require_env() {
  local v missing=""
  for v in "$@"; do [ -n "${!v:-}" ] || missing="${missing} ${v}"; done
  [ -z "$missing" ] || die "缺少環境變數：${missing}"
}

# ---------- 執行 ----------
# 會修改東西的指令一律透過 run；DRY_RUN=1 時只印出來。
run() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run]%s' "$C_YLW" "$C_OFF" >&2; printf ' %q' "$@" >&2; printf '\n' >&2
    return 0
  fi
  "$@"
}

# ---------- Cloudflare API ----------
# cf GET /zones?name=example.com
# cf POST /zones '{"name":"example.com"}'
# 失敗（success=false）時印出錯誤並結束。寫入類的請求在 DRY_RUN 時不送出。
cf() {
  local method="$1" path="$2" body="${3:-}" resp
  if [ "$method" != "GET" ] && [ "$DRY_RUN" = "1" ]; then
    printf '%s[dry-run]%s %s %s %s\n' "$C_YLW" "$C_OFF" "$method" "$path" "$body" >&2
    printf '{"success":true,"dry_run":true,"result":{}}'
    return 0
  fi
  if [ -n "$body" ]; then
    resp="$(curl -sS -X "$method" "${CF_API}${path}" \
      -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
      -H "Content-Type: application/json" --data "$body")"
  else
    resp="$(curl -sS -X "$method" "${CF_API}${path}" \
      -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}")"
  fi
  if [ "$(printf '%s' "$resp" | jq -r '.success // false')" != "true" ]; then
    info "Cloudflare API 失敗：${method} ${path}"
    printf '%s' "$resp" | jq -r '.errors[]? | "  [\(.code)] \(.message)"' >&2 || info "$resp"
    exit 1
  fi
  printf '%s' "$resp"
}

cf_zone_id() {  # 找不到時印出空字串
  cf GET "/zones?name=${DOMAIN}" | jq -r '.result[0].id // empty'
}

# ---------- 階段驗證 ----------
# 每個階段通過驗證後，寫一個標記檔；下一個階段開始前檢查前一階段的標記。
# 標記只代表「上次驗證通過」，關鍵條件（例如 zone 是否 Active）在下一階段仍會重新檢查一次。

mark_stage_done() {  # mark_stage_done 02
  [ "$DRY_RUN" = "1" ] && return 0
  date -u +%Y-%m-%dT%H:%M:%SZ > "${STATE_DIR}/stage-$1.done"
  ok "階段 $1 驗證通過，已記錄"
}

require_stage() {  # require_stage 01 "請先執行 01-export.sh"
  if [ ! -f "${STATE_DIR}/stage-$1.done" ]; then
    die "階段 $1 還沒有通過驗證。$2"
  fi
  info "${C_DIM}階段 $1 已在 $(cat "${STATE_DIR}/stage-$1.done") 通過驗證${C_OFF}"
}

# 確認現在登入的 AWS 帳號是對的。需要 MFA 或 SSO 的 profile，請先登入再執行。
verify_aws_identity() {
  local id
  if ! id="$(aws sts get-caller-identity --output json 2>&1)"; then
    info "$id"
    die "AWS 憑證無效或已過期。SSO 請先執行：aws sso login --profile <profile>；需要 MFA 的 profile 請先取得 session token。"
  fi
  info "AWS 帳號：$(printf '%s' "$id" | jq -r '.Account')（$(printf '%s' "$id" | jq -r '.Arn')）"
  if [ "${AWS_ACCOUNT_CONFIRMED:-}" != "$(printf '%s' "$id" | jq -r '.Account')" ]; then
    confirm "這是你註冊網域的 AWS 帳號嗎？" || die "已取消。請切換 AWS_PROFILE 後再執行。"
    AWS_ACCOUNT_CONFIRMED="$(printf '%s' "$id" | jq -r '.Account')"
  fi
}

# 確認 Cloudflare token 有效，而且指到正確的帳號。
verify_cf_identity() {
  local tok acct
  tok="$(curl -sS "${CF_API}/user/tokens/verify" -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}")"
  [ "$(printf '%s' "$tok" | jq -r '.result.status // empty')" = "active" ] \
    || die "CLOUDFLARE_API_TOKEN 無效或已停用"
  acct="$(cf GET "/accounts/${CLOUDFLARE_ACCOUNT_ID}" | jq -r '.result.name')"
  info "Cloudflare 帳號：${acct}（${CLOUDFLARE_ACCOUNT_ID}）"
  if [ "${CF_ACCOUNT_CONFIRMED:-}" != "$CLOUDFLARE_ACCOUNT_ID" ]; then
    confirm "這是你要用的 Cloudflare 帳號嗎？" || die "已取消。請確認 CLOUDFLARE_ACCOUNT_ID。"
  fi
  ok "Cloudflare token 有效（請確認帳號已開啟 2FA）"
}

# 用公開 DNS（1.1.1.1 和 8.8.8.8）查詢，兩邊都要一致才算通過。
dig_public() {  # dig_public TYPE NAME → 排序後一行
  local t="$1" n="$2" a b
  command -v dig >/dev/null 2>&1 || die "需要 dig（macOS 內建）"
  a="$(dig +short "$t" "$n" @1.1.1.1 2>/dev/null | sed 's/\.$//' | tr '[:upper:]' '[:lower:]' | sort | tr '\n' ' ' | sed 's/ $//')"
  b="$(dig +short "$t" "$n" @8.8.8.8 2>/dev/null | sed 's/\.$//' | tr '[:upper:]' '[:lower:]' | sort | tr '\n' ' ' | sed 's/ $//')"
  if [ "$a" != "$b" ]; then
    warn "1.1.1.1 和 8.8.8.8 的結果不一樣（${t} ${n}），可能還在生效中"
  fi
  printf '%s' "$a"
}

# 檢查網址回應的 HTTP 狀態碼。
http_status() {  # http_status URL → 例如 200
  curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "$1" 2>/dev/null || printf '000'
}
