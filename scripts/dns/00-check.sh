#!/usr/bin/env bash
# 00-check.sh：只檢查、不修改。輸入網域後，驗證格式、AWS 帳號、公開 DNS、Cloudflare 狀態。
# 每個步驟開始前都可以先跑這支，確認現況。
set -euo pipefail
# shellcheck source=scripts/dns/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
用法：scripts/dns/00-check.sh [--domain example.com]

只讀取、不修改任何東西：
  1. 驗證網域格式，並請你確認
  2. 確認網域註冊在目前的 AWS 帳號
  3. 顯示公開 DNS 上目前的 nameserver
  4. 有設 CLOUDFLARE_API_TOKEN 的話，顯示 Cloudflare 上的 zone 狀態
EOF
}

parse_common_args "$@"
require_cmds aws jq curl
ask_domain

step "AWS"
verify_domain_in_aws
jq -r '"  自動續約：\(.AutoRenew)\n  轉移鎖：\(.StatusList | map(select(test("TransferProhibited"))) | if length>0 then "鎖定中" else "已解鎖" end)\n  DNSSEC：\(if ((.DnssecKeys // []) | length) > 0 then "已開啟" else "未開啟" end)\n  Nameserver：\([.Nameservers[].Name] | join(" "))"' \
  "${STATE_DIR}/aws-domain-detail.json" >&2

step "公開 DNS"
show_public_ns >/dev/null

step "Cloudflare"
if [ -n "${CLOUDFLARE_API_TOKEN:-}" ]; then
  zone="$(cf GET "/zones?name=${DOMAIN}" | jq -c '.result[0] // empty')"
  if [ -n "$zone" ]; then
    printf '%s' "$zone" | jq -r '"  zone id：\(.id)\n  狀態：\(.status)\n  Cloudflare nameserver：\(.name_servers | join(" "))"' >&2
  else
    info "  Cloudflare 上還沒有 ${DOMAIN} 的 zone"
  fi
else
  info "  沒有設定 CLOUDFLARE_API_TOKEN，略過"
fi

ok "檢查完成，沒有修改任何東西"
