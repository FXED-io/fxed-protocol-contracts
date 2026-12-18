// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IOpenPnlSource} from "../interfaces/IOpenPnlSource.sol";
import {IVault} from "../interfaces/IVault.sol";

/// @title FXED Vault (v2)
/// @notice ERC-4626 USDC vault. LPs are the sole counterparty to every perpetual.
///         Traders keep their own USDC as margin. There is no admin withdrawal of LP funds.
///
/// Cash buckets (they sum to the USDC balance):
///   - trader margin (`totalMarginLiability`)
///   - protocol fees (`accruedProtocolFees`), pulled by the owner timelock
///   - insurance (`insuranceBalance`), kept in the vault, excluded from NAV, drawn
///     before a winning payout is queued, pulled only by the critical timelock
///   - LP cash, which is the rest
///
/// Open trader PnL is added to NAV through `IOpenPnlSource` (the PerpEngine).
/// A stale mark blocks new deposits. Exits are blocked only until `staleGrace`;
/// after that they price off realized cash and cannot spend the payout reserve,
/// so a dead oracle cannot trap LPs and cannot pay winners' money to LPs.
///
/// Roles:
///   - `owner` is the 3-day timelock (caps, lock, pause release)
///   - `criticalAdmin` is the 14-day timelock (engine, PnL source, insurance)
///   - `guardian` can pause and nothing else. A pause blocks new deposits and new margin
///     locks. It does not block redemption requests, claims, closes, or liquidations.
///   - `perpEngine` is the only address that moves margin or open interest
/// The operator is not a vault role. It is a relayer on the engine.
contract Vault is ERC4626, Ownable2Step, ReentrancyGuard, Pausable, IVault {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------- errors
    error ZeroAmount();
    error ZeroAddress();
    error NotAuthorized();
    error Locked(uint256 unlockTime);
    error DepositorNotApproved(address receiver, address depositor);
    error SlippageTooHigh();
    error StaleNav(uint256 updatedAt);
    error InsolventNav();
    error InsufficientMargin();
    error InsufficientLocked();
    error InsufficientLiquidity();
    error InvalidParam();
    error MarketNotListed(bytes32 market);
    error OpenInterestCap(bytes32 market);
    error RequestNotClaimable(uint256 claimableAt);
    error RequestClosed();
    error ClaimDeferred(uint256 available, uint256 wanted);
    error RenounceDisabled();

    // ------------------------------------------------------------- constants
    uint256 public constant BPS = 10_000;
    /// @notice 70% LP / 10% insurance / 20% protocol. Insurance stays in the vault.
    uint256 public constant LP_FEE_BPS = 7_000;
    uint256 public constant INSURANCE_FEE_BPS = 1_000;
    uint256 public constant PROTOCOL_FEE_BPS = 2_000;
    uint256 public constant MIN_LOCK = 1 days;
    uint256 public constant MAX_LOCK = 7 days;
    uint256 public constant QUEUE_DELAY_LOW = 1 days;
    uint256 public constant QUEUE_DELAY_MID = 2 days;
    uint256 public constant QUEUE_DELAY_HIGH = 3 days;
    /// @notice Shares minted to `DEAD` on the first deposit. Combined with a 6-decimal offset.
    uint256 public constant DEAD_SHARES = 1_000_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// @notice A live vault whose assets fall below this fraction of the share supply is closed to deposits.
    uint256 public constant NAV_COLLAPSE_FACTOR = 1_000;

    // ----------------------------------------------------------------- roles
    /// @notice 14-day timelock. The only address that can retarget the engine or the insurance.
    address public criticalAdmin;
    address public pendingCriticalAdmin;
    /// @notice Can pause. Cannot unpause, move funds, or change parameters.
    address public guardian;
    /// @notice Recorded relayer. It cannot move margin; the engine is the only margin caller.
    address public operator;
    address public perpEngine;

    /// @notice Minimum delay of the critical timelock. Lock + queue + stale grace must fit under it.
    uint256 public immutable criticalDelay;

    // ------------------------------------------------------------------ fees
    address public insuranceFund;
    address public protocolFeeRecipient;
    uint256 public accruedProtocolFees;
    uint256 public insuranceBalance;
    uint256 public totalLpFees;
    uint256 public totalInsuranceDrawn;

    // ---------------------------------------------------------------- margin
    struct Margin {
        uint256 available;
        uint256 locked;
    }

    mapping(address => Margin) public marginBalances;
    mapping(address => uint256) public usedInitialMargin;
    uint256 public totalMarginLiability;
    uint256 public totalLockedMargin;

    // ------------------------------------------------------------------ lock
    uint256 public lockDuration = 4 days;
    mapping(address => uint256) public lastDepositTime;
    mapping(address => mapping(address => bool)) public isApprovedDepositor;

    // -------------------------------------------------------------- open PnL
    IOpenPnlSource public openPnlSource;
    uint256 public maxPnlAge = 1 hours;
    /// @notice After a mark is older than this, exits price off realized cash instead of reverting.
    uint256 public staleGrace = 1 days;

    // -------------------------------------------------------------- reserves
    /// @notice Max profit still promised on open positions. LP claims cannot spend it.
    uint256 public payoutReserve;
    /// @notice Wins the vault could not pay yet. Senior to LP claims, excluded from NAV.
    uint256 public queuedPayoutTotal;

    // -------------------------------------------------------------- OI caps
    struct MarketCap {
        bool listed;
        uint16 maxNetBps;
        uint16 maxSideBps;
    }

    mapping(bytes32 => MarketCap) public marketCaps;
    mapping(bytes32 => uint256) public longOI;
    mapping(bytes32 => uint256) public shortOI;
    uint256 public totalGrossOI;
    uint256 public maxGrossBps = 30_000;

    // ---------------------------------------------------------------- queues
    struct Request {
        address owner;
        address receiver;
        uint128 shares;
        uint128 assetsAtRequest;
        uint64 requestedAt;
        uint64 claimableAt;
        bool open;
    }

    struct Payout {
        address user;
        uint128 amount;
        bool open;
    }

    Request[] internal _requests;
    Payout[] internal _payouts;
    uint256 public escrowedShares;

    // --------------------------------------------------------------- events
    event GuardianSet(address indexed guardian);
    event OperatorSet(address indexed operator);
    event PerpEngineSet(address indexed engine);
    event InsuranceFundSet(address indexed fund);
    event ProtocolFeeRecipientSet(address indexed recipient);
    event OpenPnlSourceSet(address indexed source);
    event MaxPnlAgeSet(uint256 age);
    event StaleGraceSet(uint256 grace);
    event CriticalAdminProposed(address indexed admin);
    event CriticalAdminAccepted(address indexed admin);
    event LockDurationSet(uint256 duration);
    event MarketCapSet(bytes32 indexed market, bool listed, uint16 maxNetBps, uint16 maxSideBps);
    event MaxGrossSet(uint256 bps);
    event DepositorApproval(address indexed receiver, address indexed depositor, bool approved);
    event FeeSplit(address indexed user, uint256 fee, uint256 lp, uint256 insurance, uint256 protocol);
    event ProtocolFeesWithdrawn(address indexed to, uint256 amount);
    event InsuranceWithdrawn(address indexed to, uint256 amount);
    event InsuranceDrawn(address indexed user, uint256 amount);
    event InsurancePenalty(address indexed user, uint256 amount);
    event OpenInterestUpdated(bytes32 indexed market, uint256 longOI, uint256 shortOI);
    event PayoutReserveSet(uint256 reserve);
    event RedeemRequested(
        uint256 indexed id, address indexed owner, address receiver, uint256 shares, uint256 assets, uint256 claimableAt
    );
    event RedeemCancelled(uint256 indexed id);
    event RedeemClaimed(uint256 indexed id, uint256 assets);
    event MarginDeposited(address indexed user, uint256 amount);
    event MarginWithdrawn(address indexed user, uint256 amount);
    event MarginLocked(address indexed user, uint256 amount);
    event MarginUnlocked(address indexed user, uint256 amount);
    event LockedDeducted(address indexed user, uint256 amount, uint256 fee);
    event UsedInitialIncreased(address indexed user, uint256 amount);
    event UsedInitialDecreased(address indexed user, uint256 amount);
    event PnlRealized(address indexed user, int256 pnl);
    event ProfitCapped(address indexed user, uint256 raw, uint256 capped);
    event FeeCapped(address indexed user, uint256 wanted, uint256 charged);
    event BadDebtAbsorbed(address indexed user, uint256 shortfall);
    event PayoutQueued(uint256 indexed id, address indexed user, uint256 amount);
    event PayoutClaimed(uint256 indexed id, address indexed user, uint256 amount);
    event DeadSharesMinted(address indexed to, uint256 shares);
    event StaleExit(address indexed user, uint256 updatedAt);

    modifier onlyEngine() {
        if (msg.sender != perpEngine) revert NotAuthorized();
        _;
    }

    modifier onlyCritical() {
        if (msg.sender != criticalAdmin) revert NotAuthorized();
        _;
    }

    /// @param criticalDelay_ Minimum delay of the critical timelock. Must exceed lock + queue + stale grace.
    constructor(
        IERC20 usdc,
        address guardian_,
        address insuranceFund_,
        address protocolFeeRecipient_,
        uint256 criticalDelay_
    ) ERC20("FXED Vault Token", "vFX") ERC4626(usdc) Ownable(msg.sender) {
        if (
            address(usdc) == address(0) || guardian_ == address(0) || insuranceFund_ == address(0)
                || protocolFeeRecipient_ == address(0)
        ) revert ZeroAddress();
        if (criticalDelay_ < MAX_LOCK + QUEUE_DELAY_HIGH + 1 days) revert InvalidParam();
        criticalAdmin = msg.sender;
        guardian = guardian_;
        insuranceFund = insuranceFund_;
        protocolFeeRecipient = protocolFeeRecipient_;
        criticalDelay = criticalDelay_;
        emit GuardianSet(guardian_);
        emit InsuranceFundSet(insuranceFund_);
        emit ProtocolFeeRecipientSet(protocolFeeRecipient_);
    }

    // ================================================================= NAV

    /// @inheritdoc ERC4626
    function totalAssets() public view override(ERC4626, IERC4626) returns (uint256) {
        (int256 pnl, uint8 mode,) = _readPnl();
        if (mode == 2) pnl = 0;
        else pnl = _clampOpenPnl(pnl);
        return _withPnl(_realizedBase(), pnl);
    }

    /// Wins cannot mark NAV down by more than the settlement cap. Losses cannot mark it
    /// up by more than the margin that can actually be collected.
    function _clampOpenPnl(int256 pnl) internal view returns (int256) {
        if (pnl > 0) {
            uint256 cap = totalLockedMargin;
            if (uint256(pnl) > cap) return int256(cap);
        } else if (pnl < 0) {
            uint256 cap = payoutReserve;
            if (uint256(-pnl) > cap) return -int256(cap);
        }
        return pnl;
    }

    /// @notice LP cash after margin, protocol fees, insurance, and queued wins. No open PnL.
    function realizedNav() external view returns (uint256) {
        return _realizedBase();
    }

    /// @notice USDC an LP claim can take without spending the payout reserve or queued wins.
    function freeLiquidity() public view returns (uint256) {
        uint256 cash = _unreservedCash();
        uint256 hold = payoutReserve + queuedPayoutTotal;
        return cash > hold ? cash - hold : 0;
    }

    /// @notice True when the USDC balance covers margin, protocol fees, and insurance.
    function isSolvent() public view returns (bool) {
        return IERC20(asset()).balanceOf(address(this)) >= totalMarginLiability + accruedProtocolFees + insuranceBalance;
    }

    /// @notice Assets owed to one share unit of `10 ** decimals()`, for displays.
    function navPerShare() external view returns (uint256) {
        return convertToAssets(10 ** decimals());
    }

    function _unreservedCash() internal view returns (uint256) {
        uint256 bal = IERC20(asset()).balanceOf(address(this));
        uint256 hard = totalMarginLiability + accruedProtocolFees + insuranceBalance;
        return bal > hard ? bal - hard : 0;
    }

    function _realizedBase() internal view returns (uint256) {
        uint256 cash = _unreservedCash();
        return cash > queuedPayoutTotal ? cash - queuedPayoutTotal : 0;
    }

    function _withPnl(uint256 base, int256 pnl) internal pure returns (uint256) {
        if (pnl >= 0) return base + uint256(pnl);
        uint256 loss = uint256(-pnl);
        return loss >= base ? 0 : base - loss;
    }

    /// @dev mode 0 = fresh, 1 = stale (wait), 2 = grace (price exits on realized cash).
    function _readPnl() internal view returns (int256 pnl, uint8 mode, uint256 updatedAt) {
        if (address(openPnlSource) == address(0)) return (0, 0, block.timestamp);
        try openPnlSource.vaultOpenPnl() returns (int256 p, uint256 t) {
            pnl = p;
            updatedAt = t;
        } catch {
            updatedAt = 0;
        }
        // The engine reports this when a fresher Stork print sits outside the circuit breaker.
        // Deposits and exits wait. Falling through to realized-cash pricing would let LPs
        // exit without the open loss the breaker has not marked yet.
        if (updatedAt == type(uint256).max) return (pnl, 1, updatedAt);
        if (updatedAt != 0 && updatedAt + maxPnlAge >= block.timestamp) return (pnl, 0, updatedAt);
        if (updatedAt != 0 && updatedAt + staleGrace >= block.timestamp) return (pnl, 1, updatedAt);
        return (pnl, 2, updatedAt);
    }

    /// @notice True when deposits can use the open-PnL mark.
    function navIsFresh() public view returns (bool) {
        (, uint8 mode,) = _readPnl();
        return mode == 0;
    }

    function _requireEntry() internal view {
        (, uint8 mode, uint256 updatedAt) = _readPnl();
        if (mode != 0) revert StaleNav(updatedAt);
    }

    function _requireExit() internal {
        (, uint8 mode, uint256 updatedAt) = _readPnl();
        if (mode == 1) revert StaleNav(updatedAt);
        if (mode == 2) emit StaleExit(msg.sender, updatedAt);
    }

    function _requireSolventNav() internal view {
        uint256 supply = totalSupply();
        if (supply == 0) return;
        uint256 nav = totalAssets();
        if (nav == 0) revert InsolventNav();
        if (nav * (10 ** _decimalsOffset()) < supply / NAV_COLLAPSE_FACTOR) revert InsolventNav();
    }

    /// @dev Six extra decimals so a donation cannot round the next depositor to zero shares.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }

    // ============================================================ deposits

    /// @dev Every `deposit` and `mint` path ends here, including the 2-arg ERC-4626 entry.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
        whenNotPaused
        nonReentrant
    {
        if (assets == 0 || shares == 0) revert ZeroAmount();
        if (caller != receiver && !isApprovedDepositor[receiver][caller]) {
            revert DepositorNotApproved(receiver, caller);
        }
        _requireEntry();
        _requireSolventNav();
        bool first = totalSupply() == 0;
        // A third party the LP has approved must not be able to push the lock forward.
        if (caller == receiver || lastDepositTime[receiver] == 0) {
            lastDepositTime[receiver] = block.timestamp;
        }
        super._deposit(caller, receiver, assets, shares);
        if (first) {
            _mint(DEAD, DEAD_SHARES);
            emit DeadSharesMinted(DEAD, DEAD_SHARES);
        }
    }

    /// @notice Deposit with a minimum share out. The lock is the same as `deposit(uint256,address)`.
    function deposit(uint256 assets, address receiver, uint256 minShares) external returns (uint256 shares) {
        shares = deposit(assets, receiver);
        if (shares < minShares) revert SlippageTooHigh();
    }

    /// @notice Mint with a maximum asset in.
    function mint(uint256 shares, address receiver, uint256 maxAssets) external returns (uint256 assets) {
        assets = mint(shares, receiver);
        if (assets > maxAssets) revert SlippageTooHigh();
    }

    /// @notice Let `depositor` deposit for the caller. Each such deposit restarts the caller's lock.
    function setDepositorApproval(address depositor, bool approved) external {
        if (depositor == address(0)) revert ZeroAddress();
        isApprovedDepositor[msg.sender][depositor] = approved;
        emit DepositorApproval(msg.sender, depositor, approved);
    }

    function maxDeposit(address) public view override(ERC4626, IERC4626) returns (uint256) {
        return paused() ? 0 : type(uint256).max;
    }

    function maxMint(address) public view override(ERC4626, IERC4626) returns (uint256) {
        return paused() ? 0 : type(uint256).max;
    }

    /// @notice Direct ERC-4626 withdraw is closed. LPs use the queue.
    function maxWithdraw(address) public pure override(ERC4626, IERC4626) returns (uint256) {
        return 0;
    }

    /// @notice Direct ERC-4626 redeem is closed. LPs use the queue.
    function maxRedeem(address) public pure override(ERC4626, IERC4626) returns (uint256) {
        return 0;
    }

    function unlockTime(address account) public view returns (uint256) {
        return lastDepositTime[account] + lockDuration;
    }

    function _checkLock(address account) internal view {
        uint256 t = unlockTime(account);
        if (lastDepositTime[account] != 0 && block.timestamp < t) revert Locked(t);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && from != address(this)) _checkLock(from);
        super._update(from, to, value);
    }

    // =============================================================== queue

    /// @notice Escrow `shares` and price them. Claim after the utilization delay, at the worse of the two prices.
    ///         Allowed while paused. A compromised guardian must not be able to freeze an exit:
    ///         unpause waits on the owner timelock, and the lock plus the queue already outlast that.
    function requestRedeem(uint256 shares, address receiver, address owner_)
        external
        nonReentrant
        returns (uint256 id)
    {
        if (shares == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        if (msg.sender != owner_) _spendAllowance(owner_, msg.sender, shares);
        _checkLock(owner_);
        _requireExit();
        _requireSolventNav();
        uint256 assets = previewRedeem(shares);
        _transfer(owner_, address(this), shares);
        escrowedShares += shares;
        uint256 claimableAt = block.timestamp + queueDelay();
        id = _requests.length;
        _requests.push(
            Request({
                owner: owner_,
                receiver: receiver,
                shares: SafeCast.toUint128(shares),
                assetsAtRequest: SafeCast.toUint128(assets),
                requestedAt: SafeCast.toUint64(block.timestamp),
                claimableAt: SafeCast.toUint64(claimableAt),
                open: true
            })
        );
        emit RedeemRequested(id, owner_, receiver, shares, assets, claimableAt);
    }

    /// @notice Return escrowed shares to the LP. Works while paused.
    function cancelRequest(uint256 id) external nonReentrant {
        Request storage r = _requests[id];
        if (!r.open) revert RequestClosed();
        if (msg.sender != r.owner) revert NotAuthorized();
        r.open = false;
        escrowedShares -= r.shares;
        _transfer(address(this), r.owner, r.shares);
        emit RedeemCancelled(id);
    }

    /// @notice Pay `min(price at request, price now)`, and only if the payout reserve still has room.
    ///         A claim that would break the reserve stays open.
    function claim(uint256 id) external nonReentrant returns (uint256 assets) {
        Request storage r = _requests[id];
        if (!r.open) revert RequestClosed();
        if (msg.sender != r.owner && msg.sender != r.receiver) revert NotAuthorized();
        if (block.timestamp < r.claimableAt) revert RequestNotClaimable(r.claimableAt);
        _requireExit();
        uint256 shares = r.shares;
        uint256 nowAssets = convertToAssets(shares);
        assets = Math.min(nowAssets, uint256(r.assetsAtRequest));
        uint256 free = freeLiquidity();
        if (assets == 0 || assets > free) revert ClaimDeferred(free, assets);
        if (assets > _realizedBase()) revert InsufficientLiquidity();
        r.open = false;
        escrowedShares -= shares;
        _burn(address(this), shares);
        IERC20(asset()).safeTransfer(r.receiver, assets);
        emit Withdraw(msg.sender, r.receiver, r.owner, assets, shares);
        emit RedeemClaimed(id, assets);
    }

    /// @notice Delay before a request can be claimed. Rises with gross open interest over NAV.
    function queueDelay() public view returns (uint256) {
        uint256 u = utilizationBps();
        if (u < 5_000) return QUEUE_DELAY_LOW;
        if (u < 10_000) return QUEUE_DELAY_MID;
        return QUEUE_DELAY_HIGH;
    }

    function getRequest(uint256 id) external view returns (Request memory) {
        return _requests[id];
    }

    function requestCount() external view returns (uint256) {
        return _requests.length;
    }

    /// @notice Pull a win that was queued because the vault could not pay it at settlement.
    function claimPayout(uint256 id) external nonReentrant returns (uint256 amount) {
        Payout storage p = _payouts[id];
        if (!p.open) revert RequestClosed();
        if (msg.sender != p.user) revert NotAuthorized();
        amount = p.amount;
        uint256 cash = _unreservedCash();
        uint256 room = cash > payoutReserve ? cash - payoutReserve : 0;
        if (amount > room) revert ClaimDeferred(room, amount);
        p.open = false;
        queuedPayoutTotal -= amount;
        IERC20(asset()).safeTransfer(p.user, amount);
        emit PayoutClaimed(id, p.user, amount);
    }

    function getPayout(uint256 id) external view returns (Payout memory) {
        return _payouts[id];
    }

    function payoutCount() external view returns (uint256) {
        return _payouts.length;
    }

    // ================================================================ fees

    function _splitFee(address user, uint256 fee) internal {
        if (fee == 0) return;
        uint256 ins = (fee * INSURANCE_FEE_BPS) / BPS;
        uint256 prot = (fee * PROTOCOL_FEE_BPS) / BPS;
        uint256 lp = fee - ins - prot;
        insuranceBalance += ins;
        accruedProtocolFees += prot;
        totalLpFees += lp;
        emit FeeSplit(user, fee, lp, ins, prot);
    }

    function _drawInsurance(address user, uint256 need) internal returns (uint256 drawn) {
        drawn = need > insuranceBalance ? insuranceBalance : need;
        if (drawn == 0) return 0;
        insuranceBalance -= drawn;
        totalInsuranceDrawn += drawn;
        emit InsuranceDrawn(user, drawn);
    }

    function _queuePayout(address user, uint256 amount) internal returns (uint256 id) {
        queuedPayoutTotal += amount;
        id = _payouts.length;
        _payouts.push(Payout({user: user, amount: SafeCast.toUint128(amount), open: true}));
        emit PayoutQueued(id, user, amount);
    }

    /// @notice Send accrued protocol fees to `protocolFeeRecipient`. Only the owner timelock.
    function withdrawProtocolFees() external onlyOwner nonReentrant {
        uint256 amount = accruedProtocolFees;
        if (amount == 0) revert ZeroAmount();
        accruedProtocolFees = 0;
        IERC20(asset()).safeTransfer(protocolFeeRecipient, amount);
        emit ProtocolFeesWithdrawn(protocolFeeRecipient, amount);
    }

    /// @inheritdoc IVault
    /// @dev Reclassifies cash that the engine already took from the trader. It cannot pull LP principal on its own:
    ///      `amount` must already sit in unreserved cash.
    function accrueInsurance(address user, uint256 amount) external onlyEngine nonReentrant {
        if (amount == 0) return;
        uint256 room = _unreservedCash();
        // A just-liquidatable position must still close when LP cash is already gone.
        if (amount > room) amount = room;
        if (amount == 0) return;
        insuranceBalance += amount;
        emit InsurancePenalty(user, amount);
    }

    /// @notice Send insurance USDC to `insuranceFund`. Only the critical timelock.
    ///         Cannot touch margin, protocol fees, or LP cash.
    function withdrawInsurance(uint256 amount) external onlyCritical nonReentrant {
        if (amount == 0 || amount > insuranceBalance) revert InvalidParam();
        insuranceBalance -= amount;
        IERC20(asset()).safeTransfer(insuranceFund, amount);
        emit InsuranceWithdrawn(insuranceFund, amount);
    }

    // ============================================================== margin

    /// @notice Post USDC margin. The caller's tokens stay the caller's; they are not LP shares.
    function depositMargin(uint256 amount) external nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), amount);
        marginBalances[msg.sender].available += amount;
        totalMarginLiability += amount;
        emit MarginDeposited(msg.sender, amount);
    }

    /// @notice Withdraw free margin. Not paused: trader USDC is always withdrawable down to used initial margin.
    function withdrawMargin(uint256 amount) external nonReentrant returns (uint256) {
        if (amount == 0) revert ZeroAmount();
        Margin storage m = marginBalances[msg.sender];
        if (m.available < amount) revert InsufficientMargin();
        if (m.available - amount < usedInitialMargin[msg.sender]) revert InsufficientMargin();
        m.available -= amount;
        totalMarginLiability -= amount;
        IERC20(asset()).safeTransfer(msg.sender, amount);
        emit MarginWithdrawn(msg.sender, amount);
        return amount;
    }

    /// @inheritdoc IVault
    function getAccountState(address user) external view returns (uint256 collateral, uint256 usedInitial) {
        collateral = marginBalances[user].available;
        usedInitial = usedInitialMargin[user];
    }

    /// @inheritdoc IVault
    /// @dev Paused so a guardian who has paused the vault, but not yet the engine, cannot lock new margin.
    function lockMargin(address user, uint256 amount) external onlyEngine nonReentrant whenNotPaused {
        if (amount == 0) revert ZeroAmount();
        Margin storage m = marginBalances[user];
        if (m.available < amount) revert InsufficientMargin();
        m.available -= amount;
        m.locked += amount;
        totalLockedMargin += amount;
        emit MarginLocked(user, amount);
    }

    /// @inheritdoc IVault
    function unlockMargin(address user, uint256 amount) external onlyEngine nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Margin storage m = marginBalances[user];
        if (m.locked < amount) revert InsufficientLocked();
        m.locked -= amount;
        m.available += amount;
        totalLockedMargin -= amount;
        emit MarginUnlocked(user, amount);
    }

    /// @inheritdoc IVault
    function increaseUsedInitial(address user, uint256 amount) external onlyEngine nonReentrant {
        if (amount == 0) return;
        uint256 next = usedInitialMargin[user] + amount;
        if (next > marginBalances[user].available) revert InsufficientMargin();
        usedInitialMargin[user] = next;
        emit UsedInitialIncreased(user, amount);
    }

    /// @inheritdoc IVault
    function decreaseUsedInitial(address user, uint256 amount) external onlyEngine nonReentrant {
        if (amount == 0) return;
        uint256 cur = usedInitialMargin[user];
        uint256 d = amount > cur ? cur : amount;
        usedInitialMargin[user] = cur - d;
        emit UsedInitialDecreased(user, d);
    }

    /// @inheritdoc IVault
    function collectFeeFromAvailable(address user, uint256 amount) public onlyEngine nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Margin storage m = marginBalances[user];
        if (m.available < amount) revert InsufficientMargin();
        m.available -= amount;
        totalMarginLiability -= amount;
        _splitFee(user, amount);
    }

    /// @inheritdoc IVault
    function payFeeFromCollateral(address user, uint256 amount) external onlyEngine {
        collectFeeFromAvailable(user, amount);
    }

    /// @inheritdoc IVault
    /// @dev `protocolCut + lpCut` is the fee. The vault splits that sum 70/10/20.
    ///      The rest of `amount` stays with LPs (a realized loss, not a fee).
    function deductLocked(address user, uint256 amount, uint256 protocolCut, uint256 lpCut)
        external
        onlyEngine
        nonReentrant
    {
        if (amount == 0) revert ZeroAmount();
        Margin storage m = marginBalances[user];
        if (m.locked < amount) revert InsufficientLocked();
        uint256 fee = protocolCut + lpCut;
        if (fee > amount) revert InvalidParam();
        m.locked -= amount;
        totalLockedMargin -= amount;
        totalMarginLiability -= amount;
        _splitFee(user, fee);
        emit LockedDeducted(user, amount, fee);
    }

    /// @inheritdoc IVault
    /// @dev Positive PnL is paid from LP cash, then insurance. A remainder is queued.
    ///      This does not revert when the daily budget or the cash balance is short.
    function realizePnl(address user, int256 pnl) external onlyEngine nonReentrant {
        if (pnl > 0) {
            uint256 gain = uint256(pnl);
            uint256 fromLp = Math.min(gain, _realizedBase());
            uint256 fromIns = _drawInsurance(user, gain - fromLp);
            uint256 paid = fromLp + fromIns;
            uint256 unpaid = gain - paid;
            if (paid > 0) {
                marginBalances[user].available += paid;
                totalMarginLiability += paid;
            }
            if (unpaid > 0) _queuePayout(user, unpaid);
        } else if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            uint256 avail = marginBalances[user].available;
            uint256 actual = loss > avail ? avail : loss;
            if (loss > actual) emit BadDebtAbsorbed(user, loss - actual);
            marginBalances[user].available = avail - actual;
            totalMarginLiability -= actual;
        }
        emit PnlRealized(user, pnl);
    }

    /// @inheritdoc IVault
    function settleClose(address user, uint256 releaseLocked, int256 pnl, uint256 fee, uint256 maxProfit)
        external
        onlyEngine
        nonReentrant
        returns (uint256 credited, uint256 feeCharged, uint256 queued)
    {
        Margin storage m = marginBalances[user];
        // LP cash before this margin leaves the liability bucket. Funding the win from the
        // post-release balance would count the trader's own margin as LP money.
        uint256 lpCash = _realizedBase();
        uint256 equity;
        if (releaseLocked > 0) {
            if (m.locked < releaseLocked) revert InsufficientLocked();
            m.locked -= releaseLocked;
            totalLockedMargin -= releaseLocked;
            totalMarginLiability -= releaseLocked;
            equity = releaseLocked;
        } else {
            // Cross margin is not implemented. Release of zero used to seize all free margin.
            revert InvalidParam();
        }

        if (pnl > 0) {
            uint256 raw = uint256(pnl);
            uint256 capped = raw > maxProfit ? maxProfit : raw;
            if (raw > capped) emit ProfitCapped(user, raw, capped);
            uint256 fromLp = Math.min(capped, lpCash);
            uint256 fromIns = _drawInsurance(user, capped - fromLp);
            uint256 paid = fromLp + fromIns;
            equity += paid;
            uint256 unpaid = capped - paid;
            if (unpaid > 0) {
                queued = unpaid;
                _queuePayout(user, unpaid);
            }
        } else if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            if (loss >= equity) {
                if (loss > equity) emit BadDebtAbsorbed(user, loss - equity);
                equity = 0;
            } else {
                equity -= loss;
            }
        }

        feeCharged = fee > equity ? equity : fee;
        if (fee > feeCharged) emit FeeCapped(user, fee, feeCharged);
        credited = equity - feeCharged;
        if (credited > 0) {
            m.available += credited;
            totalMarginLiability += credited;
        }
        _splitFee(user, feeCharged);
        emit PnlRealized(user, pnl);
    }

    // ============================================================= OI caps

    function utilizationBps() public view returns (uint256) {
        uint256 nav = totalAssets();
        if (nav == 0) return totalGrossOI == 0 ? 0 : type(uint256).max;
        return (totalGrossOI * BPS) / nav;
    }

    /// @notice True when `newLong` / `newShort` are allowed. Shrinking exposure is always allowed.
    function checkOpenInterest(bytes32 market, uint256 newLong, uint256 newShort) public view returns (bool) {
        uint256 oldLong = longOI[market];
        uint256 oldShort = shortOI[market];
        uint256 oldNet = oldLong > oldShort ? oldLong - oldShort : oldShort - oldLong;
        uint256 newNet = newLong > newShort ? newLong - newShort : newShort - newLong;
        bool grows = newNet > oldNet || newLong > oldLong || newShort > oldShort;
        if (!grows) return true;
        MarketCap memory c = marketCaps[market];
        if (!c.listed) return false;
        uint256 nav = totalAssets();
        uint256 newGross = totalGrossOI + newLong + newShort - oldLong - oldShort;
        if (newNet > oldNet && newNet * BPS > nav * c.maxNetBps) return false;
        // Each side that grows is capped on its own. Gating only the larger side let the
        // smaller side climb past maxSideBps whenever the other side was already over the cap.
        if (newLong > oldLong && newLong * BPS > nav * c.maxSideBps) return false;
        if (newShort > oldShort && newShort * BPS > nav * c.maxSideBps) return false;
        if (newGross > totalGrossOI && newGross * BPS > nav * maxGrossBps) return false;
        return true;
    }

    /// @inheritdoc IVault
    function onOpenInterestChange(bytes32 market, uint256 newLong, uint256 newShort) external onlyEngine nonReentrant {
        if (!checkOpenInterest(market, newLong, newShort)) {
            if (!marketCaps[market].listed) revert MarketNotListed(market);
            revert OpenInterestCap(market);
        }
        totalGrossOI = totalGrossOI + newLong + newShort - longOI[market] - shortOI[market];
        longOI[market] = newLong;
        shortOI[market] = newShort;
        emit OpenInterestUpdated(market, newLong, newShort);
    }

    /// @inheritdoc IVault
    function setPayoutReserve(uint256 reserve) external onlyEngine nonReentrant {
        payoutReserve = reserve;
        emit PayoutReserveSet(reserve);
    }

    // ============================================================== admin

    /// @notice List a market and set its net and per-side caps as a share of LP NAV.
    ///         Listing a market, or raising a cap, waits on the critical timelock.
    ///         The 3-day owner can unlist or lower a cap.
    function setMarketCap(bytes32 market, bool listed, uint16 maxNetBps, uint16 maxSideBps) external {
        if (maxNetBps > 50_000 || maxSideBps > 50_000) revert InvalidParam();
        MarketCap memory cur = marketCaps[market];
        bool loosens = (listed && !cur.listed) || maxNetBps > cur.maxNetBps || maxSideBps > cur.maxSideBps;
        _ownerOrCritical(loosens);
        marketCaps[market] = MarketCap(listed, maxNetBps, maxSideBps);
        emit MarketCapSet(market, listed, maxNetBps, maxSideBps);
    }

    /// @notice Gross open interest cap as a share of LP NAV. Raising it waits on the critical timelock.
    function setMaxGrossBps(uint256 bps) external {
        if (bps == 0 || bps > 100_000) revert InvalidParam();
        _ownerOrCritical(bps > maxGrossBps);
        maxGrossBps = bps;
        emit MaxGrossSet(bps);
    }

    /// @notice LP lock. At least one day, and short enough that an LP can exit before a critical change.
    function setLockDuration(uint256 d) external onlyOwner {
        if (d < MIN_LOCK || d > MAX_LOCK) revert InvalidParam();
        if (d + QUEUE_DELAY_HIGH + staleGrace >= criticalDelay) revert InvalidParam();
        lockDuration = d;
        emit LockDurationSet(d);
    }

    /// @notice How long a mark may be used for deposits. A longer window waits on the critical timelock.
    function setMaxPnlAge(uint256 age) external {
        if (age < 1 minutes || age > 1 days) revert InvalidParam();
        _ownerOrCritical(age > maxPnlAge);
        maxPnlAge = age;
        emit MaxPnlAgeSet(age);
    }

    /// @dev The 3-day owner may tighten. The 14-day critical admin may loosen or tighten.
    function _ownerOrCritical(bool loosens) internal view {
        if (msg.sender == criticalAdmin) return;
        if (msg.sender == owner() && !loosens) return;
        revert NotAuthorized();
    }

    /// @notice Grace after which exits stop waiting for a mark. Owner timelock.
    function setStaleGrace(uint256 grace) external onlyOwner {
        if (grace < 1 days || grace > 3 days) revert InvalidParam();
        if (lockDuration + QUEUE_DELAY_HIGH + grace >= criticalDelay) revert InvalidParam();
        staleGrace = grace;
        emit StaleGraceSet(grace);
    }

    /// @notice Replace the pause key. Owner timelock.
    function setGuardian(address g) external onlyOwner {
        if (g == address(0)) revert ZeroAddress();
        guardian = g;
        emit GuardianSet(g);
    }

    /// @notice Where protocol fees are sent. Owner timelock. Does not grant a pull role.
    function setProtocolFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert ZeroAddress();
        protocolFeeRecipient = r;
        emit ProtocolFeeRecipientSet(r);
    }

    /// @notice Pause deposits and new margin locks. Redemption requests, claims, closes,
    ///         liquidations, and free-margin withdrawals keep working, including while paused.
    ///         The engine may call this so the guardian can pause both contracts in one transaction.
    function paused() public view override(Pausable, IVault) returns (bool) {
        return super.paused();
    }

    function pause() external override {
        if (msg.sender != guardian && msg.sender != owner() && msg.sender != perpEngine) revert NotAuthorized();
        _pause();
    }

    /// @notice Unpause. Owner timelock only, so the guardian cannot resume deposits.
    function unpause() external onlyOwner {
        _unpause();
    }

    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /// @notice Point margin calls at the engine. Critical timelock. Zero is rejected.
    function setPerpEngine(address e) external onlyCritical {
        if (e == address(0)) revert ZeroAddress();
        perpEngine = e;
        emit PerpEngineSet(e);
    }

    /// @notice Record the relayer. It is not granted margin rights. Critical timelock.
    function setOperator(address o) external onlyCritical {
        if (o == address(0)) revert ZeroAddress();
        operator = o;
        emit OperatorSet(o);
    }

    /// @notice Mark source for NAV. Critical timelock. Zero is rejected; deploy the engine first.
    function setOpenPnlSource(address s) external onlyCritical {
        if (s == address(0)) revert ZeroAddress();
        openPnlSource = IOpenPnlSource(s);
        emit OpenPnlSourceSet(s);
    }

    /// @notice Where a critical-timelock insurance withdrawal is sent.
    function setInsuranceFund(address f) external onlyCritical {
        if (f == address(0)) revert ZeroAddress();
        insuranceFund = f;
        emit InsuranceFundSet(f);
    }

    /// @notice Start a critical-admin handoff. The new admin must call `acceptCriticalAdmin`.
    function proposeCriticalAdmin(address a) external onlyCritical {
        if (a == address(0)) revert ZeroAddress();
        pendingCriticalAdmin = a;
        emit CriticalAdminProposed(a);
    }

    /// @notice Finish a critical-admin handoff. Callable only by the proposed admin.
    function acceptCriticalAdmin() external {
        if (msg.sender != pendingCriticalAdmin) revert NotAuthorized();
        criticalAdmin = msg.sender;
        pendingCriticalAdmin = address(0);
        emit CriticalAdminAccepted(msg.sender);
    }
}
