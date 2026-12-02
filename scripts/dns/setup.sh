#!/usr/bin/env bash
# setup.sh：網域搬遷與朋友入口的初始化精靈。
# 依序帶你完成：環境檢查 → 01 備份 → 02 DNS 搬到 Cloudflare → 04 Tunnel + Access → 03 註冊商轉移。
# 每個階段通過驗證才會往下走；中斷後重新執行，會從還沒通過的階段接著做。
#
# 只在你自己的電腦上執行（AGENTS.md 第 7 條：agent 不能碰網域和雲端帳號）。
set -euo pipefail
# shellcheck source=scripts/dns/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
用法：scripts/dns/setup.sh [--domain example.com] [--dry-run]

流程（每個階段都要通過驗證才會往下）：
  0. 環境檢查：工具、AWS 登入、Cloudflare token 和帳號
  1. 01-export.sh         備份 Route 53
  2. 02-cloudflare-zone.sh DNS 搬到 Cloudflare（換 nameserver）
  3. 04-tunnel-access.sh   ai.<網域> + Cloudflare Access（只要 2 完成就能做）
  4. 03-transfer.sh        註冊商轉到 Cloudflare（要等 1 到 10 天，放最後）

中斷或等待中都可以直接關掉，之後重跑 setup.sh 會接著做。
EOF
}

parse_common_args "$@"
pass_args=""
[ "$DRY_RUN" = "1" ] && pass_args="--dry-run"

cat >&2 <<'EOF'

  homelab 網域初始化
  ─────────────────────────────────────────────
  這支精靈會修改你的 AWS 和 Cloudflare 設定。
  每個會改東西的步驟，都會要你把網域完整打一次才執行。
  第一次建議先用 --dry-run 跑一遍看看。

EOF

# ---------- 0. 環境檢查 ----------
step "0-1 必要工具"
missing=""
for c in aws jq curl dig cloudflared base64 column; do
  command -v "$c" >/dev/null 2>&1 || missing="${missing} ${c}"
done
if [ -n "$missing" ]; then
  warn "缺少：${missing}"
  brew_pkgs=""
  case "$missing" in *aws*) brew_pkgs="${brew_pkgs} awscli" ;; esac
  case "$missing" in *jq*) brew_pkgs="${brew_pkgs} jq" ;; esac
  case "$missing" in *cloudflared*) brew_pkgs="${brew_pkgs} cloudflared" ;; esac
  if [ -n "$brew_pkgs" ] && command -v brew >/dev/null 2>&1; then
    confirm "用 Homebrew 安裝${brew_pkgs}？" && run brew install $brew_pkgs
  fi
  for c in aws jq curl dig cloudflared base64 column; do
    command -v "$c" >/dev/null 2>&1 || [ "$DRY_RUN" = "1" ] || die "還是缺少 ${c}，請手動安裝後重跑"
  done
fi
ok "工具都齊了"

step "0-2 網域"
ask_domain
export DOMAIN DOMAIN_CONFIRMED="$DOMAIN"
CONFIG="${STATE_DIR}/config"

step "0-3 AWS 登入"
if ! aws sts get-caller-identity >/dev/null 2>&1; then
  warn "AWS 還沒登入或憑證過期"
  info "  用 SSO：aws sso login --profile <profile>，再 export AWS_PROFILE=<profile>"
  info "  用 access key：aws configure（有設 MFA 的話要先取得 session token）"
  die "登入 AWS 後重新執行 setup.sh"
fi
verify_aws_identity
export AWS_ACCOUNT_CONFIRMED

step "0-4 Cloudflare API token"
KEYCHAIN_SERVICE="homelab-cloudflare-api-token"
if [ -z "${CLOUDFLARE_API_TOKEN:-}" ] && command -v security >/dev/null 2>&1; then
  CLOUDFLARE_API_TOKEN="$(security find-generic-password -s "$KEYCHAIN_SERVICE" -w 2>/dev/null || true)"
  [ -n "$CLOUDFLARE_API_TOKEN" ] && info "從 macOS 鑰匙圈讀到 token"
