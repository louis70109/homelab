# ADR-0002：用 PWA 開放給朋友，並把網域 DNS 和註冊商搬到 Cloudflare

- **狀態**：提議中（Proposed）
- **日期**：2026-12-01
- **決策者**：@louis70109
- **延伸自**：[ADR-0001](0001-single-air-ai-agent-homelab.md)（不取代）

## 背景

ADR-0001 的 home lab 只有我一個人用。現在想讓一位朋友也能用，他的條件和需求是：

- 一般 AI 使用者，不寫程式，**只有一台手機**
- 不想裝新 app，也不想學 git、終端機、Tailscale
- 由我架設和維護，他只負責下指令、拿結果

我的網域目前的狀況：

- 在 **AWS Route 53** 註冊，DNS 也放在 Route 53 的 hosted zone
- 網站放在 **GitHub Pages**
- 擔心搬遷時網站斷線，或網域弄丟

## 決策

### 1. 朋友的入口：PWA + Cloudflare Tunnel + Cloudflare Access

| 元件 | 做法 |
| --- | --- |
| 前端 | PWA，網址 `ai.<DOMAIN>`。以手機為主，加到主畫面就能像 app 一樣用 |
| 登入 | Cloudflare Access，登入方式用 **One-time PIN**（輸入 email 後收驗證碼）。只允許白名單裡的 email，登入狀態維持 30 天 |
| 連線 | air 上跑 `cloudflared` Tunnel，由 air 主動往外連，不開任何 port |
| 後端 | air 上新增 `gateway`（Node）。Discord bot 和 PWA 共用同一套邏輯 |
| 即時進度 | 從 `rex events` 讀取，整理成一般人看得懂的文字，用 SSE 推給 PWA。不直接顯示終端機畫面 |
| 推播 | Web Push。iOS 要 16.4 以上，而且要先加到主畫面 |
| 成果交付 | 網頁類 → 24 小時有效的預覽連結；文件 → PDF 或圖片；不給 git 或 zip |

**gateway 的規則**

- 身分：讀取 Cloudflare Access 傳來的 email（`Cf-Access-Authenticated-User-Email`），並驗證 `Cf-Access-Jwt-Assertion` 這個 JWT，不能只看 header
- 角色：我是 `admin`，朋友是 `user`。`user` 只看得到、停得掉自己的任務
- 額度：每位朋友每天最多 5 個任務，每個任務最多 30 分鐘，只能用便宜的模型
- 排隊：整台 air 同時最多跑 2 個任務，其他的排隊等待
- 隔離：朋友的任務放在 `~/work/friends/<user>/t-<epoch>/`。sandbox 的網路白名單更嚴格，而且不給 GitHub 權限
- TTL：沿用 ADR-0001 的 24 小時清理

Tailscale 和 Rex 保留給我自己用，朋友不會經過這兩條路。

### 2. 網域：DNS 和註冊商都搬到 Cloudflare

分兩個階段，可以在同一天開始做：

1. **DNS 搬到 Cloudflare**：在 Route 53 把 nameserver 改成 Cloudflare 的，網域暫時還在 AWS 註冊
2. **註冊商轉移到 Cloudflare Registrar**：等 Cloudflare 上的 zone 變成 Active，再發起轉移。轉移需要 1 到 10 天，會用成本價續約一年

整個過程不會註銷網域，網站也不會斷線：從第 1 階段生效開始，DNS 就一直由 Cloudflare 回應。

## 架構

![系統架構](assets/0002-architecture.svg)

- 朋友只走一條路：手機 PWA → Cloudflare（驗證 email）→ Tunnel → air 上的 gateway
- gateway 透過 Rex 開任務。我的任務和朋友的任務分開放
- 網域的 DNS 由 Cloudflare 管：`@` 和 `www` 繼續指向 GitHub Pages，`ai` 指向 Tunnel

## DNS 紀錄

