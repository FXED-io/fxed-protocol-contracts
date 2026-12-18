// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

import {IVault} from "../interfaces/IVault.sol";
import {IPositionStorage} from "../interfaces/IPositionStorage.sol";
import {IFeeManager} from "../interfaces/IFeeManagement.sol";
import {IStork} from "./stork/IStork.sol";
import {IDelegateRegistry} from "./IDelegateRegistry.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

error PerpError_InvalidPair();
error PerpError_InvalidLeverage();
error PerpError_InsufficientMargin();
error PerpError_PriceUnavailable();
error PerpError_NoPosition();
error PerpError_LiquidationConditionNotMet();
error PerpError_Invalid();
error PerpError_NotOperator();
error PerpError_NotLiquidator();
error PerpError_InvalidNonce();
error PerpError_EpsilonNotionalInvalid();
error PerpError_ZeroAddress();
error PerpError_ParamOutOfBounds();
error PerpError_PriceDeviation();
error PerpError_StalePrice();
error PerpError_BadSignature();
error PerpError_Expired();
error PerpError_NonceUsed();
error PerpError_OpensPaused();
error PerpError_NotGuardian();
error PerpError_NotCritical();
error PerpError_ExposureCeiling();
error PerpError_Consent();
error PerpError_MarketPaused();
error PerpError_OiCap();
error PerpError_PositionCap();
error PerpError_Slippage();
error PerpError_MaxPayout();
error PerpError_DailyOpenCap();
error PerpError_PriceJump();
error PerpError_Loosens();
error PerpError_RenounceDisabled();

/// @notice Shared storage for PerpEngine and PerpTradeModule.
///         Do not add, remove, or reorder variables. Both contracts inherit this
///         layout so the module can run via delegatecall. Immutables live on the children.


