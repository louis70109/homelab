#!/usr/bin/env bash
# 02-cloudflare-zone.sh：在 Cloudflare 建 zone、搬 DNS 紀錄、關 DNSSEC、換 nameserver，等到 zone 變成 Active。
# 可以重複執行：已存在的 zone 和紀錄會跳過，nameserver 已經換好也會跳過。
set -euo pipefail
# shellcheck source=scripts/dns/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
用法：scripts/dns/02-cloudflare-zone.sh [--domain example.com] [--dry-run] [--yes]

需要的環境變數：
  CLOUDFLARE_API_TOKEN   權限：Zone Edit、DNS Edit
  CLOUDFLARE_ACCOUNT_ID
  AWS 憑證（AWS_PROFILE 等）

要先跑過 01-export.sh。
EOF
}

parse_common_args "$@"
require_cmds aws jq curl
require_env CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
ask_domain

require_stage 01 "請先執行 01-export.sh --domain ${DOMAIN}"
RECORDS_FILE="${STATE_DIR}/route53-records.json"
[ -f "$RECORDS_FILE" ] || die "找不到備份 ${RECORDS_FILE}，請先執行 01-export.sh --domain ${DOMAIN}"

step "驗證 AWS 和 Cloudflare 身分"
verify_aws_identity
verify_cf_identity

step "確認網域在這個 AWS 帳號"
verify_domain_in_aws
DETAIL="${STATE_DIR}/aws-domain-detail.json"

# ---------- 1. zone ----------
step "Cloudflare zone"
zone_json="$(cf GET "/zones?name=${DOMAIN}" | jq -c '.result[0] // empty')"
if [ -z "$zone_json" ]; then
  confirm "Cloudflare 上還沒有 ${DOMAIN}，要建立嗎？（Free 方案）" || die "已取消。"
  zone_json="$(cf POST /zones "$(jq -nc --arg n "$DOMAIN" --arg a "$CLOUDFLARE_ACCOUNT_ID" \
    '{name:$n, account:{id:$a}, type:"full"}')" | jq -c '.result')"
fi
ZONE_ID="$(printf '%s' "$zone_json" | jq -r '.id // empty')"
if [ -z "$ZONE_ID" ]; then
  [ "$DRY_RUN" = "1" ] || die "拿不到 zone id"
  ZONE_ID="DRY-RUN-ZONE"
  CF_NS=""
  warn "dry-run：zone 還沒建立，後面的步驟只會顯示計畫"
else
  CF_NS="$(printf '%s' "$zone_json" | jq -r '.name_servers | join(" ")')"
  printf '%s' "$ZONE_ID" > "${STATE_DIR}/cloudflare-zone-id"
  ok "zone：${ZONE_ID}（狀態：$(printf '%s' "$zone_json" | jq -r '.status')）"
  info "Cloudflare 指定的 nameserver：${CF_NS}"
fi