| 類型 | 名稱 | 內容 | Proxy | 備註 |
| --- | --- | --- | --- | --- |
| A | `@` | `185.199.108.153` | 關閉 | GitHub Pages |
| A | `@` | `185.199.109.153` | 關閉 | GitHub Pages |
| A | `@` | `185.199.110.153` | 關閉 | GitHub Pages |
| A | `@` | `185.199.111.153` | 關閉 | GitHub Pages |
| AAAA | `@` | `2606:50c0:8000::153` | 關閉 | GitHub Pages |
| AAAA | `@` | `2606:50c0:8001::153` | 關閉 | GitHub Pages |
| AAAA | `@` | `2606:50c0:8002::153` | 關閉 | GitHub Pages |
| AAAA | `@` | `2606:50c0:8003::153` | 關閉 | GitHub Pages |
| CNAME | `www` | `louis70109.github.io` | 關閉 | GitHub Pages |
| TXT | `_github-pages-challenge-louis70109` | 待確認：從 Route 53 搬過來 | — | GitHub 的網域驗證，有設過才有 |
| MX / TXT | 待確認 | 從 Route 53 原樣搬過來 | — | 網域有收 email 才有 |
| CNAME | `ai` | `<tunnel-id>.cfargotunnel.com` | **開啟** | 由 `cloudflared tunnel route dns` 自動建立 |

GitHub Pages 的紀錄一定要關掉 proxy（灰色雲朵）。開著的話，GitHub 簽不了 HTTPS 憑證。

> 待確認：`<DOMAIN>` 的實際名稱，以及 Route 53 現有的完整紀錄。表格要以 `01-export.sh` 匯出的結果為準。

## 搬遷步驟（全部寫成腳本）

腳本放在 `scripts/dns/`，**只在我自己的電腦上跑，不交給 agent**（AGENTS.md 第 7 條）。

**入口只有一個：`scripts/dns/setup.sh`**。它是初始化精靈，依序帶操作人員走完全部流程。中斷後重跑，會從還沒通過驗證的階段接著做。

| 順序 | 腳本 | 做的事 | 主要指令 |
| --- | --- | --- | --- |
| 0 | `setup.sh` | 檢查工具（缺的用 Homebrew 裝）、AWS 登入、Cloudflare token（可存進 macOS 鑰匙圈）和帳號 | `aws sts get-caller-identity`、Cloudflare `GET /user/tokens/verify` |
| — | `00-check.sh` | 只讀不寫：輸入網域，顯示 AWS、公開 DNS、Cloudflare 的現況 | 同上 |
| 1 | `01-export.sh` | 備份 Route 53 的 DNS 紀錄和網域狀態 | `aws route53 list-resource-record-sets`、`aws route53domains get-domain-detail` |
| 2 | `02-cloudflare-zone.sh` | 建 zone、搬紀錄、關掉 DNSSEC、換 nameserver，再等到 zone 變成 Active | Cloudflare `POST /zones`、`POST /zones/{id}/dns_records`；`aws route53domains disassociate-delegation-signer-from-domain`、`update-domain-nameservers` |
| 3 | `04-tunnel-access.sh` | 建 Tunnel 和 `ai` 子網域，設定 One-time PIN、Access 應用程式和 email 白名單，產生 gateway 的 `gateway.env` | `cloudflared tunnel create`、`cloudflared tunnel route dns`；Cloudflare Access API |
| 4 | `03-transfer.sh` | 檢查能不能轉、解鎖、拿授權碼、發起轉移、追蹤進度 | Cloudflare `POST .../registrar/domain-transfer-check`、`POST .../registrations/{domain}/transfer-in`、`GET .../transfer-in-status`；`aws route53domains disable-domain-transfer-lock`、`retrieve-domain-auth-code` |

04 排在 03 前面：Tunnel 只需要 zone 是 Active，不用等 1 到 10 天的註冊商轉移。

**輸入網址的驗證**

