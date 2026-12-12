# BookEscrow 部署資訊（給前端組員）

## 合約

| 項目 | 值 |
|---|---|
| 網路 | Base Sepolia（chainId `84532`） |
| 合約地址 | `0x6D3D1ea3406BD966FA8d3987d1aA21770C69137F` |
| 區塊瀏覽器 | https://sepolia.basescan.org/address/0x6D3D1ea3406BD966FA8d3987d1aA21770C69137F |
| 管理者／仲裁者 | `0xc1353cddeA99D9E601E6DF846Ee60Ed840Bf47C7`（合約負責人） |
| ABI | 同資料夾的 `abi.json` |
| 編譯設定 | Solidity 0.8.24、Optimizer 200 runs、EVM shanghai、OpenZeppelin 5.0.2 |

## 目前參數（部署時設定）

| 參數 | 值 | 說明 |
|---|---|---|
| `sellerDepositAmount` | `10000000000000` wei | 0.00001 ETH，上架時 `value` 要剛好等於它 |
| `buyerDepositAmount` | `10000000000000` wei | 購買時 `value` = 書價 + 這個 |
| `meetupPeriod` | `600` 秒 | 付款後 10 分鐘內要面交確認 |
| `maxActiveTrades` | `3` | 每個買方同時進行中的交易上限 |

參數可能被管理者用 `setParams` 調整，前端請直接讀合約，不要寫死。已上架的書用的是上架當時的值，要讀 `getListing(id)` 裡的 `sellerDeposit`、`buyerDeposit`、`meetupPeriod`。

## 前端連線

```js
import { ethers } from "ethers"; // v6
import abi from "./abi.json";

const ADDRESS = "0x6D3D1ea3406BD966FA8d3987d1aA21770C69137F";
const provider = new ethers.BrowserProvider(window.ethereum);
const signer = await provider.getSigner();
const escrow = new ethers.Contract(ADDRESS, abi, signer);
```

### 寫入（都要使用者在 MetaMask 簽）

```js
// 上架：value = 賣方保證金
await escrow.listBook(isbnHash, uri, price, { value: await escrow.sellerDepositAmount() });

// 購買：value = 書價 + 該書的買方保證金
const l = await escrow.getListing(id);
await escrow.buyBook(id, { value: l.price + l.buyerDeposit });

// 賣方掃 QR 後放款
await escrow.confirmDelivery(listingId, deadline, signature);

// 其他
await escrow.cancelListing(id);
await escrow.confirmByBuyer(id);          // 備案：買方自己確認
await escrow.claimTimeoutRefund(id);
await escrow.raiseDispute(id, evidenceHash);
await escrow.submitEvidence(id, evidenceHash);
await escrow.resolveDispute(id, refundBuyer); // 仲裁者
await escrow.withdraw();
```

### 買方產生 QR 簽章（不花 Gas）

格式必須跟合約完全一致，欄位名稱、順序、型別都不能改：

```js
const domain = { name: "BookEscrow", version: "1", chainId: 84532, verifyingContract: ADDRESS };
const types = { ConfirmDelivery: [
  { name: "listingId", type: "uint256" },
  { name: "buyer",     type: "address" },
  { name: "deadline",  type: "uint256" },
] };
const deadline = Math.floor(Date.now() / 1000) + 60; // 60 秒有效，QR 每 30 秒重簽
const signature = await signer.signTypedData(domain, types, { listingId, buyer: await signer.getAddress(), deadline });
// QR 內容例如：`${listingId}|${deadline}|${signature}`
```

### 讀取（不花 Gas）

`listingCount()`、`getListings(from, count)`（from 從 1 開始）、`getListing(id)`、`meetupDeadline(id)`、`pendingWithdrawals(addr)`、`completedSales(addr)`、`activeTrades(addr)`、`hasRole(await escrow.ARBITER_ROLE(), addr)`、`hasRole(ethers.ZeroHash, addr)`（管理者）

`getListing` 回傳的 `status`：`0 Listed`、`1 Paid`、`2 Completed`、`3 Refunded`、`4 Disputed`、`5 Cancelled`

### 事件

`BookListed`、`ListingCancelled`、`BookPurchased`、`DeliveryConfirmed`、`TimeoutRefunded`、`DisputeRaised`、`EvidenceSubmitted`、`DisputeResolved`、`Withdrawn`、`ParamsUpdated`

錯誤代碼都是自訂 error，用 `escrow.interface.parseError(e.data)` 可以轉成名稱（例如 `WrongPayment`、`NotBuyer`）顯示給使用者。

## 前端一定要做的提醒

「我的交易」頁要幫**賣方**顯示面交倒數。買方拿到書卻不簽 QR 時，賣方必須在期限內按「發起爭議」，否則期限一過，買方可以申請逾時退款。

## 在自己的 Remix 操作這份合約

**不要按 Deploy**，那會建立另一份新合約。正確做法：貼上 `BookEscrow.sol`，用相同設定編譯，Environment 選 MetaMask，在 **At Address** 貼上合約地址後按 At Address。
