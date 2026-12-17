// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

error PositionError_NotAuthorized();
error PositionError_NoPosition();
error PositionError_Invalid();

contract PositionStorage {
    struct Position {
        uint256 size;
        uint256 entryPrice;
        uint256 margin;
        uint256 leverage;
        bool isLong;
        bool active;
        bool isCross;
    }

    address public owner;
    address public pendingOwner;
    mapping(address => mapping(bytes32 => mapping(bool isLong => Position))) private positions;
    mapping(address => bool) public writers;

    event PositionSet(address indexed user, bytes32 indexed pair, uint256 size, uint256 entryPrice, uint256 margin, uint256 leverage, bool isLong, bool isCross);
    event PositionCleared(address indexed user, bytes32 indexed pair, bool isLong);
    event WriterSet(address indexed writer, bool allowed);
    event OwnerSet(address indexed oldOwner, address indexed newOwner);
    event OwnerProposed(address indexed currentOwner, address indexed pending);

    modifier onlyOwner() {
        if (msg.sender != owner) revert PositionError_NotAuthorized();
        _;
    }

    modifier onlyWriter() {
        if (!writers[msg.sender]) revert PositionError_NotAuthorized();
        _;
    }

    constructor(address _owner) {
        if (_owner == address(0)) revert PositionError_Invalid();
        owner = _owner;
        emit OwnerSet(address(0), _owner);
    }

    function proposeOwner(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert PositionError_Invalid();
        pendingOwner = newOwner;
        emit OwnerProposed(owner, newOwner);
    }

    function acceptOwner() external {
        if (msg.sender != pendingOwner) revert PositionError_NotAuthorized();
        address old = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        writers[old] = false;
        emit OwnerSet(old, msg.sender);
    }

    function setWriter(address w, bool allowed) external onlyOwner {
        if (w == address(0)) revert PositionError_Invalid();
        writers[w] = allowed;
        emit WriterSet(w, allowed);
    }

    function setPosition(
        address user, bytes32 pair, uint256 size, uint256 entryPrice, uint256 margin,
        uint256 leverage, bool isLong, bool isCross
    ) external onlyWriter {
        Position storage p = positions[user][pair][isLong];
        p.size = size;
        p.entryPrice = entryPrice;
        p.margin = margin;
        p.leverage = leverage;
        p.isLong = isLong;
        p.active = true;
        p.isCross = isCross;
        emit PositionSet(user, pair, size, entryPrice, margin, leverage, isLong, isCross);
    }

    function clearPosition(address user, bytes32 pair, bool isLong) external onlyWriter {
        Position storage p = positions[user][pair][isLong];
        if (!p.active) revert PositionError_NoPosition();
        delete positions[user][pair][isLong];
        emit PositionCleared(user, pair, isLong);
    }

    function getPosition(address user, bytes32 pair, bool isLongPosition) external view returns (
        uint256 size, uint256 entryPrice, uint256 margin, uint256 leverage, bool isLong, bool active, bool isCross
    ) {
        Position memory p = positions[user][pair][isLongPosition];
        return (p.size, p.entryPrice, p.margin, p.leverage, p.isLong, p.active, p.isCross);
    }
}