操作人員輸入網域後，腳本會依序檢查：

1. **整理格式**：去空白、轉小寫，去掉 `https://`、路徑、port、結尾的點（例如 `HTTPS://Example.com/` → `example.com`）
2. **檢查格式**：每一段 1 到 63 個字元，只能用英文小寫、數字、連字號；後綴要是有效的 TLD；中文網域要先轉成 `xn--` 開頭的 punycode。連續輸入錯 3 次就結束
3. **子網域警告**：輸入 `www.` 或 `ai.` 開頭時，提醒這裡要的是主網域
4. **人工確認**：顯示整理後的網域，請操作人員確認
5. **確認歸屬**：`aws route53domains get-domain-detail` 要查得到，代表網域真的註冊在目前這個 AWS 帳號，避免打成別人的網域
6. **危險步驟再確認**：換 nameserver、關 DNSSEC、解除轉移鎖、發起轉移、改 DNS 紀錄之前，都要把網域完整打一次。`--yes` 也不能跳過

**階段驗證**

每個階段結束時做驗證，通過才寫入標記檔 `.state/<網域>/stage-NN.done`。下一個階段開始前會檢查前一階段的標記，關鍵條件（例如 zone 是否 Active）也會重新查一次。

| 階段 | 開始前檢查 | 結束時驗證 |
| --- | --- | --- |
| 共通 | AWS：`sts get-caller-identity`，請操作人員確認帳號 ID（SSO 或 MFA 要先登入）。Cloudflare：token 是 active，確認帳號名稱 | — |
| 01 | 網域在這個 AWS 帳號 | 備份有紀錄，而且包含 SOA |
| 02 | 01 已通過 | 用 1.1.1.1 和 8.8.8.8 查：NS 已經是 Cloudflare；`@`、`www` 的 A 紀錄和 Route 53 一致；MX 一致；`https://<網域>` 回應 2xx 或 3xx；有 email 的話，請操作人員實際寄一封信確認 |
| 04 | 02 已通過，zone 是 Active | `ai.<網域>` 解析得到；**沒登入時會被導到 `cloudflareaccess.com`**，確認 Access 真的在保護，沒通過就不准啟動 tunnel |
| 03 | 02 已通過；zone 是 Active 且 DNSSEC 關閉；網域離到期超過 15 天；操作人員確認收得到註冊聯絡人的 email；`domain-transfer-check` 回報可以轉 | `domain-transfer-check` 回報 `domain_on_cloudflare`；公開 NS 還是 Cloudflare；網站正常 |

**需要人的驗證步驟（腳本會停下來提示）**

- **AWS**：SSO 或 MFA 登入；轉移期間到註冊聯絡人信箱點「同意轉出」（不點的話約 5 天後自動完成）
- **Cloudflare**：`cloudflared tunnel login` 會打開瀏覽器授權；可能會寄聯絡人驗證信；帳號要開 2FA、綁好付款方式
- **DNSSEC 有開的話**：移除 DS 紀錄後要等 24 到 48 小時，讓舊紀錄從快取過期，再重跑換 nameserver

**腳本的規則**

- 每支都有 `--dry-run`，先印出會做什麼，不會真的執行
- 可以重複執行，做過的步驟會跳過
- 搬 DNS 紀錄前，先列出要新增的紀錄，等我確認才寫入；Route 53 的 Alias 紀錄和不支援的類型會另外列出來，請我手動處理
- 機密不寫進 repo：Cloudflare token 從環境變數或 macOS 鑰匙圈讀；授權碼只放在記憶體裡，不存檔、不顯示。備份和狀態放在 `scripts/dns/.state/`，已經加進 `.gitignore`
- 相容 macOS 內建的 bash 3.2
- `aws route53domains` 的指令一律加上 `--region us-east-1`

**一定要手動做的事**

