#!/usr/bin/env bash
# 04-tunnel-access.sh：建立 Cloudflare Tunnel 和 ai.<網域>，再用 Cloudflare Access 只開放給白名單 email。
# 只需要 02 完成（zone 是 Active），不用等 03 的註冊商轉移。可以重複執行。
set -euo pipefail
# shellcheck source=scripts/dns/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
用法：scripts/dns/04-tunnel-access.sh [--domain example.com] [--dry-run]

需要的環境變數：
  CLOUDFLARE_API_TOKEN   權限要包含 Access: Apps and Policies Edit、Access: Organizations, Identity Providers Edit
  CLOUDFLARE_ACCOUNT_ID
選用：
  SUBDOMAIN     預設 ai
  GATEWAY_PORT  air 上 gateway 的 port，預設 8787
  TUNNEL_NAME   預設 homelab
EOF
}

parse_common_args "$@"
require_cmds jq curl cloudflared
require_env CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
ask_domain
require_stage 02 "請先完成 02-cloudflare-zone.sh --domain ${DOMAIN}"

SUB="${SUBDOMAIN:-ai}"
HOST="${SUB}.${DOMAIN}"
PORT="${GATEWAY_PORT:-8787}"
TUNNEL="${TUNNEL_NAME:-homelab}"
ACC="/accounts/${CLOUDFLARE_ACCOUNT_ID}"

step "驗證 Cloudflare 身分"
verify_cf_identity
zone_status="$(cf GET "/zones?name=${DOMAIN}" | jq -r '.result[0].status // "none"')"
[ "$zone_status" = "active" ] || die "Cloudflare zone 不是 Active（目前：${zone_status}）"
ok "zone 是 Active"

# ---------- 白名單 email ----------
step "誰可以使用 https://${HOST}"
EMAILS_FILE="${STATE_DIR}/access-emails"
emails=""
if [ -f "$EMAILS_FILE" ]; then
  emails="$(cat "$EMAILS_FILE")"
  info "目前的白名單：${emails}"
  confirm "沿用這份名單嗎？" || emails=""
fi
while [ -z "$emails" ]; do
  prompt "請輸入允許登入的 email，多個用逗號分開（記得包含你自己）：" raw
  emails=""
  bad=""
  for e in $(printf '%s' "$raw" | tr ',' ' '); do
    e="$(printf '%s' "$e" | tr '[:upper:]' '[:lower:]')"
    if [[ "$e" =~ ^[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}$ ]]; then emails="${emails:+${emails},}${e}"
    else bad="${bad} ${e}"; fi
  done
  [ -z "$bad" ] || { warn "格式不對：${bad}，請重新輸入"; emails=""; continue; }
  [ -n "$emails" ] || warn "至少要一個 email"
done
info "白名單：${emails}"
confirm "確認只有這些 email 能登入？" || die "已取消。"
[ "$DRY_RUN" = "1" ] || { printf '%s' "$emails" > "$EMAILS_FILE"; chmod 600 "$EMAILS_FILE"; }

# ---------- Tunnel ----------
step "Cloudflare Tunnel"
if [ ! -f "${HOME}/.cloudflared/cert.pem" ]; then
  info "cloudflared 還沒登入。接下來會打開瀏覽器，請選擇 ${DOMAIN} 授權。"
  confirm "現在登入嗎？" || die "已取消。"
  run cloudflared tunnel login
fi
tunnel_id="$(cloudflared tunnel list --output json 2>/dev/null \
  | jq -r --arg n "$TUNNEL" '[.[] | select(.name == $n and (.deleted_at == null or .deleted_at == "0001-01-01T00:00:00Z"))][0].id // empty')"
if [ -z "$tunnel_id" ]; then
  confirm "建立名為 ${TUNNEL} 的 tunnel？" || die "已取消。"
  run cloudflared tunnel create "$TUNNEL"
  tunnel_id="$(cloudflared tunnel list --output json 2>/dev/null \
    | jq -r --arg n "$TUNNEL" '[.[] | select(.name == $n)][0].id // empty')"
  [ -n "$tunnel_id" ] || [ "$DRY_RUN" = "1" ] || die "建立 tunnel 失敗"
fi
ok "tunnel：${TUNNEL}（${tunnel_id:-dry-run}）"

confirm_by_typing_domain "接下來會把 ${HOST} 指向這個 tunnel（新增或覆蓋 ${HOST} 的 DNS 紀錄，不影響 ${DOMAIN} 和 www）。"
run cloudflared tunnel route dns --overwrite-dns "$TUNNEL" "$HOST"

CFG="${HOME}/.cloudflared/config.yml"
new_cfg="tunnel: ${tunnel_id}
credentials-file: ${HOME}/.cloudflared/${tunnel_id}.json
ingress:
  - hostname: ${HOST}
    service: http://localhost:${PORT}
  - service: http_status:404
"
if [ -f "$CFG" ] && [ "$(cat "$CFG")" != "$new_cfg" ]; then
  warn "${CFG} 已經存在，內容不同"
  confirm "備份舊檔並改寫？" || die "已取消。"
  run cp "$CFG" "${CFG}.bak.$(date +%Y%m%d%H%M%S)"
