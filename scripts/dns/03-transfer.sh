#!/usr/bin/env bash
# 03-transfer.sh：把網域的註冊商從 AWS Route 53 轉移到 Cloudflare Registrar。
# 可以重複執行：轉移進行中時，重跑只會查詢進度；完成後會做最後驗證。
set -euo pipefail
# shellcheck source=scripts/dns/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
用法：scripts/dns/03-transfer.sh [--domain example.com] [--dry-run]

需要的環境變數：
  CLOUDFLARE_API_TOKEN   權限要包含 Registrar Edit
  CLOUDFLARE_ACCOUNT_ID
  AWS 憑證

前提：
  - 02-cloudflare-zone.sh 已通過驗證（zone 是 Active）
  - Cloudflare 帳號已綁好付款方式（轉移成功時會扣一年續約費）
  - 網域註冊或上次轉移已滿 60 天
EOF
}

parse_common_args "$@"
require_cmds aws jq curl base64
require_env CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
ask_domain
require_stage 02 "請先完成 02-cloudflare-zone.sh --domain ${DOMAIN}"

step "驗證 AWS 和 Cloudflare 身分"
verify_aws_identity
verify_cf_identity

REG="/accounts/${CLOUDFLARE_ACCOUNT_ID}/registrar"

# 已經在轉移中或已完成：只查進度
transfer_status() {
  cf GET "${REG}/registrations/${DOMAIN}/transfer-in-status" 2>/dev/null | jq -c '.result // empty' || true
}

step "前置檢查"
zone_status="$(cf GET "/zones?name=${DOMAIN}" | jq -r '.result[0].status // "none"')"
[ "$zone_status" = "active" ] || die "Cloudflare zone 不是 Active（目前：${zone_status}）。請先完成 02。"
ok "Cloudflare zone 是 Active"

zone_dnssec="$(cf GET "/zones/$(cf_zone_id)/dnssec" | jq -r '.result.status // "disabled"')"
[ "$zone_dnssec" = "disabled" ] || die "Cloudflare zone 的 DNSSEC 是 ${zone_dnssec}。轉移前必須關閉，轉移完成後再打開。"
ok "Cloudflare zone 的 DNSSEC 已關閉"

existing="$(transfer_status)"
if [ -n "$existing" ]; then
  info "已經有轉移紀錄："
  printf '%s' "$existing" | jq . >&2
fi

verify_domain_in_aws
DETAIL="${STATE_DIR}/aws-domain-detail.json"

expiry="$(jq -r '.ExpirationDate // empty' "$DETAIL")"
if [ -n "$expiry" ]; then
  exp_epoch="$(date -j -f '%Y-%m-%dT%H:%M:%S' "${expiry:0:19}" +%s 2>/dev/null \
    || date -d "$expiry" +%s 2>/dev/null || echo 0)"
  days_left=$(( (exp_epoch - $(date +%s)) / 86400 ))
  if [ "$exp_epoch" -gt 0 ] && [ "$days_left" -lt 15 ]; then
    die "網域 ${days_left} 天後到期。請先在 AWS 續約，確認續約完成後再轉移。"
  fi
  ok "網域還有 ${days_left} 天到期"
fi

reg_email="$(jq -r '.RegistrantContact.Email // empty' "$DETAIL")"
info "註冊聯絡人 email：${reg_email:-（查不到）}"
info "轉移期間，AWS 會寄確認信到這個信箱；Cloudflare 也可能寄信要求驗證聯絡人。"
confirm "你現在收得到這個信箱的信嗎？" || die "請先在 AWS 更新註冊聯絡人的 email，等它生效後再轉移。"

# ---------- 解鎖 + 授權碼 ----------
step "AWS：解除轉移鎖、取得授權碼"
if jq -e '.StatusList | any(test("TransferProhibited"))' "$DETAIL" >/dev/null; then
  confirm_by_typing_domain "接下來會解除 ${DOMAIN} 的轉移鎖（transfer lock）。解鎖期間網域可以被轉出，請盡快完成轉移。"
  run aws route53domains disable-domain-transfer-lock --domain-name "$DOMAIN" --region "$AWS_DOMAINS_REGION" >/dev/null
  ok "已送出解鎖"
else
  ok "轉移鎖已經是解除狀態"
fi

if [ "$DRY_RUN" = "1" ]; then
  AUTH_CODE="DRY-RUN"
else
  AUTH_CODE="$(aws route53domains retrieve-domain-auth-code --domain-name "$DOMAIN" \
    --region "$AWS_DOMAINS_REGION" --query AuthCode --output text)"