abstract contract PerpEngineStore is Ownable2Step, ReentrancyGuard {
    using Math for uint256;

    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => bool) public validPairs;
    mapping(bytes32 => uint256) public totalLongOI;
    mapping(bytes32 => uint256) public totalShortOI;

    // slither-disable-next-line uninitialized-state
    IVault public vault;
    // slither-disable-next-line uninitialized-state
    IPositionStorage public posStorage;
    // slither-disable-next-line uninitialized-state
    IFeeManager public feeManager;

    // slither-disable-next-line uninitialized-state
    uint256 public minMargin;
    // slither-disable-next-line uninitialized-state
    uint256 public maxLeverage;
    // slither-disable-next-line uninitialized-state
    uint256 public liquidationThresholdBps;
    uint256 public feeBps;
    uint256 public protocolShareBps;
    // slither-disable-next-line uninitialized-state
    address public operator;
    // slither-disable-next-line uninitialized-state
    mapping(address => bool) public liquidators;
    uint256 public defaultEpsilonNotional = 10e6;
    mapping(bytes32 => uint256) public pairEpsilonNotional;
    /// Per-pair leverage cap. 0 means the pair is not tradable.
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => uint256) public pairLeverageCap;
    /// Stork encoded asset id for a pair. 0 means no verified price.
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => bytes32) public storkFeedId;
    // slither-disable-next-line uninitialized-state
    IStork public stork;
    /// executePrice may differ from the verified Stork price by at most this many bps.
    // slither-disable-next-line uninitialized-state
    uint256 public maxDeviationBps;
    /// Verified Stork timestamp must be at least this fresh, in seconds.
    // slither-disable-next-line uninitialized-state
    uint256 public maxStaleness;
    /// spread (1e8 price units) may not exceed this many bps of executePrice.
    // slither-disable-next-line uninitialized-state
    uint256 public maxSpreadBps;
    /// @notice One step of the per-market circuit breaker, in bps of the jump anchor.
    ///         Closes and liquidations execute at the mark, so this is the bound on that
    ///         execution price. Opens execute within `maxDeviationBps` of the same mark.
    ///         The band does not widen inside `jumpWindow`, which stops a same-transaction walk.
    uint256 public maxJumpBps = 500;
    /// @notice Seconds before the anchor may step. Shortening it lets prices move faster.
    uint256 public jumpWindow = 10 minutes;
    /// @notice Per-market step. 0 uses `maxJumpBps`.
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => uint256) public pairJumpBps;
    /// Pause-only role. It cannot unpause, move funds, or change parameters.
    // slither-disable-next-line uninitialized-state
    address public guardian;
    /// @notice 14-day timelock. Redirecting prices, the operator, or storage, and loosening
    ///         a risk bound, are reserved for this address. The 3-day owner cannot do them.
    // slither-disable-next-line uninitialized-state
    address public criticalAdmin;
    address public pendingCriticalAdmin;
    // slither-disable-next-line uninitialized-state
    bool public opensPaused;
    /// Sum of open notional in quote-token units (USDC, 6 decimals).
    uint256 public totalExposure;
    /// Loose ceiling on totalExposure. 0 disables it. Set only through the owner (the timelock).
    // slither-disable-next-line uninitialized-state
    uint256 public exposureCeiling;
    /// Seconds a Stork timestamp may sit ahead of the block. A future price is rejected past this.
    uint256 public maxFutureSkew = 5;
    /// 0 uses the global maxStaleness.
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => uint256) public pairStaleness;
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => bool) public marketPaused;
    /// Absolute notional caps. 0 disables that cap.
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => uint256) public pairOiCap;
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => uint256) public pairLongCap;
    // slither-disable-next-line uninitialized-state
    mapping(bytes32 => uint256) public pairShortCap;
    // slither-disable-next-line uninitialized-state
    uint256 public maxPositionNotional;
    /// Net |long-short| for one market, in bps of vault TVL. 0 disables.
    // slither-disable-next-line uninitialized-state
    uint256 public netExposureBps;
    /// Sum of open notional, in bps of vault TVL. 0 disables.
    // slither-disable-next-line uninitialized-state
    uint256 public globalOiBps;
    mapping(bytes32 => uint64) public lastConsumedPriceNs;
    // slither-disable-next-line uninitialized-state
    IDelegateRegistry public delegates;
    address internal _pendingDelegate;
    uint256 internal _pendingNotional;
    mapping(address => mapping(bytes32 => mapping(bool => address))) public positionDelegate;
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public delegateReserved;
    mapping(address => mapping(uint256 => bool)) public nonceUsed;
    // slither-disable-next-line uninitialized-state
    mapping(address => mapping(uint256 => bool)) public copyRevoked;
    /// @notice Profit on one position is capped at this multiple of its margin. Enforced at open.
    ///         Founder decision: 20× margin, still also capped at 10% of NAV and by the aggregate reserve.
    uint256 public maxProfitMultiple = 20;
    /// @notice A new position's max profit must also fit inside this share of LP NAV.
    uint256 public maxProfitTvlBps = 1_000;
    /// @notice Extra liquidation penalty, in bps of exit notional, on top of the close fee.
    ///         The sum is capped by remaining equity. The penalty itself is booked to in-vault insurance.
    uint256 public liqPenaltyBps = 5;
    /// @notice Sum of max profits opened today cannot exceed the smaller of this share of NAV and the absolute cap.
    uint256 public maxDailyOpenBps = 1_000;
    uint256 public maxDailyOpenAbsolute = 500_000e6;
    uint256 public openBudgetUsed;
    uint256 public openBudgetReset;
    /// @notice Sum of max profits still open. The vault will not let LPs withdraw it.
    // slither-disable-next-line uninitialized-state
    uint256 public reservedPayout;

    struct Book {
        uint256 longSize;
        uint256 shortSize;
        uint256 longQuote;
        uint256 shortQuote;
        uint256 mark;
        uint64 markAt;
        uint256 longMargin;
        uint256 shortMargin;
        uint256 longCap;
        uint256 shortCap;
        /// Unpaid loser shortfall on this market. Later winner PnL is reduced by it.
        uint256 deficit;
    }

    mapping(bytes32 => Book) public book;

    /// @notice Reference mark for the circuit breaker. It stays put inside a window.
    struct Anchor {
        uint128 price;
        uint64 at;
    }

    mapping(bytes32 => Anchor) public jumpAnchor;
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public positionNotional;
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public positionQuote;
    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public positionMaxPayout;
    bytes32[] public pairs;
    mapping(bytes32 => bool) public pairListed;

    struct Trade {
        address trader;
        bytes32 pair;
        uint256 margin;
        uint256 leverage;
        bool isLong;
        bool isClose;
        uint256 fractionBps;
        uint256 takeProfit;
        uint256 stopLoss;
        uint256 nonce;
        uint256 deadline;
        /// Worst fill the trader accepts, 1e8. Buys revert above it. Sells revert below it.
        uint256 acceptablePrice;
        /// Unix seconds. The Stork print must be at or after this moment.
        uint256 issuedAt;
    }

    struct RiskLevel {
        uint256 takeProfit;
        uint256 stopLoss;
    }

    mapping(address => mapping(bytes32 => mapping(bool => RiskLevel))) public riskLevels;

    struct CopyConsent {
        address follower;
        address leader;
        string mode;
        string sizingType;
        uint256 fixedMargin;
        uint256 ratioBps;
        uint256 maxMarginPerTrade;
        string leverageMode;
        uint256 leverageCap;
        uint256 maxTotalLoss;
        uint256 maxOpenCopies;
        uint256 maxExposure;
        bytes32[] allowedPairs;
        bytes32 termsHash;
        uint256 nonce;
        uint256 issuedAt;
        uint256 expiry;
    }

    struct CopyUse {
        uint256 marginUsed;
        uint256 opens;
        uint256 losses;
        uint256 maxLoss;
    }

    mapping(bytes32 => CopyUse) public copyUse;
    mapping(address => mapping(bytes32 => mapping(bool => bytes32))) public positionCopy;
    /// Copy revoke nonces. Separate from trade `nonceUsed` so a trade cannot block a revoke.
    mapping(address => mapping(uint256 => bool)) public copyNonceUsed;

    bytes32 internal constant DOMAIN_TYPE = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant TRADE_TYPE = keccak256("Trade(address trader,bytes32 pair,uint256 margin,uint256 leverage,bool isLong,bool isClose,uint256 fractionBps,uint256 takeProfit,uint256 stopLoss,uint256 nonce,uint256 deadline,uint256 acceptablePrice,uint256 issuedAt)");
    /// Open markup. 10 = 0.10% worse than the verified Stork mid. Closes and liquidations use the mid.
    uint256 public constant OPEN_SPREAD_BPS = 10;
    /// @notice `vaultOpenPnl` walks every listed pair and calls Stork. Past this, the loop can
    ///         exceed the block gas limit and freeze NAV.
    uint256 public constant MAX_PAIRS = 32;
    /// 200x at the 15% maintenance threshold needs a step under 42 bps. The floor stays
    /// above zero so a market cannot disable the breaker.
    uint256 public constant MIN_JUMP_BPS = 20;
    uint256 public constant MAX_JUMP_BPS = 1_000;
    /// @notice Overflow guard on one update. 100x the anchor. A real gap reaches it by waiting
    ///         one `jumpWindow` per step, or by calling `rollJumpAnchor` once per window.
    uint256 public constant JUMP_BPS_CAP = 1_000_000;
    uint256 public constant MIN_JUMP_WINDOW = 5 minutes;
    uint256 public constant MAX_JUMP_WINDOW = 1 hours;
    /// @notice Validity window cap. `setPriceBound` and per-pair staleness cannot exceed it.
    uint256 public constant MAX_STALENESS = 5 minutes;
    uint256 public constant MIN_STALENESS = 10;
    bytes32 internal constant RISK_TYPE = keccak256("Risk(address trader,bytes32 pair,bool isLong,uint256 takeProfit,uint256 stopLoss,uint256 nonce,uint256 deadline)");
    bytes32 internal constant CANCEL_TYPE = keccak256("Cancel(address trader,uint256 nonce,uint256 deadline)");
    bytes32 internal constant REVOKE_TYPE = keccak256("RevokeCopy(address follower,uint256 nonce,uint256 deadline)");
    bytes32 internal constant COPY_TYPE = keccak256("CopyConsent(address follower,address leader,string mode,string sizingType,uint256 fixedMargin,uint256 ratioBps,uint256 maxMarginPerTrade,string leverageMode,uint256 leverageCap,uint256 maxTotalLoss,uint256 maxOpenCopies,uint256 maxExposure,bytes32[] allowedPairs,bytes32 termsHash,uint256 nonce,uint256 issuedAt,uint256 expiry)");
    bytes32 internal constant NAME_HASH = keccak256("FXED");
    bytes32 internal constant COPY_NAME_HASH = keccak256("FXED Copy Trading");
    bytes32 internal constant VERSION_HASH = keccak256("1");
    bytes4 internal constant EIP1271_MAGIC = 0x1626ba7e;

    event OperatorSet(address oldOp, address newOp);
    event LiquidatorAdded(address indexed liquidator);
    event LiquidatorRemoved(address indexed liquidator);
    event EpsilonNotionalSet(bytes32 pair, uint256 notional);
    event PairLeverageCapSet(bytes32 indexed pair, uint256 cap);
    event StorkFeedSet(bytes32 indexed pair, bytes32 feedId);
    event PriceBoundSet(uint256 maxDeviationBps, uint256 maxStaleness, uint256 maxSpreadBps);
    event JumpBoundSet(uint256 maxJumpBps, uint256 jumpWindow);
    event PairJumpSet(bytes32 indexed pair, uint256 jumpBps);
    event JumpAnchorRolled(bytes32 indexed pair, uint256 price);
    event GuardianSet(address indexed guardian);
    event CriticalAdminProposed(address indexed admin);
    event CriticalAdminAccepted(address indexed admin);
    event SystemPaused(address indexed guardian);
    event OpensPaused(address indexed guardian);
    event OpensUnpaused(address indexed by);
    event ExposureCeilingSet(uint256 ceiling);
    event MarketPausedSet(bytes32 indexed pair, bool paused);
    event PairRiskSet(bytes32 indexed pair, uint256 oiCap, uint256 longCap, uint256 shortCap, uint256 staleness);
    event GlobalRiskSet(uint256 maxPosition, uint256 netBps, uint256 globalBps, uint256 futureSkew);
    event PriceUsed(bytes32 indexed pair, address indexed trader, uint256 executePrice, uint64 storkTimestampNs, uint256 storkPrice);
    event RiskSet(address indexed trader, bytes32 indexed pair, bool isLong, uint256 takeProfit, uint256 stopLoss);
    event NonceCancelled(address indexed trader, uint256 nonce);
    event CopyRevoked(address indexed follower, uint256 nonce);
    event OpenInterestSeeded(bytes32 indexed pair, uint256 longOI, uint256 shortOI);
    event PositionOpened(
        address indexed trader,
        bytes32 indexed pair,
        uint256 size,
        uint256 margin,
        uint256 leverage,
        bool isLong,
        uint256 price,
        uint256 timestamp
    );
    event PositionUpdated(
        address indexed trader,
        bytes32 indexed pair,
        uint256 size,
        uint256 margin,
        uint256 leverage,
        bool isLong,
        uint256 entryPrice,
        uint256 timestamp
    );
    event PositionClosed(
        address indexed trader,
        bytes32 indexed pair,
        uint256 size,
        int256 pnl,
        uint256 price,
        bool isLong,
        uint256 timestamp
    );
    event PositionLiquidated(
        address indexed trader,
        bytes32 indexed pair,
        uint256 size,
        int256 pnl,
        uint256 price,
        bool isLong,
        uint256 timestamp
    );
    event FeesAccrued(
        address indexed trader,
        bytes32 indexed pair,
        uint256 protocolFee,
        uint256 lpFee
    );
    event PairSet(bytes32 indexed pair, bool valid);
    event MaxProfitSet(uint256 multiple, uint256 tvlBps);
    event LiqPenaltySet(uint256 bps);
    event OpenBudgetSet(uint256 bps, uint256 absolute);
    event InterestDust(bytes32 indexed pair, uint256 notional);

    modifier onlyOperator() {
        if (msg.sender != operator) revert PerpError_NotOperator();
        _;
    }

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert PerpError_NotGuardian();
        _;
    }

    modifier onlyCritical() {
        if (msg.sender != criticalAdmin) revert PerpError_NotCritical();
        _;
    }

    modifier onlyLiquidator() {
        if (
            !liquidators[msg.sender] &&
            msg.sender != operator &&
            msg.sender != owner()
        ) revert PerpError_NotLiquidator();
        _;
    }


    constructor(address initialOwner) Ownable(initialOwner) {}

    // Shared by the engine (views, refresh, admin seed) and the trade module.
    function _calcTradePnl(
        uint256 size,
        uint256 entryPrice,
        uint256 price,
        bool isLong
    ) internal pure returns (int256) {
        uint256 priceDiff;
        uint256 pnlAbs;
        if (isLong) {
            if (price >= entryPrice) {
                priceDiff = price - entryPrice;
                pnlAbs = Math.mulDiv(priceDiff, size, 1e6);
                return int256(pnlAbs);
            } else {
                priceDiff = entryPrice - price;
                pnlAbs = Math.mulDiv(priceDiff, size, 1e6);
                return -int256(pnlAbs);
            }
        } else {
            if (price <= entryPrice) {
                priceDiff = entryPrice - price;
                pnlAbs = Math.mulDiv(priceDiff, size, 1e6);
                return int256(pnlAbs);
            } else {
                priceDiff = price - entryPrice;
                pnlAbs = Math.mulDiv(priceDiff, size, 1e6);
                return -int256(pnlAbs);
            }
        }
    }

    function _recover(bytes32 digest, bytes calldata signature) internal pure returns (address) {
        if (signature.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return address(0);
        return ecrecover(digest, v, r, s);
    }

    function _tradeHash(Trade calldata order) internal pure returns (bytes32) {
        return keccak256(abi.encode(
            TRADE_TYPE, order.trader, order.pair, order.margin, order.leverage, order.isLong, order.isClose,
            order.fractionBps, order.takeProfit, order.stopLoss, order.nonce, order.deadline,
            order.acceptablePrice, order.issuedAt
        ));
    }

    function _copyHash(CopyConsent calldata consent) internal pure returns (bytes32) {
        return keccak256(abi.encode(
            COPY_TYPE,
            consent.follower,
            consent.leader,
            keccak256(bytes(consent.mode)),
            keccak256(bytes(consent.sizingType)),
            consent.fixedMargin,
            consent.ratioBps,
            consent.maxMarginPerTrade,
            keccak256(bytes(consent.leverageMode)),
            consent.leverageCap,
            consent.maxTotalLoss,
            consent.maxOpenCopies,
            consent.maxExposure,
            keccak256(abi.encodePacked(consent.allowedPairs)),
            consent.termsHash,
            consent.nonce,
            consent.issuedAt,
            consent.expiry
        ));
    }

    function _domain(bytes32 nameHash) internal view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPE, nameHash, VERSION_HASH, block.chainid, address(this)));
    }

    function _digest(bytes32 domain, bytes32 structHash) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _signed(address signer, bytes32 digest, bytes calldata signature) internal view returns (bool) {
        if (signer.code.length > 0) {
            (bool ok, bytes memory ret) = signer.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            return ok && ret.length >= 32 && bytes4(ret) == EIP1271_MAGIC;
        }
        if (signature.length != 65) return false;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return false;
        address recovered = ecrecover(digest, v, r, s);
        return recovered != address(0) && recovered == signer;
    }

    function _verifiedMark(bytes32 pair, uint256 issuedAt) internal returns (uint256 mid) {
        bytes32 feed = storkFeedId[pair];
        if (feed == bytes32(0) || address(stork) == address(0)) revert PerpError_PriceUnavailable();
        IStork.TemporalNumericValue memory v = stork.getTemporalNumericValueV1(feed);
        if (v.quantizedValue <= 0) revert PerpError_PriceUnavailable();
        uint256 nowNs = block.timestamp * 1_000_000_000;
        if (uint256(v.timestampNs) > nowNs + maxFutureSkew * 1_000_000_000) revert PerpError_StalePrice();
        uint256 staleFor = pairStaleness[pair] == 0 ? maxStaleness : pairStaleness[pair];
        if (uint256(v.timestampNs) + staleFor * 1_000_000_000 < nowNs) revert PerpError_StalePrice();
        if (issuedAt != 0 && uint256(v.timestampNs) / 1_000_000_000 < issuedAt) revert PerpError_StalePrice();
        if (uint256(v.timestampNs) < uint256(lastConsumedPriceNs[pair])) revert PerpError_StalePrice();
        lastConsumedPriceNs[pair] = v.timestampNs;
        mid = uint256(uint192(v.quantizedValue)) / 1e10;
        if (mid == 0) revert PerpError_PriceUnavailable();
        _enforceJump(pair, mid);
        book[pair].mark = mid;
        book[pair].markAt = uint64(uint256(v.timestampNs) / 1_000_000_000);
        emit PriceUsed(pair, msg.sender, mid, v.timestampNs, mid);
    }

    function _jumpBps(bytes32 pair) internal view returns (uint256) {
        uint256 j = pairJumpBps[pair];
        return j == 0 ? maxJumpBps : j;
    }

    function _allowedJumpBps(bytes32 pair) internal view returns (uint256) {
        Anchor memory a = jumpAnchor[pair];
        if (a.price == 0) return JUMP_BPS_CAP;
        uint256 jump = _jumpBps(pair);
        uint256 elapsed = block.timestamp - uint256(a.at);
        uint256 steps = elapsed / jumpWindow;
        if (steps >= JUMP_BPS_CAP / jump) return JUMP_BPS_CAP;
        uint256 allowed = jump * (steps + 1);
        return allowed > JUMP_BPS_CAP ? JUMP_BPS_CAP : allowed;
    }

    function _near(uint256 ref, uint256 mid, uint256 bps) internal pure returns (bool) {
        if (ref == 0) return true;
        uint256 d = mid > ref ? mid - ref : ref - mid;
        if (bps >= JUMP_BPS_CAP) return d * 10_000 <= ref * JUMP_BPS_CAP;
        return d * 10_000 <= ref * bps;
    }

    function _jumpAllows(bytes32 pair, uint256 mid) internal view returns (bool) {
        uint256 ref = jumpAnchor[pair].price;
        if (ref == 0 || mid == 0) return true;
        return _near(ref, mid, _allowedJumpBps(pair));
    }

    function _enforceJump(bytes32 pair, uint256 mid) internal {
        if (mid > type(uint128).max) revert PerpError_PriceJump();
        Anchor memory a = jumpAnchor[pair];
        if (a.price == 0) {
            jumpAnchor[pair] = Anchor(uint128(mid), uint64(block.timestamp));
            return;
        }
        if (!_jumpAllows(pair, mid)) revert PerpError_PriceJump();
        if (block.timestamp >= uint256(a.at) + jumpWindow) {
            jumpAnchor[pair] = Anchor(uint128(mid), uint64(block.timestamp));
        }
    }

    function _syncVault(bytes32 pair) internal {
        vault.onOpenInterestChange(pair, totalLongOI[pair], totalShortOI[pair]);
        vault.setPayoutReserve(reservedPayout);
    }

}
