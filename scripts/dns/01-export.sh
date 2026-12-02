#!/usr/bin/env bash
# 01-export.sh：備份 Route 53 的 DNS 紀錄和網域狀態。只讀取、不修改。
set -euo pipefail
# shellcheck source=scripts/dns/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
用法：scripts/dns/01-export.sh [--domain example.com]

備份到 scripts/dns/.state/<網域>/（已加入 .gitignore）：
  aws-domain-detail.json    網域註冊資訊
  route53-records.json      hosted zone 的所有 DNS 紀錄
EOF
}

parse_common_args "$@"
require_cmds aws jq
ask_domain

step "驗證 AWS 身分"
verify_aws_identity

step "確認網域在這個 AWS 帳號"
verify_domain_in_aws

step "找 hosted zone"
zones="$(aws route53 list-hosted-zones-by-name --dns-name "${DOMAIN}." --output json)"
zone_id="$(printf '%s' "$zones" | jq -r --arg n "${DOMAIN}." \
  '[.HostedZones[] | select(.Name == $n and (.Config.PrivateZone | not))] | .[0].Id // empty' | sed 's#/hostedzone/##')"
[ -n "$zone_id" ] || die "找不到 ${DOMAIN} 的公開 hosted zone"
ok "hosted zone：${zone_id}"
printf '%s' "$zone_id" > "${STATE_DIR}/route53-zone-id"

step "匯出 DNS 紀錄"
aws route53 list-resource-record-sets --hosted-zone-id "$zone_id" --output json \
  > "${STATE_DIR}/route53-records.json"
chmod 600 "${STATE_DIR}"/*.json
ok "已存到 ${STATE_DIR}/route53-records.json"

step "摘要"
jq -r '.ResourceRecordSets
  | group_by(.Type)
  | map("  \(.[0].Type)：\(length) 筆")
  | .[]' "${STATE_DIR}/route53-records.json" >&2

if jq -e '.ResourceRecordSets | any(.Type == "MX")' "${STATE_DIR}/route53-records.json" >/dev/null; then
  warn "有 MX 紀錄：這個網域有在收 email，搬遷時要特別確認"
fi
if jq -e '.ResourceRecordSets | any(.AliasTarget != null)' "${STATE_DIR}/route53-records.json" >/dev/null; then
  warn "有 Route 53 Alias 紀錄，Cloudflare 沒有對應格式，02 腳本會列出來請你手動處理"
fi
if jq -e '(.DnssecKeys // []) | length > 0' "${STATE_DIR}/aws-domain-detail.json" >/dev/null; then
  warn "DNSSEC 已開啟，02 腳本換 nameserver 前會先關掉"
fi
step "階段 01 驗證"
count="$(jq '.ResourceRecordSets | length' "${STATE_DIR}/route53-records.json")"
[ "$count" -gt 0 ] || die "備份裡沒有任何紀錄，請檢查 hosted zone"
jq -e '.ResourceRecordSets | any(.Type == "SOA")' "${STATE_DIR}/route53-records.json" >/dev/null \
  || die "備份裡沒有 SOA 紀錄，匯出可能不完整"
ok "備份 ${count} 筆紀錄，格式正確"
mark_stage_done 01
ok "下一步：scripts/dns/02-cloudflare-zone.sh --domain ${DOMAIN}"