fi
[ -n "$AUTH_CODE" ] || die "拿不到授權碼"
# Cloudflare API 要求授權碼用 base64 編碼（RFC 4648）。授權碼不寫到檔案、不印出來。
AUTH_B64="$(printf '%s' "$AUTH_CODE" | base64 | tr -d '\n')"
unset AUTH_CODE
ok "已取得授權碼（不會顯示也不會存檔）"

# ---------- 轉移資格檢查 ----------
step "Cloudflare：檢查能不能轉移"
check="$(cf POST "${REG}/domain-transfer-check" \
  "$(jq -nc --arg d "$DOMAIN" --arg c "$AUTH_B64" '{domains:[{domain_name:$d, auth_code:$c}]}')")"
if [ "$DRY_RUN" != "1" ]; then
  transferable="$(printf '%s' "$check" | jq -r '[.. | objects | select(has("transferable")) | .transferable][0] // false')"
  reasons="$(printf '%s' "$check" | jq -r '[.. | objects | select(has("code")) | .code] | unique | join(", ")')"
  if [ "$transferable" != "true" ]; then
    case "$reasons" in
      *domain_on_cloudflare*) ok "網域已經在 Cloudflare Registrar，跳到最後驗證" ;;
      *) die "Cloudflare 判斷目前不能轉移：${reasons:-未知原因}。常見原因：domain_locked（解鎖還沒生效，等幾分鐘再跑）、domain_outside_transfer_window（未滿 60 天）、extension_not_supported（後綴不支援）。" ;;
    esac
  else
    ok "可以轉移"
    if printf '%s' "$check" | jq -e '.. | objects | select(has("price") or has("transfer_price"))' >/dev/null 2>&1; then
      info "費用資訊："; printf '%s' "$check" | jq -c '.. | objects | select(has("price") or has("transfer_price"))' >&2 || true
    fi

    # ---------- 發起轉移 ----------
    step "Cloudflare：發起轉移"
    confirm_by_typing_domain "接下來會發起轉移，成功時 Cloudflare 會從預設付款方式扣一年續約費，並把效期延長一年。"
    cf POST "${REG}/registrations/${DOMAIN}/transfer-in" \
      "$(jq -nc --arg c "$AUTH_B64" '{auth_code:$c, auto_renew:true}')" >/dev/null
    ok "已發起轉移"
  fi
fi
unset AUTH_B64

# ---------- 追蹤進度 ----------
step "轉移進度"
[ "$DRY_RUN" = "1" ] && { ok "dry-run 結束"; exit 0; }
info "請到 ${reg_email:-註冊聯絡人信箱} 收 AWS 的確認信並點「同意轉出」，可以加快速度；沒點的話，大約 5 天後會自動完成。"
info "Cloudflare 若寄來聯絡人驗證信，也要點開確認。"
status="$(transfer_status)"
[ -n "$status" ] && printf '%s' "$status" | jq . >&2

# 完成的判斷：transfer-check 回報 domain_on_cloudflare
done_check="$(cf POST "${REG}/domain-transfer-check" "$(jq -nc --arg d "$DOMAIN" '{domains:[{domain_name:$d}]}')" \
  | jq -r '[.. | objects | select(has("code")) | .code] | join(",")')"
case "$done_check" in
  *domain_on_cloudflare*) : ;;
  *) warn "轉移還在進行中（通常要 1 到 10 天）。之後重新執行這支腳本，就會從這裡接著檢查。"; exit 0 ;;
esac

# ---------- 階段 03 驗證 ----------
step "階段 03 驗證"
ok "Cloudflare 已經是 ${DOMAIN} 的註冊商"
pub_ns="$(dig_public NS "$DOMAIN")"
cf_ns="$(cf GET "/zones/$(cf_zone_id)" | jq -r '.result.name_servers | sort | join(" ")')"
[ "$pub_ns" = "$cf_ns" ] || die "轉移後的公開 NS（${pub_ns}）和 Cloudflare 的（${cf_ns}）不一致，請到 Cloudflare 後台檢查"
ok "公開 NS 仍然是 Cloudflare"
code="$(http_status "https://${DOMAIN}")"
case "$code" in 2??|3??) ok "https://${DOMAIN} 回應 ${code}" ;; *) die "https://${DOMAIN} 回應 ${code}" ;; esac
mark_stage_done 03

info ""
info "收尾（手動）："
info "  1. Cloudflare 後台 → 這個網域 → DNS → Settings：重新打開 DNSSEC"
info "  2. 確認 Cloudflare Registrar 的自動續約是開的"
info "  3. 觀察幾天沒問題後，刪除 Route 53 的 hosted zone（$(cat "${STATE_DIR}/route53-zone-id" 2>/dev/null || echo '見 01 的備份')），省下每月 0.5 美元"
info "  4. AWS 不會再收這個網域的續約費"