fi
if [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
  cat >&2 <<'EOF'
  到 Cloudflare 後台 → My Profile → API Tokens → Create Token → Custom token，權限勾：
    Account：Account Settings Read、Cloudflare Tunnel Edit、Access: Apps and Policies Edit、
             Access: Organizations, Identity Providers, and Groups Edit、Registrar: Domains Edit
    Zone：   Zone Edit、DNS Edit、Zone Settings Read
  Zone Resources 選 All zones（新的 zone 還沒建立，沒辦法只選一個）。
EOF
  if [ -r /dev/tty ]; then
    printf '  貼上 token（輸入時不會顯示）：' > /dev/tty
    IFS= read -rs CLOUDFLARE_API_TOKEN < /dev/tty; printf '\n' > /dev/tty
  fi
  [ -n "$CLOUDFLARE_API_TOKEN" ] || die "沒有 token"
  if command -v security >/dev/null 2>&1 && confirm "存到 macOS 鑰匙圈，下次不用再貼？"; then
    info "  接下來 macOS 會再請你貼一次 token 存進鑰匙圈"
    security add-generic-password -U -a "${USER}" -s "$KEYCHAIN_SERVICE" -w || warn "存鑰匙圈失敗，下次要重新貼"
  fi
fi
export CLOUDFLARE_API_TOKEN

if [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ] && [ -f "$CONFIG" ]; then
  CLOUDFLARE_ACCOUNT_ID="$(sed -n 's/^CLOUDFLARE_ACCOUNT_ID=//p' "$CONFIG")"
fi
if [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ]; then
  accts="$(curl -sS "${CF_API}/accounts" -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}")"
  n="$(printf '%s' "$accts" | jq '.result | length')"
  if [ "$n" = "1" ]; then
    CLOUDFLARE_ACCOUNT_ID="$(printf '%s' "$accts" | jq -r '.result[0].id')"
  else
    printf '%s' "$accts" | jq -r '.result[] | "  \(.id)  \(.name)"' >&2
    prompt "請輸入要用的 Cloudflare account ID：" CLOUDFLARE_ACCOUNT_ID
  fi
fi
export CLOUDFLARE_ACCOUNT_ID
verify_cf_identity
export CF_ACCOUNT_CONFIRMED="$CLOUDFLARE_ACCOUNT_ID"
[ "$DRY_RUN" = "1" ] || { printf 'CLOUDFLARE_ACCOUNT_ID=%s\n' "$CLOUDFLARE_ACCOUNT_ID" > "$CONFIG"; chmod 600 "$CONFIG"; }

confirm "Cloudflare 帳號有開啟兩步驟驗證（2FA）嗎？" || warn "強烈建議先到 Cloudflare 後台開啟 2FA"
confirm "Cloudflare 帳號已經綁好付款方式了嗎？（階段 03 轉移時會扣款）" || warn "階段 03 之前記得綁好"

# ---------- 各階段 ----------
DIR="$(dirname "$0")"
run_stage() {  # run_stage 編號 腳本 說明
  local n="$1" script="$2" desc="$3"
  step "階段 ${n}：${desc}"
  if [ -f "${STATE_DIR}/stage-${n}.done" ]; then
    ok "已在 $(cat "${STATE_DIR}/stage-${n}.done") 通過驗證，略過"
    return 0
  fi
  # shellcheck disable=SC2086
  if ! bash "${DIR}/${script}" --domain "$DOMAIN" $pass_args; then
    warn "階段 ${n} 沒有完成。看完上面的訊息處理後，重新執行 setup.sh 會從這裡接著做。"
    exit 1
  fi
  if [ "$DRY_RUN" != "1" ] && [ ! -f "${STATE_DIR}/stage-${n}.done" ]; then
    info "階段 ${n} 還在等待外部作業（例如 DNS 生效或註冊商轉移）。之後重新執行 setup.sh 會接著檢查。"
    exit 0
  fi
}

run_stage 01 01-export.sh "備份 Route 53"
run_stage 02 02-cloudflare-zone.sh "DNS 搬到 Cloudflare"
run_stage 04 04-tunnel-access.sh "ai.${DOMAIN} 和 Cloudflare Access"

if [ ! -f "${STATE_DIR}/stage-03.done" ]; then
  info ""
  info "接下來是註冊商轉移（AWS → Cloudflare），要 1 到 10 天，期間網站不受影響。"
  if ! confirm "現在開始轉移嗎？（選 N 也可以，之後再跑 setup.sh）"; then
    ok "先到這裡。DNS 和朋友入口都已經就緒。"
    exit 0
  fi
fi
run_stage 03 03-transfer.sh "註冊商轉移到 Cloudflare"

step "全部完成"
for n in 01 02 04 03; do
  info "  階段 ${n}：$(cat "${STATE_DIR}/stage-${n}.done" 2>/dev/null || echo '—')"
done
ok "網域、DNS、朋友入口都已就緒"
