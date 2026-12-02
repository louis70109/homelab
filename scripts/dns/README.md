# scripts/dns

把網域的 DNS 和註冊商從 AWS Route 53 搬到 Cloudflare，並建立給朋友用的 `ai.<網域>` 入口。設計和理由請看 [ADR-0002](../../docs/adr/0002-friend-pwa-and-cloudflare-dns.md)。

> 只在你自己的電腦上執行。agent 不能執行這些腳本（[AGENTS.md](../../AGENTS.md) 第 7 條）。

## 開始

```sh
# 第一次：先預演，不會改任何東西
scripts/dns/setup.sh --dry-run

# 正式執行
scripts/dns/setup.sh
```

`setup.sh` 會帶你完成全部流程。中斷或在等待 DNS 生效、註冊商轉移時，直接關掉也沒關係，之後重跑會從還沒完成的階段接著做。

只想看現況、不改東西：

```sh
scripts/dns/00-check.sh
```

## 事前準備

- macOS，有 Homebrew（缺的工具 `setup.sh` 會幫你裝）
- AWS CLI 已登入註冊網域的帳號（SSO：`aws sso login`）
- Cloudflare 帳號：已開 2FA、已綁付款方式
- Cloudflare API token：權限清單 `setup.sh` 會列出來，可以存進 macOS 鑰匙圈

## 階段

| 階段 | 腳本 | 會不會改東西 |
| --- | --- | --- |
| 01 | `01-export.sh` | 不會，只備份 |
| 02 | `02-cloudflare-zone.sh` | 會：新增 Cloudflare DNS 紀錄、關 DNSSEC、換 nameserver |
| 04 | `04-tunnel-access.sh` | 會：建 Tunnel、`ai` 子網域、Access 規則 |
| 03 | `03-transfer.sh` | 會：解除轉移鎖、發起轉移（會扣一年續約費） |

每個會改東西的步驟，都要把網域完整打一次才會執行。

## 本機檔案

`scripts/dns/.state/<網域>/`（不會 commit）：

| 檔案 | 內容 |
| --- | --- |
| `route53-records.json` | Route 53 的完整備份，要反悔時用得到 |
| `aws-domain-detail.json` | 網域註冊資訊 |
| `stage-NN.done` | 每個階段通過驗證的時間 |
| `gateway.env` | gateway 驗證 Cloudflare Access JWT 要用的設定 |
| `config` | Cloudflare account ID |

## 反悔

- **02 之後想退回**：到 Route 53 → Registered domains，把 nameserver 改回 `aws-domain-detail.json` 裡原本的值
- **03 發起後想取消**：到 Cloudflare 後台的 Transfer Domains 取消。注意：只是不理 AWS 的確認信沒用，約 5 天後會自動完成