fi
if [ "$DRY_RUN" = "1" ]; then info "[dry-run] 會寫入 ${CFG}："; info "$new_cfg"
else printf '%s' "$new_cfg" > "$CFG"; ok "已寫入 ${CFG}（gateway 要聽 localhost:${PORT}）"; fi

# ---------- Access：登入方式 ----------
step "Cloudflare Access"
idp_id="$(cf GET "${ACC}/access/identity_providers" | jq -r '[.result[] | select(.type == "onetimepin")][0].id // empty')"
if [ -z "$idp_id" ]; then
  idp_id="$(cf POST "${ACC}/access/identity_providers" '{"name":"One-time PIN login","type":"onetimepin","config":{}}' \
    | jq -r '.result.id // empty')"
fi
ok "登入方式：One-time PIN（${idp_id:-dry-run}）"

# ---------- Access：規則 ----------
policy_name="homelab-${SUB}-allow"
include="$(printf '%s' "$emails" | tr ',' '\n' | jq -R '{email:{email:.}}' | jq -sc .)"
policy_body="$(jq -nc --arg n "$policy_name" --argjson inc "$include" \
  '{name:$n, decision:"allow", include:$inc, session_duration:"720h"}')"
policy_id="$(cf GET "${ACC}/access/policies" | jq -r --arg n "$policy_name" '[.result[] | select(.name == $n)][0].id // empty')"
if [ -n "$policy_id" ]; then
  cf PUT "${ACC}/access/policies/${policy_id}" "$policy_body" >/dev/null
  ok "已更新規則 ${policy_name}"
else
  policy_id="$(cf POST "${ACC}/access/policies" "$policy_body" | jq -r '.result.id // empty')"
  ok "已建立規則 ${policy_name}"
fi

# ---------- Access：應用程式 ----------
app_body="$(jq -nc --arg host "$HOST" --arg idp "$idp_id" --arg pid "$policy_id" '{
  name: ("homelab " + $host), domain: $host, type: "self_hosted",
  session_duration: "720h", app_launcher_visible: false,
  allowed_idps: (if $idp == "" then [] else [$idp] end),
  auto_redirect_to_identity: true,
  policies: (if $pid == "" then [] else [{id:$pid, precedence:1}] end)
}')"
app="$(cf GET "${ACC}/access/apps" | jq -c --arg h "$HOST" '[.result[] | select(.domain == $h)][0] // empty')"
if [ -n "$app" ]; then
  app_id="$(printf '%s' "$app" | jq -r '.id')"
  app="$(cf PUT "${ACC}/access/apps/${app_id}" "$app_body" | jq -c '.result')"
  ok "已更新 Access 應用程式"
else
  app="$(cf POST "${ACC}/access/apps" "$app_body" | jq -c '.result')"
  ok "已建立 Access 應用程式"
fi

# gateway 驗證 JWT 需要的兩個值：team domain 和 AUD
team="$(cf GET "${ACC}/access/organizations" | jq -r '.result.auth_domain // empty')"
aud="$(printf '%s' "$app" | jq -r '.aud // empty')"
if [ "$DRY_RUN" != "1" ]; then
  printf 'CF_ACCESS_TEAM_DOMAIN=%s\nCF_ACCESS_AUD=%s\nPUBLIC_HOST=%s\nGATEWAY_PORT=%s\n' "$team" "$aud" "$HOST" "$PORT" \
    > "${STATE_DIR}/gateway.env"
  chmod 600 "${STATE_DIR}/gateway.env"
  ok "gateway 要用的設定已存到 ${STATE_DIR}/gateway.env"
fi

# ---------- 階段 04 驗證 ----------
step "階段 04 驗證"
[ "$DRY_RUN" = "1" ] && { ok "dry-run 結束"; exit 0; }
sleep 5
got="$(dig_public A "$HOST")"
[ -n "$got" ] || die "${HOST} 在公開 DNS 查不到，等幾分鐘再重跑"
ok "${HOST} 已經解析得到（經過 Cloudflare proxy）"

# 沒登入時，Access 應該把人導到登入頁，而不是直接碰到 air
loc="$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 "https://${HOST}/" || true)"
case "$loc" in
  302*cloudflareaccess.com*) ok "沒登入會被導到 Cloudflare Access 登入頁：Access 有在保護 ${HOST}" ;;
  *) die "預期沒登入時會被導到 cloudflareaccess.com，實際是：${loc}。在修好之前不要啟動 tunnel。" ;;
esac
mark_stage_done 04

info ""
info "接下來（手動）："
info "  1. 先在 air 上啟動 gateway（聽 localhost:${PORT}），再跑：cloudflared tunnel run ${TUNNEL}"
info "  2. 用手機打開 https://${HOST}，輸入白名單裡的 email，收驗證碼登入"
info "  3. 確認沒問題後，用 launchd 讓 cloudflared 開機自動啟動"
info "  4. 到 Zero Trust 後台確認：登入方式只有 One-time PIN，沒有預設的 Cloudflare 帳號登入"