- 建立 Cloudflare API token，權限要包含 Zone、DNS、Registrar、Access、Tunnel
- 在 Cloudflare 綁好付款方式（轉移成功時會從預設付款方式扣款）
- 用眼睛核對 email 相關的 DNS 紀錄
- 收到 AWS 的轉出確認信時點同意，可以加快轉移
- Zero Trust 的預設登入方式現在是 Cloudflare 帳號，要改成 One-time PIN，否則朋友登入不了

## 考慮過的其他方案

| 方案 | 不選的原因 |
| --- | --- |
| 給朋友用 Discord | 可行，也會保留。但一般使用者用 PWA 更直覺，也比較好呈現成果 |
| LINE bot | 要對外開 webhook 入口，安全面要多顧一層。之後如果有需求再加 |
| 用 Tailscale 把 air 分享給朋友 | 最安全，但朋友要多裝一個 app、註冊帳號 |
| Tailscale Funnel + 自己做登入 | 不用網域，但登入功能寫錯就等於把 air 公開到網路上 |
| 網域留在 AWS，只把 DNS 搬到 Cloudflare | 可行，也是轉移的第一階段。但最後還是轉過去，帳單比較集中，續約也比較便宜 |
| 讓朋友自己架一套 | 對一般使用者太難，壞了最後還是我要處理 |

## 後果

**好處**

- 朋友只要有手機和 email 就能用，不用裝任何東西
- 沒登入的請求在 Cloudflare 就被擋掉，碰不到 air
- air 還是不用開任何 port
- Discord 和 PWA 共用 gateway，邏輯只要維護一份
- 網域、DNS、Tunnel、Access 都集中在 Cloudflare 管理

**壞處和風險**

| 風險 | 對策 |
| --- | --- |
| 朋友的任務用我的 API key 計費 | 每人每天的額度、只能用便宜模型、各家供應商都設 spending limit |
| 在我的電腦上執行別人的指令 | sandbox、獨立資料夾、更嚴格的網路白名單、只開放給信任的人 |
| 搬 DNS 時漏了紀錄（尤其是 email） | 先匯出備份，列出差異讓我確認，生效後實際測試網站和 email |
| 開著 DNSSEC 就換 nameserver，網域會解析不了 | 腳本先關 DNSSEC，等生效後才換 nameserver |
| 轉移失敗或卡住 | 先用 `domain-transfer-check` 檢查；就算失敗，網域還在 AWS，DNS 也已經在 Cloudflare，網站不受影響 |
| 只檢查 header 的話，登入可以被偽造 | gateway 一定要驗證 Access 的 JWT，而且只接受來自 Tunnel 的連線 |
| iPhone 收不到推播 | 第一次使用時引導朋友加到主畫面並允許通知；PWA 裡也看得到任務狀態 |
| air 同時被兩個人用，負荷太重 | 整台機器同時最多 2 個任務，其他的排隊 |
| Cloudflare 帳號被盜 | Cloudflare 打開 2FA，API token 只給需要的權限 |

## 實作階段

- [ ] 待確認：網域名稱、Route 53 現有的 DNS 紀錄、有沒有 email
- [x] `scripts/dns/` 腳本和 `setup.sh` 精靈（還沒在真的帳號上跑過）
- [ ] 先跑 `setup.sh --dry-run`，確認流程和要新增的 DNS 紀錄
- [ ] 正式執行：01 備份 → 02 DNS 搬到 Cloudflare → 04 Tunnel + Access → 03 註冊商轉移
- [ ] 轉移完成後：Cloudflare 重新打開 DNSSEC，確認自動續約
- [ ] 刪除 Route 53 的 hosted zone
- [ ] `gateway/`：驗證 JWT、角色、額度、排隊、SSE、Web Push
- [ ] `web/`：手機優先的 PWA（聊天、任務列表、成果、剩餘額度）
- [ ] 把 Discord bot 改成呼叫 gateway
- [ ] 找一位朋友測試一週，再決定要不要加 LINE