# ---------- 2. 轉換紀錄 ----------
step "整理要搬的 DNS 紀錄"
# Route 53 → Cloudflare：
#   - 略過主網域的 NS、SOA（由 Cloudflare 自己管）
#   - Alias 紀錄沒有對應格式，列給人工處理
#   - 名稱和內容去掉結尾的點，\052 換回 *
#   - 一律 proxied=false、ttl=1（自動），之後要開 proxy 再手動開
jq -c --arg d "${DOMAIN}." '
  def fqdn: sub("\\\\052"; "*") | rtrimstr(".");
  [ .ResourceRecordSets[]
    | select((.Type == "NS" or .Type == "SOA") and .Name == $d | not)
    | select(.AliasTarget == null)
    | . as $rr
    | ($rr.ResourceRecords // [])[]
    | .Value as $v
    | { type: $rr.Type, name: ($rr.Name | fqdn), ttl: 1, proxied: false,
        comment: "migrated from route53" }
      + ( if $rr.Type == "MX" then
            ($v | capture("^(?<p>[0-9]+)\\s+(?<t>.+)$")) as $m
            | { priority: ($m.p | tonumber), content: ($m.t | rtrimstr(".")) }
          elif $rr.Type == "SRV" then
            ($v | capture("^(?<p>[0-9]+)\\s+(?<w>[0-9]+)\\s+(?<port>[0-9]+)\\s+(?<t>.+)$")) as $m
            | { data: { priority: ($m.p|tonumber), weight: ($m.w|tonumber),
                        port: ($m.port|tonumber), target: ($m.t | rtrimstr(".")) } }
          elif $rr.Type == "CAA" then
            ($v | capture("^(?<f>[0-9]+)\\s+(?<tag>\\S+)\\s+\"?(?<val>[^\"]*)\"?$")) as $m
            | { data: { flags: ($m.f|tonumber), tag: $m.tag, value: $m.val } }
          elif ($rr.Type == "CNAME" or $rr.Type == "NS") then
            { content: ($v | rtrimstr(".")) }
          else
            { content: $v }
          end )
    | if (.type == "A" or .type == "AAAA" or .type == "CNAME" or .type == "TXT"
          or .type == "MX" or .type == "SRV" or .type == "CAA" or .type == "NS")
      then . else . + {unsupported: true} end
  ]' "$RECORDS_FILE" > "${STATE_DIR}/planned-records.json"

aliases="$(jq -r --arg d "${DOMAIN}." '.ResourceRecordSets[] | select(.AliasTarget != null)
  | "  \(.Type) \(.Name) → \(.AliasTarget.DNSName)"' "$RECORDS_FILE")"
unsupported="$(jq -r '.[] | select(.unsupported) | "  \(.type) \(.name) \(.content)"' "${STATE_DIR}/planned-records.json")"
jq -c '[.[] | select(.unsupported | not)]' "${STATE_DIR}/planned-records.json" > "${STATE_DIR}/planned.tmp" \
  && mv "${STATE_DIR}/planned.tmp" "${STATE_DIR}/planned-records.json"

# 已經在 Cloudflare 上的紀錄（type + name + content 一樣）就跳過
if [ "$ZONE_ID" != "DRY-RUN-ZONE" ]; then
  cf GET "/zones/${ZONE_ID}/dns_records?per_page=1000" \
    | jq -c '[.result[] | {type, name, content}]' > "${STATE_DIR}/cloudflare-existing.json"
else
  printf '[]' > "${STATE_DIR}/cloudflare-existing.json"
fi
jq -c --slurpfile have "${STATE_DIR}/cloudflare-existing.json" '
  [ .[] | . as $r
    | select(any($have[0][]; .type == $r.type and .name == $r.name
                             and (.content // "") == (($r.content // ($r.data.target // "")) | tostring)) | not) ]
' "${STATE_DIR}/planned-records.json" > "${STATE_DIR}/to-create.json"

info ""
info "要在 Cloudflare 新增的紀錄（proxy 全部關閉）："
jq -r '.[] | "  \(.type)\t\(.name)\t\((.priority // "") | tostring | if . == "" then "" else . + " " end)\(.content // (.data | tostring))"' \
  "${STATE_DIR}/to-create.json" | column -t -s $'\t' >&2 || true
info "  共 $(jq 'length' "${STATE_DIR}/to-create.json") 筆，已存在而略過 $(( $(jq 'length' "${STATE_DIR}/planned-records.json") - $(jq 'length' "${STATE_DIR}/to-create.json") )) 筆"
if [ -n "$aliases" ]; then warn "以下 Alias 紀錄沒辦法自動搬，請到 Cloudflare 手動建立（通常改成 CNAME）："; info "$aliases"; fi
if [ -n "$unsupported" ]; then warn "以下類型沒有自動搬，請手動處理："; info "$unsupported"; fi
if jq -e 'any(.[]; .type == "MX")' "${STATE_DIR}/planned-records.json" >/dev/null; then
  warn "這個網域有 MX 紀錄（email）。請逐筆對照上面的清單和 Route 53，確認沒有漏掉。"
fi

# ---------- 3. 寫入紀錄 ----------
if [ "$(jq 'length' "${STATE_DIR}/to-create.json")" -gt 0 ]; then
  confirm_by_typing_domain "接下來會在 Cloudflare 新增上面的紀錄。這一步還不會影響網站，因為 nameserver 還沒換。"
  jq -c '.[] | del(.unsupported)' "${STATE_DIR}/to-create.json" | while IFS= read -r rec; do
    cf POST "/zones/${ZONE_ID}/dns_records" "$rec" >/dev/null
    ok "已新增 $(printf '%s' "$rec" | jq -r '"\(.type) \(.name)"')"
  done
else
  ok "Cloudflare 上的紀錄已經齊全"
fi

# ---------- 4. DNSSEC ----------
step "DNSSEC"
ds_ids="$(jq -r '(.DnssecKeys // [])[] | .Id' "$DETAIL")"
if [ -n "$ds_ids" ]; then
  confirm_by_typing_domain "網域有開 DNSSEC。換 nameserver 前一定要先移除上層的 DS 紀錄，不然網域會解析不了。"
  for id in $ds_ids; do
    run aws route53domains disassociate-delegation-signer-from-domain \
      --domain-name "$DOMAIN" --id "$id" --region "$AWS_DOMAINS_REGION"
  done
  zid="$(cat "${STATE_DIR}/route53-zone-id" 2>/dev/null || true)"
  if [ -n "$zid" ] && aws route53 get-dnssec --hosted-zone-id "$zid" --output json 2>/dev/null \
       | jq -e '.Status.ServeSignature == "SIGNING"' >/dev/null; then
    run aws route53 disable-hosted-zone-dnssec --hosted-zone-id "$zid"
  fi
  warn "已要求移除 DS 紀錄。請等 24 到 48 小時，讓舊的 DS 紀錄從各地快取過期，再重新執行這支腳本換 nameserver。"
  exit 0
fi
ok "DNSSEC 沒有開，可以直接換 nameserver"

# ---------- 5. 換 nameserver ----------
step "Nameserver"
[ -n "$CF_NS" ] || { warn "dry-run：還沒有 Cloudflare nameserver，略過"; exit 0; }
current_ns="$(jq -r '[.Nameservers[].Name | ascii_downcase | rtrimstr(".")] | sort | join(" ")' "$DETAIL")"
wanted_ns="$(printf '%s\n' $CF_NS | sort | tr '\n' ' ' | sed 's/ $//')"
info "  目前：${current_ns}"
info "  要改成：${wanted_ns}"
if [ "$current_ns" = "$wanted_ns" ]; then
  ok "nameserver 已經是 Cloudflare 的"
else
  confirm_by_typing_domain "接下來會把 ${DOMAIN} 的 nameserver 換成 Cloudflare 的。生效後，DNS 就改由 Cloudflare 回應。要反悔，把 nameserver 改回上面「目前」那幾個就好。"
  ns_args=""
  for n in $CF_NS; do ns_args="${ns_args} Name=${n}"; done
  # shellcheck disable=SC2086  # 刻意拆成多個參數
  run aws route53domains update-domain-nameservers --domain-name "$DOMAIN" \
    --nameservers $ns_args --region "$AWS_DOMAINS_REGION"
  ok "已送出 nameserver 變更"
fi

# ---------- 6. 等 zone 變成 Active ----------
step "等待 Cloudflare zone 變成 Active"
[ "$DRY_RUN" = "1" ] && { ok "dry-run 結束"; exit 0; }
cf PUT "/zones/${ZONE_ID}/activation_check" >/dev/null 2>&1 || true
deadline=$(( $(date +%s) + ${WAIT_MINUTES:-60} * 60 ))
while :; do
  status="$(cf GET "/zones/${ZONE_ID}" | jq -r '.result.status')"
  if [ "$status" = "active" ]; then
    ok "zone 已經是 Active"
    break
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    warn "等了 ${WAIT_MINUTES:-60} 分鐘還是 ${status}。nameserver 生效最久可能要 24 小時，晚點再執行這支腳本就會接著檢查。"
    exit 0
  fi
  info "  目前狀態：${status}，1 分鐘後再查（Ctrl-C 可以中斷，之後重跑會接著做）"
  sleep 60
done

# ---------- 7. 階段 02 驗證 ----------
step "階段 02 驗證：用公開 DNS 檢查"
fail=0
pub_ns="$(dig_public NS "$DOMAIN")"
if [ "$pub_ns" = "$wanted_ns" ]; then ok "公開 NS 已經是 Cloudflare：${pub_ns}"
else warn "公開 NS 還是：${pub_ns:-（查不到）}，預期：${wanted_ns}"; fail=1; fi

for name in "$DOMAIN" "www.${DOMAIN}"; do
  want_a="$(jq -r --arg n "${name}." '[.ResourceRecordSets[] | select(.Name == $n and .Type == "A")
    | .ResourceRecords[]?.Value] | sort | join(" ")' "$RECORDS_FILE")"
  [ -n "$want_a" ] || continue
  got_a="$(dig_public A "$name")"
  if [ "$got_a" = "$want_a" ]; then ok "${name} 的 A 紀錄和 Route 53 一致"
  else warn "${name} 的 A 紀錄：${got_a:-（查不到）}，Route 53 是：${want_a}"; fail=1; fi
done

want_mx="$(jq -r --arg n "${DOMAIN}." '[.ResourceRecordSets[] | select(.Name == $n and .Type == "MX")
  | .ResourceRecords[]?.Value | ascii_downcase | rtrimstr(".")] | sort | join(" ")' "$RECORDS_FILE")"
if [ -n "$want_mx" ]; then
  got_mx="$(dig_public MX "$DOMAIN")"
  if [ "$got_mx" = "$want_mx" ]; then ok "MX 紀錄和 Route 53 一致（email 不受影響）"
  else warn "MX：${got_mx:-（查不到）}，Route 53 是：${want_mx}"; fail=1; fi
fi

code="$(http_status "https://${DOMAIN}")"
case "$code" in
  2??|3??) ok "https://${DOMAIN} 回應 ${code}" ;;
  *) warn "https://${DOMAIN} 回應 ${code}（GitHub Pages 的 HTTPS 憑證有時要幾分鐘才會好）"; fail=1 ;;
esac

if [ -n "$want_mx" ]; then
  confirm "請寄一封信到 @${DOMAIN} 的信箱。收得到嗎？" || fail=1
fi

if [ "$fail" -ne 0 ]; then
  warn "有項目沒通過。DNS 可能還在生效，晚點重新執行這支腳本會只做驗證。要反悔就把 nameserver 改回：${current_ns}"
  exit 1
fi
mark_stage_done 02
ok "下一步：scripts/dns/03-transfer.sh --domain ${DOMAIN}"
