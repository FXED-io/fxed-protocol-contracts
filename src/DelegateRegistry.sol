// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

interface IEngineCaps {
    function maxLeverage() external view returns (uint256);
    function maxPositionNotional() external view returns (uint256);
}

error DelegateError_ZeroAddress();
error DelegateError_NotTrader();
error DelegateError_NotEngine();
error DelegateError_BadSignature();
error DelegateError_Expired();
error DelegateError_NonceUsed();
error DelegateError_Inactive();
error DelegateError_Market();
error DelegateError_Leverage();
error DelegateError_Margin();
error DelegateError_Notional();
error DelegateError_NotStricter();
error DelegateError_Full();
error DelegateError_Action();

/// A trader names bot keys that may sign Trade orders for that trader.
/// A bot cannot withdraw, move margin, or name another bot. Limits are
/// applied on opens and can only be tighter than the engine's global caps.
contract DelegateRegistry is Ownable2Step {
    uint8 public constant ACTION_SET = 1;
    uint8 public constant ACTION_REVOKE = 2;
    uint8 public constant ACTION_REVOKE_ALL = 3;
    uint256 public constant MAX_DELEGATES = 8;
    uint256 public constant MAX_MARKETS = 19;

    struct Limits {
        uint256 maxLeverage;
        uint256 maxMarginPerOrder;
        uint256 maxOpenNotional;
        uint256 expiry;
        uint256 openNotional;
        bool active;
    }

    struct Permit {
        address trader;
        address bot;
        uint256 maxLeverage;
        uint256 maxMarginPerOrder;
        uint256 maxOpenNotional;
        bytes32[] markets;
        uint256 expiry;
        uint256 nonce;
        uint256 deadline;
        uint8 action;
    }

    address public engine;
    mapping(address => mapping(address => Limits)) public limits;
    mapping(address => mapping(address => mapping(bytes32 => bool))) public marketAllowed;
    mapping(address => mapping(address => bytes32[])) private _markets;
    mapping(address => address[]) private _bots;
    mapping(address => mapping(address => bool)) private _listed;
    mapping(address => mapping(uint256 => bool)) public nonceUsed;

    bytes32 private constant DOMAIN_TYPE = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant PERMIT_TYPE = keccak256("DelegatePermit(address trader,address bot,uint256 maxLeverage,uint256 maxMarginPerOrder,uint256 maxOpenNotional,bytes32[] markets,uint256 expiry,uint256 nonce,uint256 deadline,uint8 action)");
    bytes32 private constant NAME_HASH = keccak256("FXED Delegates");
    bytes32 private constant VERSION_HASH = keccak256("1");

    event DelegateAuthorized(address indexed trader, address indexed bot, uint256 maxLeverage, uint256 maxMarginPerOrder, uint256 maxOpenNotional, uint256 expiry);
    event DelegateUpdated(address indexed trader, address indexed bot, uint256 maxLeverage, uint256 maxMarginPerOrder, uint256 maxOpenNotional, uint256 expiry);
    event DelegateRevoked(address indexed trader, address indexed bot);
    event DelegatesRevokedAll(address indexed trader);
    event DelegateUsed(address indexed trader, address indexed bot, bytes32 indexed pair, uint256 notional, bool isClose);

    modifier onlyEngine() {
        if (msg.sender != engine) revert DelegateError_NotEngine();
        _;
    }

    constructor(address initialOwner) Ownable(initialOwner) {}

    function setEngine(address _engine) external onlyOwner {
        if (_engine == address(0) || engine != address(0)) revert DelegateError_ZeroAddress();
        engine = _engine;
    }

    function setDelegate(
        address bot,
        uint256 maxLeverage,
        uint256 maxMarginPerOrder,
        uint256 maxOpenNotional,
        bytes32[] calldata markets,
        uint256 expiry
    ) external {
        _set(msg.sender, bot, maxLeverage, maxMarginPerOrder, maxOpenNotional, markets, expiry);
    }

    function revokeDelegate(address bot) external {
        _revoke(msg.sender, bot);
    }

    function revokeAllDelegates() external {
        _revokeAll(msg.sender);
    }

    /// Gasless path. The operator submits the trader's signature. The signer must be the trader.
    function submitPermit(Permit calldata permit, bytes calldata signature) external {
        if (permit.trader == address(0) || block.timestamp > permit.deadline) revert DelegateError_Expired();
        if (nonceUsed[permit.trader][permit.nonce]) revert DelegateError_NonceUsed();
        if (!_signed(permit.trader, _digest(_permitHash(permit)), signature)) revert DelegateError_BadSignature();
        nonceUsed[permit.trader][permit.nonce] = true;
        if (permit.action == ACTION_SET) {
            _set(permit.trader, permit.bot, permit.maxLeverage, permit.maxMarginPerOrder, permit.maxOpenNotional, permit.markets, permit.expiry);
        } else if (permit.action == ACTION_REVOKE) {
            _revoke(permit.trader, permit.bot);
        } else if (permit.action == ACTION_REVOKE_ALL) {
            _revokeAll(permit.trader);
        } else {
            revert DelegateError_Action();
        }
    }

    function hashPermit(Permit calldata permit) external view returns (bytes32) {
        return _digest(_permitHash(permit));
    }

    /// Opens must fit the bot's limits. Closes only need an allowed, unexpired market.
    function onTrade(
        address trader,
        address bot,
        bytes32 pair,
        uint256 margin,
        uint256 leverage,
        bool isClose
    ) external onlyEngine {
        Limits storage l = limits[trader][bot];
        if (!l.active || block.timestamp > l.expiry) revert DelegateError_Inactive();
        if (!marketAllowed[trader][bot][pair]) revert DelegateError_Market();
        if (isClose) {
            emit DelegateUsed(trader, bot, pair, 0, true);
            return;
        }
        if (leverage == 0 || leverage > l.maxLeverage) revert DelegateError_Leverage();
        if (l.maxMarginPerOrder != 0 && margin > l.maxMarginPerOrder) revert DelegateError_Margin();
        uint256 notional = margin * leverage;
        if (l.maxOpenNotional != 0 && l.openNotional + notional > l.maxOpenNotional) revert DelegateError_Notional();
        l.openNotional += notional;
        emit DelegateUsed(trader, bot, pair, notional, false);
    }

    function release(address trader, address bot, uint256 notional) external onlyEngine {
        if (notional == 0 || bot == address(0)) return;
        Limits storage l = limits[trader][bot];
        l.openNotional = notional >= l.openNotional ? 0 : l.openNotional - notional;
    }

    function delegateCount(address trader) external view returns (uint256) {
        return _bots[trader].length;
    }

    function delegatesOf(address trader) external view returns (address[] memory active) {
        address[] storage all = _bots[trader];
        uint256 n;
        for (uint256 i = 0; i < all.length; i++) {
            if (limits[trader][all[i]].active) n++;
        }
        active = new address[](n);
        uint256 j;
        for (uint256 i = 0; i < all.length; i++) {
            if (limits[trader][all[i]].active) active[j++] = all[i];
        }
    }

    function marketsOf(address trader, address bot) external view returns (bytes32[] memory) {
        return _markets[trader][bot];
    }

    function _set(
        address trader,
        address bot,
        uint256 maxLeverage,
        uint256 maxMarginPerOrder,
        uint256 maxOpenNotional,
        bytes32[] calldata markets,
        uint256 expiry
    ) internal {
        if (bot == address(0) || bot == trader) revert DelegateError_ZeroAddress();
        if (expiry <= block.timestamp) revert DelegateError_Expired();
        if (markets.length == 0 || markets.length > MAX_MARKETS) revert DelegateError_Market();
        _stricter(maxLeverage, maxMarginPerOrder, maxOpenNotional);
        Limits storage l = limits[trader][bot];
        bool existed = l.active;
        if (!existed && !_listed[trader][bot]) {
            if (_bots[trader].length >= MAX_DELEGATES) revert DelegateError_Full();
            _bots[trader].push(bot);
            _listed[trader][bot] = true;
        }
        _clearMarkets(trader, bot);
        for (uint256 i = 0; i < markets.length; i++) {
            marketAllowed[trader][bot][markets[i]] = true;
            _markets[trader][bot].push(markets[i]);
        }
        l.maxLeverage = maxLeverage;
        l.maxMarginPerOrder = maxMarginPerOrder;
        l.maxOpenNotional = maxOpenNotional;
        l.expiry = expiry;
        l.active = true;
        if (existed) emit DelegateUpdated(trader, bot, maxLeverage, maxMarginPerOrder, maxOpenNotional, expiry);
        else emit DelegateAuthorized(trader, bot, maxLeverage, maxMarginPerOrder, maxOpenNotional, expiry);
    }

    function _revoke(address trader, address bot) internal {
        Limits storage l = limits[trader][bot];
        if (!l.active) revert DelegateError_Inactive();
        l.active = false;
        _clearMarkets(trader, bot);
        emit DelegateRevoked(trader, bot);
    }

    function _revokeAll(address trader) internal {
        address[] storage all = _bots[trader];
        for (uint256 i = 0; i < all.length; i++) {
            if (limits[trader][all[i]].active) {
                limits[trader][all[i]].active = false;
                _clearMarkets(trader, all[i]);
            }
        }
        emit DelegatesRevokedAll(trader);
    }

    function _clearMarkets(address trader, address bot) internal {
        bytes32[] storage mk = _markets[trader][bot];
        for (uint256 i = 0; i < mk.length; i++) {
            marketAllowed[trader][bot][mk[i]] = false;
        }
        delete _markets[trader][bot];
    }

    function _stricter(uint256 maxLeverage, uint256 maxMarginPerOrder, uint256 maxOpenNotional) internal view {
        if (maxLeverage == 0) revert DelegateError_Leverage();
        if (engine != address(0)) {
            uint256 globalLev = IEngineCaps(engine).maxLeverage();
            if (maxLeverage > globalLev) revert DelegateError_NotStricter();
            uint256 globalPos = IEngineCaps(engine).maxPositionNotional();
            if (globalPos != 0 && maxMarginPerOrder != 0 && maxMarginPerOrder * maxLeverage > globalPos) {
                revert DelegateError_NotStricter();
            }
            if (globalPos != 0 && maxOpenNotional != 0 && maxOpenNotional > globalPos) revert DelegateError_NotStricter();
        }
    }

    function _permitHash(Permit calldata permit) internal pure returns (bytes32) {
        return keccak256(abi.encode(
            PERMIT_TYPE,
            permit.trader,
            permit.bot,
            permit.maxLeverage,
            permit.maxMarginPerOrder,
            permit.maxOpenNotional,
            keccak256(abi.encodePacked(permit.markets)),
            permit.expiry,
            permit.nonce,
            permit.deadline,
            permit.action
        ));
    }

    function _digest(bytes32 structHash) internal view returns (bytes32) {
        bytes32 domain = keccak256(abi.encode(DOMAIN_TYPE, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _signed(address signer, bytes32 digest, bytes calldata signature) internal view returns (bool) {
        if (signer.code.length > 0) {
            (bool ok, bytes memory ret) = signer.staticcall(abi.encodeWithSignature("isValidSignature(bytes32,bytes)", digest, signature));
            return ok && ret.length >= 32 && bytes4(ret) == 0x1626ba7e;
        }
        if (signature.length != 65) return false;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (v < 27) v += 27;
        if (v != 27 && v != 28) return false;
        return ecrecover(digest, v, r, s) == signer;
    }
}
