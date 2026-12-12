# BookEscrow 合約：部署與測試指南（合約負責人用）

## 部署與測試結果

**合約已部署到 Base Sepolia**：[`0x6D3D1ea3406BD966FA8d3987d1aA21770C69137F`](https://sepolia.basescan.org/address/0x6D3D1ea3406BD966FA8d3987d1aA21770C69137F)

| 項目 | 結果 |
|---|---|
| 編譯 | Solidity 0.8.24、Optimizer 200 runs、EVM shanghai、OpenZeppelin 5.0.2 |
| 參數 | 保證金各 0.00001 ETH、面交期限 600 秒、交易上限 3 |
| Remix VM 手動測試 | 上架、購買、確認收書、提領 ✅；未附保證金上架被擋 ✅ |
| 自動化測試 | 53 項全部通過（逾時、爭議、QR 簽章、重入攻擊等） |
| 測試網上架 | 以前端組員的 IPFS metadata 上架 listingId 1 ✅ |

- 前端串接方式：[DEPLOYMENT.md](DEPLOYMENT.md)、ABI：[abi.json](abi.json)
- 完整測試表與所有截圖：[test-records/測試紀錄.md](test-records/測試紀錄.md)

| Remix VM：上架成功 | Base Sepolia：合約頁 |
|---|---|
| ![上架成功](test-records/04-vm-listBook-success.png) | ![BaseScan](test-records/09-basescan-contract-page.png) |

---

```
bookescrow/
├── contracts/BookEscrow.sol   ← 貼進 Remix 編譯、部署
├── tools/confirm-test.html    ← 簽章測試小工具（測 confirmDelivery 用）
└── README.md                  ← 本檔
```

你的工作分三步：**① Remix VM 測試 → ② 部署到 Base Sepolia → ③ 交接給前端組員**。

---

## 0. 先知道這份合約有什麼

| 函式 | 誰呼叫 | 要付多少（Value） | 說明 |
|---|---|---|---|
| `listBook(isbnHash, uri, price)` | 賣方 | 賣方保證金 | 上架 → Listed |
| `cancelListing(id)` | 賣方 | 0 | 只限 Listed → Cancelled，保證金進待提領 |
| `buyBook(id)` | 買方 | 書款 + 買方保證金 | → Paid，開始面交倒數 |
| `confirmDelivery(id, deadline, signature)` | 賣方 | 0 | 交買方的 EIP-712 簽章（QR）→ Completed |
| `confirmByBuyer(id)` | 買方 | 0 | **備案**：買方自己確認 → Completed（QR 掃不到、Remix VM 測試時用） |
| `claimTimeoutRefund(id)` | 買方 | 0 | 超過面交期限 → Refunded，賣方保證金歸買方 |
| `raiseDispute(id, evidenceHash)` | 買方／賣方 | 0 | 期限內 → Disputed（凍結） |
| `submitEvidence(id, evidenceHash)` | 買方／賣方 | 0 | 爭議中補證據（只記事件） |
| `resolveDispute(id, refundBuyer)` | 仲裁者 | 0 | true = 買方勝、false = 賣方勝 |
| `withdraw()` | 任何人 | 0 | 提領自己的待提領餘額（唯一轉出 ETH 的函式） |
| `setParams(...)` | 管理者 | 0 | 改保證金、期限、上限（只影響之後上架的書） |
| `grantRole(ARBITER_ROLE, addr)` | 管理者 | 0 | 指派仲裁者（AccessControl 內建） |

**狀態代碼**（`getListing` 回傳的 `status`）：`0 Listed`、`1 Paid`、`2 Completed`、`3 Refunded`、`4 Disputed`、`5 Cancelled`

**錢怎麼分**

| 結果 | 賣方拿到 | 買方拿到 |
|---|---|---|
| 正常完成 | 書款 + 賣方保證金 | 買方保證金 |
| 逾時退款（賣方放鳥） | 0 | 書款 + 買方保證金 + 賣方保證金 |
| 仲裁：買方勝 | 0 | 全部 |
| 仲裁：賣方勝 | 全部 | 0 |

所有錢都先記進 `pendingWithdrawals`，要各自按 `withdraw()` 才會真的轉到錢包。

---

## 1. Remix VM 測試（不用測試幣，約 20 分鐘）

1. 用**裝了 MetaMask 的 Chrome** 打開 `app.remix.live`，新增 `BookEscrow.sol`，貼上合約。
2. Compiler 版本選 `0.8.24`，按 Compile。**出現紅色錯誤就截圖給 Claude。**
   （這份合約寫的時候沒有編譯器可以試，以 Remix 編譯結果為準。）
3. Deploy 分頁，Environment 選 **Remix VM**，用 **Account 1** 部署，參數填：

   | 參數 | 測試用值 | 說明 |
   |---|---|---|
   | `sellerDeposit_` | `10000000000000` | 0.00001 ETH |
   | `buyerDeposit_` | `10000000000000` | 0.00001 ETH |
   | `meetupPeriod_` | `60` | 面交期限 60 秒（方便測逾時） |
   | `maxActiveTrades_` | `3` | |

4. 角色分配：**Account 1 = 管理者 + 仲裁者**、**Account 2 = 賣方**、**Account 3 = 買方**、**Account 4 = 路人**
5. 共用的測試值：
   - `isbnHash`：`0x1111111111111111111111111111111111111111111111111111111111111111`
   - `uri`：`ipfs://demo-book`
   - 書價 `price`：`50000000000000`（0.00005 ETH）
   - 上架的 Value：`10000000000000` Wei；購買的 Value：`60000000000000` Wei（書款 + 買方保證金）

> ⚠️ 每做完一步，記得把 **Value 改回 0**，沒有要付錢的函式帶了錢會失敗。

### 測試清單（✅ 要成功、❌ 要失敗，失敗才對）

**A. 正常交易**

| # | 帳號 | 操作 | 預期 |
|---|---|---|---|
| A1 | 2 | Value `10000000000000`，`listBook(isbn, uri, 50000000000000)` | ✅ listingId = 1 |
| A2 | 2 | Value `60000000000000`，`buyBook(1)` | ❌ `CannotBuyOwnBook` |
| A3 | 3 | Value `50000000000000`（少付），`buyBook(1)` | ❌ `WrongPayment` |
| A4 | 3 | Value `60000000000000`，`buyBook(1)` | ✅ `getListing(1)` 的 status = 1 |
| A5 | 2 | `confirmByBuyer(1)` | ❌ `NotBuyer`（賣方不能自己放款） |
| A6 | 3 | `confirmByBuyer(1)` | ✅ status = 2 |
| A7 | 2 | `pendingWithdrawals(賣方地址)` | `60000000000000`（書款 + 賣方保證金） |
| A8 | 2 | `withdraw()` | ✅ 餘額增加；再按一次 ❌ `NothingToWithdraw` |
| A9 | 3 | `withdraw()` | ✅ 拿回買方保證金 `10000000000000` |

**B. 賣方放鳥（逾時退款）**

| # | 帳號 | 操作 | 預期 |
|---|---|---|---|
| B1 | 2 | 上架第 2 本 | ✅ listingId = 2 |
| B2 | 3 | 購買 2 | ✅ |
| B3 | 3 | 立刻 `claimTimeoutRefund(2)` | ❌ `MeetupNotExpired` |
| B4 | 3 | **等 60 秒以上**，再 `claimTimeoutRefund(2)` | ✅ status = 3 |
| B5 | 3 | `pendingWithdrawals(買方)` | `70000000000000`（書款 + 雙方保證金） |

**C. 爭議仲裁**

| # | 帳號 | 操作 | 預期 |
|---|---|---|---|
| C1 | 2 → 3 | 上架第 3 本、買方購買 | ✅ |
| C2 | 4 | `raiseDispute(3, isbnHash 那串)` | ❌ `NotParty` |
| C3 | 3 | `raiseDispute(3, 0x2222…2222)`（64 個 2） | ✅ status = 4 |
| C4 | 3 | 等 60 秒後 `claimTimeoutRefund(3)` | ❌ `WrongStatus`（爭議中凍結） |
| C5 | 4 | `resolveDispute(3, true)` | ❌ 不是仲裁者 |
| C6 | 1 | `resolveDispute(3, true)` | ✅ status = 3，買方的待提領餘額增加 70000000000000 |
| C7 | 2 → 3 → 2 | 再開第 4 本、購買，**賣方**發起爭議；帳號 1 `resolveDispute(4, false)` | ✅ status = 2，賣方拿全部 |

**D. 防濫用**

| # | 帳號 | 操作 | 預期 |
|---|---|---|---|
| D1 | 2 | 上架 5、6、7、8 四本 | ✅ |
| D2 | 3 | 連續買 5、6、7 | ✅ |
| D3 | 3 | 再買 8 | ❌ `TooManyActiveTrades` |
| D4 | 2 | `cancelListing(5)`（已被買） | ❌ `WrongStatus` |
| D5 | 2 | `cancelListing(8)` | ✅ status = 5，保證金進待提領 |
| D6 | 1 | 用帳號 1 上架、**帳號 4** 購買（帳號 3 已達上限）、帳號 1 發起爭議，再用帳號 1 `resolveDispute` | ❌ `ArbiterIsParty`（仲裁者不能判自己的交易） |

> `confirmDelivery`（QR 簽章）在 Remix VM 很難測，因為簽章要用 MetaMask 產生。部署到 Base Sepolia 後再用 `tools/confirm-test.html` 測（第 2 節最後）。

---

## 2. 部署到 Base Sepolia

1. MetaMask 切到 **Base Sepolia**，用**主辦帳號**（有測試幣的那個）。
2. Remix Environment 改選 **Injected Provider - MetaMask**，確認顯示 `84532`。
3. 參數（Demo 用）：

   | 參數 | 值 | 說明 |
   |---|---|---|
   | `sellerDeposit_` | `10000000000000` | 0.00001 ETH，測試幣不多就設小 |
   | `buyerDeposit_` | `10000000000000` | |
   | `meetupPeriod_` | `600` | 10 分鐘，Demo 正常交易夠用；演「放鳥」前再用 `setParams` 改成 `120` |
   | `maxActiveTrades_` | `3` | |

4. Deploy → MetaMask 確認 → 複製**合約地址**（不是錢包地址！）。
5. （建議）到 `sepolia.basescan.org` 搜尋合約地址，確認有「Contract Creation」。

### 測試 QR 簽章（confirmDelivery）

1. 用兩個有測試幣的帳號：賣方上架、買方購買（同第 1 節 A1、A4）。
2. 用 Chrome 開 `tools/confirm-test.html`（雙擊開不了的話，在 `tools` 資料夾執行 `python3 -m http.server 8000`，開 `http://localhost:8000/confirm-test.html`）。
3. MetaMask 切到**買方**，填合約地址、listingId，按簽章 → 得到 `deadline` 和 `signature`。
4. 回 Remix，MetaMask 切到**賣方**，呼叫 `confirmDelivery(listingId, deadline, signature)` → ✅ status = 2。
5. 攻擊測試：
   - 同一組簽章再送一次 → ❌ `WrongStatus`（不能重放）
   - 有效秒數填 `5`，等 10 秒後送 → ❌ `SignatureExpired`
   - 用**第三個帳號**簽（小工具會擋，可直接在 Remix 把 signature 改一個字）→ ❌ `InvalidSignature` 或 `ECDSAInvalidSignature`

---

## 3. 交接給組員

### 給前端組員的東西
1. **合約地址**
2. **ABI**：Remix → Solidity Compiler 分頁最下方 → **ABI** 旁的複製按鈕 → 存成 `abi.json`
3. **EIP-712 簽章格式**（前端產生 QR 一定要完全一致）：

```js
const domain = { name: "BookEscrow", version: "1", chainId: 84532, verifyingContract: 合約地址 };
const types = { ConfirmDelivery: [
  { name: "listingId", type: "uint256" },
  { name: "buyer",     type: "address" },
  { name: "deadline",  type: "uint256" },
] };
const signature = await signer.signTypedData(domain, types, { listingId, buyer, deadline });
// 賣方掃碼後：contract.confirmDelivery(listingId, deadline, signature)
```

4. **前端讀資料用**：`listingCount()`、`getListings(1, 50)`、`getListing(id)`、`meetupDeadline(id)`、`pendingWithdrawals(addr)`、`completedSales(addr)`、`hasRole(ARBITER_ROLE, addr)`
5. **要監聽的事件**：`BookListed`、`BookPurchased`、`DeliveryConfirmed`、`TimeoutRefunded`、`DisputeRaised`、`DisputeResolved`、`Withdrawn`
6. **提醒前端一定要做**：「我的交易」頁幫賣方顯示面交倒數，快到期時提醒「買方還沒簽就要發起爭議」，否則買方可以拿了書又逾時退款。

### 組員在自己的 Remix 操作同一份合約
**不要再按 Deploy！** 那會產生另一份新合約。正確做法：
1. 一樣貼上 `BookEscrow.sol` 並編譯
2. Deploy 分頁 → Environment 選 Injected Provider - MetaMask
3. 在 **At Address** 欄位貼上合約地址 → 按 **At Address**
4. 下方就會出現這份合約的所有函式

### 指派仲裁者（例如系學會帳號）
1. 呼叫 `ARBITER_ROLE()`，複製回傳的 `0x…`
2. `grantRole(剛剛那串, 仲裁者地址)`

---

## 常見錯誤對照

| 錯誤 | 意思 |
|---|---|
| `WrongPayment` | Value 金額不對（上架 = 賣方保證金；購買 = 書款 + 買方保證金） |
| `WrongStatus(n)` | 交易狀態不對，n 是目前狀態代碼 |
| `NotSeller` / `NotBuyer` / `NotParty` | 帳號切錯了 |
| `MeetupNotExpired` / `MeetupExpired` | 還沒到期就申請退款／過期了才發起爭議 |
| `SignatureExpired` | QR 簽章超過 deadline |
| `InvalidSignature` / `ECDSAInvalidSignature` | 簽章不是這筆交易的買方簽的，或格式錯 |
| `TooManyActiveTrades` | 買方同時進行中的交易超過上限 |
| `AccessControlUnauthorizedAccount` | 沒有仲裁者或管理者權限 |
| `ArbiterIsParty` | 仲裁者不能裁決自己參與的交易 |
