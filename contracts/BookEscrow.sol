// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/*
 * ╔══════════════════════════════════════════════════════════════╗
 *   BookEscrow — 校園二手教科書交易託管合約
 *   Web3 的應用與實務 期末專題 · Base Sepolia
 *
 *   流程：上架(附賣方保證金) → 購買(書款+買方保證金) → 面交確認放款
 *         逾期未面交 → 買方退款並取得賣方保證金
 *         有爭議 → 凍結 → 仲裁者裁決
 *   安全：狀態機、EIP-712 簽章防重放、CEI、Pull 提領 + nonReentrant、AccessControl
 * ╚══════════════════════════════════════════════════════════════╝
 */

import {AccessControl} from "@openzeppelin/contracts@5.0.2/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts@5.0.2/utils/ReentrancyGuard.sol";
import {EIP712} from "@openzeppelin/contracts@5.0.2/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts@5.0.2/utils/cryptography/ECDSA.sol";

contract BookEscrow is AccessControl, ReentrancyGuard, EIP712 {
    // ───────────────────────── 角色與簽章型別 ─────────────────────────
    bytes32 public constant ARBITER_ROLE = keccak256("ARBITER_ROLE");

    /// @dev 前端用 signTypedData 簽的就是這個結構（欄位名稱、順序、型別都不能改）
    bytes32 public constant CONFIRM_TYPEHASH =
        keccak256("ConfirmDelivery(uint256 listingId,address buyer,uint256 deadline)");

    // ───────────────────────── 狀態機 ─────────────────────────
    //  Listed ──buyBook──▶ Paid ──confirm──▶ Completed
    //    │                  │ ├──timeout──▶ Refunded
    //    └─cancel─▶ Cancelled│ └──dispute──▶ Disputed ──resolve──▶ Completed / Refunded
    enum Status { Listed, Paid, Completed, Refunded, Disputed, Cancelled }

    struct Listing {
        address seller;
        address buyer;
        uint256 price;          // 書款
        uint256 sellerDeposit;  // 上架時快照
        uint256 buyerDeposit;   // 上架時快照
        uint256 meetupPeriod;   // 上架時快照（秒）
        uint256 paidAt;         // 付款時間
        bytes32 isbnHash;       // ISBN 雜湊
        bytes32 evidenceHash;   // 爭議證據雜湊（照片 SHA-256 等）
        string uri;             // 書況照片 / 描述的 Metadata URI（鏈下）
        Status status;
    }

    // ───────────────────────── 參數（只影響之後上架的書） ─────────────────────────
    uint256 public sellerDepositAmount;
    uint256 public buyerDepositAmount;
    uint256 public meetupPeriod;      // 面交期限（秒），正式 7 天 = 604800，Demo 可設 120
    uint256 public maxActiveTrades;   // 每個買方同時進行中的交易上限

    // ───────────────────────── 狀態 ─────────────────────────
    uint256 public listingCount;                         // listingId 從 1 開始
    mapping(uint256 => Listing) private _listings;
    mapping(address => uint256) public pendingWithdrawals; // 待提領餘額（Pull 模式）
    mapping(address => uint256) public activeTrades;     // 買方進行中交易數（Paid + Disputed）
    mapping(address => uint256) public completedSales;   // 賣方成交數（市集頁顯示信譽用）

    // ───────────────────────── 事件 ─────────────────────────
    event BookListed(uint256 indexed listingId, address indexed seller, uint256 price, bytes32 isbnHash, string uri);
    event ListingCancelled(uint256 indexed listingId, address indexed seller);
    event BookPurchased(uint256 indexed listingId, address indexed buyer, uint256 deadline);
    event DeliveryConfirmed(uint256 indexed listingId, address indexed seller, address indexed buyer);
    event TimeoutRefunded(uint256 indexed listingId, address indexed buyer);
    event DisputeRaised(uint256 indexed listingId, address indexed by, bytes32 evidenceHash);
    event EvidenceSubmitted(uint256 indexed listingId, address indexed by, bytes32 evidenceHash);
    event DisputeResolved(uint256 indexed listingId, address indexed arbiter, bool refundBuyer);
    event Withdrawn(address indexed account, uint256 amount);
    event ParamsUpdated(uint256 sellerDeposit, uint256 buyerDeposit, uint256 meetupPeriod, uint256 maxActiveTrades);

    // ───────────────────────── 自訂錯誤 ─────────────────────────
    error InvalidParams();
    error InvalidPrice();
    error WrongPayment();
    error ListingNotFound();
    error WrongStatus(Status current);
    error NotSeller();
    error NotBuyer();
    error NotParty();
    error CannotBuyOwnBook();
    error TooManyActiveTrades();
    error SignatureExpired();
    error InvalidSignature();
    error MeetupNotExpired();
    error MeetupExpired();
    error ArbiterIsParty();
    error NothingToWithdraw();
    error WithdrawFailed();

    /**
     * @param sellerDeposit_   賣方保證金（wei）
     * @param buyerDeposit_    買方保證金（wei）
     * @param meetupPeriod_    面交期限（秒）
     * @param maxActiveTrades_ 每個買方同時進行中的交易上限，例如 3
     */
    constructor(
        uint256 sellerDeposit_,
        uint256 buyerDeposit_,
        uint256 meetupPeriod_,
        uint256 maxActiveTrades_
    ) EIP712("BookEscrow", "1") {
        _setParams(sellerDeposit_, buyerDeposit_, meetupPeriod_, maxActiveTrades_);
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ARBITER_ROLE, msg.sender); // Demo 方便：部署者也是仲裁者（但不能裁決自己參與的交易）
    }

    // ═════════════════════════ 1. 賣方：上架 / 下架 ═════════════════════════

    /// @notice 附賣方保證金上架
    function listBook(bytes32 isbnHash, string calldata uri, uint256 price)
        external
        payable
        returns (uint256 listingId)
    {
        if (price == 0) revert InvalidPrice();
        if (msg.value != sellerDepositAmount) revert WrongPayment();

        listingId = ++listingCount;
        Listing storage l = _listings[listingId];
        l.seller = msg.sender;
        l.price = price;
        l.sellerDeposit = sellerDepositAmount;
        l.buyerDeposit = buyerDepositAmount;
        l.meetupPeriod = meetupPeriod;
        l.isbnHash = isbnHash;
        l.uri = uri;
        l.status = Status.Listed;

        emit BookListed(listingId, msg.sender, price, isbnHash, uri);
    }

    /// @notice 只有 Listed 狀態能下架，保證金退回待提領餘額
    function cancelListing(uint256 listingId) external {
        Listing storage l = _get(listingId);
        if (msg.sender != l.seller) revert NotSeller();
        _requireStatus(l, Status.Listed);

        l.status = Status.Cancelled;
        pendingWithdrawals[l.seller] += l.sellerDeposit;

        emit ListingCancelled(listingId, msg.sender);
    }

    // ═════════════════════════ 2. 買方：購買 ═════════════════════════

    /// @notice 付書款 + 買方保證金，款項鎖在合約
    function buyBook(uint256 listingId) external payable {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Listed);
        if (msg.sender == l.seller) revert CannotBuyOwnBook();
        if (msg.value != l.price + l.buyerDeposit) revert WrongPayment();
        if (activeTrades[msg.sender] >= maxActiveTrades) revert TooManyActiveTrades();

        l.buyer = msg.sender;
        l.paidAt = block.timestamp;
        l.status = Status.Paid;
        activeTrades[msg.sender]++;

        emit BookPurchased(listingId, msg.sender, block.timestamp + l.meetupPeriod);
    }

    // ═════════════════════════ 3. 面交確認放款 ═════════════════════════

    /**
     * @notice 賣方提交買方的 EIP-712 簽章（動態 QR）放款
     * @dev 簽章綁定 listingId + buyer + deadline；EIP-712 domain 綁定 chainId 與合約地址。
     *      狀態只能 Paid → Completed 一次，所以同一個簽章無法重放。
     */
    function confirmDelivery(uint256 listingId, uint256 deadline, bytes calldata signature) external {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Paid);
        if (msg.sender != l.seller) revert NotSeller();
        if (block.timestamp > deadline) revert SignatureExpired();

        bytes32 structHash = keccak256(abi.encode(CONFIRM_TYPEHASH, listingId, l.buyer, deadline));
        address signer = ECDSA.recover(_hashTypedDataV4(structHash), signature);
        if (signer != l.buyer) revert InvalidSignature();

        _complete(listingId, l);
    }

    /// @notice 備案：買方自己送交易確認收書（買方付 Gas）。QR 掃不到或 Remix 測試時使用
    function confirmByBuyer(uint256 listingId) external {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Paid);
        if (msg.sender != l.buyer) revert NotBuyer();

        _complete(listingId, l);
    }

    // ═════════════════════════ 4. 逾時退款 ═════════════════════════

    /// @notice 超過面交期限仍未確認、也沒有爭議：買方取回書款 + 自己的保證金 + 賣方保證金
    function claimTimeoutRefund(uint256 listingId) external {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Paid); // Disputed 狀態不能逾時退款（凍結）
        if (msg.sender != l.buyer) revert NotBuyer();
        if (block.timestamp <= l.paidAt + l.meetupPeriod) revert MeetupNotExpired();

        l.status = Status.Refunded;
        activeTrades[l.buyer]--;
        pendingWithdrawals[l.buyer] += l.price + l.buyerDeposit + l.sellerDeposit;

        emit TimeoutRefunded(listingId, l.buyer);
    }

    // ═════════════════════════ 5. 爭議與仲裁 ═════════════════════════

    /// @notice 面交期限內，買方或賣方都能發起爭議；交易凍結、逾時退款暫停
    /// @dev 賣方注意：買方拿到書卻不簽章時，必須在期限內發起爭議，否則買方可逾時退款
    function raiseDispute(uint256 listingId, bytes32 evidenceHash) external {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Paid);
        if (msg.sender != l.buyer && msg.sender != l.seller) revert NotParty();
        if (block.timestamp > l.paidAt + l.meetupPeriod) revert MeetupExpired();

        l.status = Status.Disputed;
        l.evidenceHash = evidenceHash;

        emit DisputeRaised(listingId, msg.sender, evidenceHash);
    }

    /// @notice 爭議中，另一方也可以補上自己的證據雜湊（只記錄在事件，不改狀態）
    function submitEvidence(uint256 listingId, bytes32 evidenceHash) external {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Disputed);
        if (msg.sender != l.buyer && msg.sender != l.seller) revert NotParty();

        emit EvidenceSubmitted(listingId, msg.sender, evidenceHash);
    }

    /**
     * @notice 仲裁者裁決。只能處理 Disputed 的交易，且不能是該交易的買方或賣方
     * @param refundBuyer true = 買方勝（退書款，賣方保證金歸買方）；false = 賣方勝（放款，買方保證金歸賣方）
     */
    function resolveDispute(uint256 listingId, bool refundBuyer) external onlyRole(ARBITER_ROLE) {
        Listing storage l = _get(listingId);
        _requireStatus(l, Status.Disputed);
        if (msg.sender == l.buyer || msg.sender == l.seller) revert ArbiterIsParty();

        uint256 total = l.price + l.buyerDeposit + l.sellerDeposit;
        activeTrades[l.buyer]--;

        if (refundBuyer) {
            l.status = Status.Refunded;
            pendingWithdrawals[l.buyer] += total;
        } else {
            l.status = Status.Completed;
            pendingWithdrawals[l.seller] += total;
            completedSales[l.seller]++;
        }

        emit DisputeResolved(listingId, msg.sender, refundBuyer);
    }

    // ═════════════════════════ 6. 提領（唯一轉出 ETH 的地方） ═════════════════════════

    /// @notice Pull 模式：先歸零再轉帳，加上 nonReentrant
    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0; // Effects
        (bool ok, ) = payable(msg.sender).call{value: amount}(""); // Interaction
        if (!ok) revert WithdrawFailed();

        emit Withdrawn(msg.sender, amount);
    }

    // ═════════════════════════ 7. 管理者 ═════════════════════════

    /// @notice 只影響之後上架的書；進行中的交易用的是上架時的快照
    function setParams(
        uint256 sellerDeposit_,
        uint256 buyerDeposit_,
        uint256 meetupPeriod_,
        uint256 maxActiveTrades_
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setParams(sellerDeposit_, buyerDeposit_, meetupPeriod_, maxActiveTrades_);
    }

    // 指派 / 撤銷仲裁者：直接用 AccessControl 的 grantRole(ARBITER_ROLE, addr) / revokeRole

    // ═════════════════════════ 8. 查詢（前端用，0 Gas） ═════════════════════════

    function getListing(uint256 listingId) external view returns (Listing memory) {
        return _get(listingId);
    }

    /// @notice 一次讀多筆，前端市集頁用。from 從 1 開始
    function getListings(uint256 from, uint256 count) external view returns (Listing[] memory result) {
        if (from == 0) from = 1;
        if (from > listingCount) return new Listing[](0);
        uint256 end = from + count - 1;
        if (end > listingCount || count == 0) end = listingCount;
        result = new Listing[](end - from + 1);
        for (uint256 i = from; i <= end; i++) {
            result[i - from] = _listings[i];
        }
    }

    /// @notice 面交截止時間（未付款回傳 0）
    function meetupDeadline(uint256 listingId) external view returns (uint256) {
        Listing storage l = _get(listingId);
        return l.paidAt == 0 ? 0 : l.paidAt + l.meetupPeriod;
    }

    // ═════════════════════════ 內部函式 ═════════════════════════

    function _complete(uint256 listingId, Listing storage l) private {
        l.status = Status.Completed;
        activeTrades[l.buyer]--;
        pendingWithdrawals[l.seller] += l.price + l.sellerDeposit;
        pendingWithdrawals[l.buyer] += l.buyerDeposit;
        completedSales[l.seller]++;

        emit DeliveryConfirmed(listingId, l.seller, l.buyer);
    }

    function _get(uint256 listingId) private view returns (Listing storage l) {
        l = _listings[listingId];
        if (l.seller == address(0)) revert ListingNotFound();
    }

    function _requireStatus(Listing storage l, Status expected) private view {
        if (l.status != expected) revert WrongStatus(l.status);
    }

    function _setParams(uint256 sd, uint256 bd, uint256 period, uint256 maxActive) private {
        if (period == 0 || maxActive == 0) revert InvalidParams();
        sellerDepositAmount = sd;
        buyerDepositAmount = bd;
        meetupPeriod = period;
        maxActiveTrades = maxActive;
        emit ParamsUpdated(sd, bd, period, maxActive);
    }
}
