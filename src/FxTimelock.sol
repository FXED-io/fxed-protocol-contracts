// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// Safe-controlled delay. The Safe is the only address that can schedule,
/// cancel, or execute. There is no admin role that can skip the delay.
/// `minDelay` is fixed at deploy. An operation id is the hash of
/// (target, value, data, predecessor, salt), the same shape as
/// OpenZeppelin's TimelockController.
contract FxTimelock {
    uint256 public immutable minDelay;
    address public immutable safe;
    /// 0 = unknown, 1 = done, otherwise the timestamp at which it becomes ready.
    mapping(bytes32 => uint256) public timestamps;

    uint256 internal constant DONE = 1;

    event Scheduled(bytes32 indexed id, address indexed target, uint256 value, bytes data, uint256 eta);
    event Cancelled(bytes32 indexed id);
    event Executed(bytes32 indexed id);

    error TimelockError_ZeroAddress();
    error TimelockError_NotSafe();
    error TimelockError_AlreadyScheduled();
    error TimelockError_Missing();
    error TimelockError_NotReady();
    error TimelockError_DelayTooShort();

    /// @notice No timelock in this system is constructed with a delay under one day.
    uint256 public constant MIN_DELAY = 1 days;

    modifier onlySafe() {
        if (msg.sender != safe) revert TimelockError_NotSafe();
        _;
    }

    /// @param _minDelay Fixed delay. Must be at least `MIN_DELAY`. The critical vault
    ///        timelock is deployed at 14 days, which is longer than the LP lock plus the exit queue.
    constructor(address _safe, uint256 _minDelay) {
        if (_safe == address(0)) revert TimelockError_ZeroAddress();
        if (_minDelay < MIN_DELAY) revert TimelockError_DelayTooShort();
        safe = _safe;
        minDelay = _minDelay;
    }

    function hashOperation(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(target, value, data, predecessor, salt));
    }

    function schedule(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) external onlySafe returns (bytes32 id) {
        if (delay < minDelay) revert TimelockError_DelayTooShort();
        id = hashOperation(target, value, data, predecessor, salt);
        if (timestamps[id] != 0) revert TimelockError_AlreadyScheduled();
        uint256 eta = block.timestamp + delay;
        timestamps[id] = eta;
        emit Scheduled(id, target, value, data, eta);
    }

    /// The Safe can drop a scheduled operation before it is executed.
    function cancel(bytes32 id) external onlySafe {
        if (timestamps[id] <= DONE) revert TimelockError_Missing();
        timestamps[id] = 0;
        emit Cancelled(id);
    }

    function execute(
        address target,
        uint256 value,
        bytes calldata data,
        bytes32 predecessor,
        bytes32 salt
    ) external payable onlySafe {
        if (target == address(0)) revert TimelockError_ZeroAddress();
        bytes32 id = hashOperation(target, value, data, predecessor, salt);
        uint256 eta = timestamps[id];
        if (eta <= DONE) revert TimelockError_Missing();
        if (block.timestamp < eta) revert TimelockError_NotReady();
        if (predecessor != bytes32(0) && timestamps[predecessor] != DONE) revert TimelockError_NotReady();
        timestamps[id] = DONE;
        (bool ok, bytes memory err) = target.call{value: value}(data);
        if (!ok) {
            assembly {
                revert(add(err, 32), mload(err))
            }
        }
        emit Executed(id);
    }

    /// @notice Finishes an Ownable2Step or PositionStorage handoff that already names
    ///         this contract as the pending owner. Anyone may call it. It grants no
    ///         other power: the call reverts unless this contract was proposed.
    function acceptOwnership(address target) external {
        if (target == address(0)) revert TimelockError_ZeroAddress();
        (bool ok,) = target.call(abi.encodeWithSignature("acceptOwnership()"));
        if (!ok) {
            (ok,) = target.call(abi.encodeWithSignature("acceptOwner()"));
        }
        if (!ok) revert TimelockError_Missing();
    }

    /// @notice Finishes a Vault critical-admin handoff that already names this contract.
    ///         Anyone may call it. It reverts unless this contract was proposed.
    function acceptCriticalAdmin(address target) external {
        if (target == address(0)) revert TimelockError_ZeroAddress();
        (bool ok, bytes memory err) = target.call(abi.encodeWithSignature("acceptCriticalAdmin()"));
        if (!ok) {
            assembly {
                revert(add(err, 32), mload(err))
            }
        }
    }

    receive() external payable {}
}
