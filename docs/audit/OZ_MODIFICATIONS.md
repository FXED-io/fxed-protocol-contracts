# OpenZeppelin v5.6.0 pin

The vendored tree `contracts/lib/openzeppelin-contracts/contracts` is OpenZeppelin Contracts **v5.6.0**, commit `56a3de2cea907c9a500d32e70c275f68393b7ba6`.

Every `.sol` file matches that tag except the two files below. The SHA-256 of each vendored file, including the two modified ones, is `contracts/deploy/openzeppelin-v5.6.0.sha256`. Check it from the vendored contracts directory:

```bash
cd contracts/lib/openzeppelin-contracts/contracts
sha256sum -c ../../../deploy/openzeppelin-v5.6.0.sha256
```

File headers that say "last updated v5.x" are OpenZeppelin's per-file changelog, not the package version. `cmp` against the v5.6.0 tag is the pin.

## Pausable.sol

`utils/Pausable.sol` is a shortened copy.

- It does not inherit `Context`.
- `_pause` and `_unpause` emit `msg.sender` instead of `_msgSender()`.
- The pause checks are inlined. `_requireNotPaused` and `_requirePaused` are not present. Nothing in this repo calls them.
- A constructor sets `_paused = false`, which is already the default.

No contract here installs a meta-transaction forwarder. `Vault.pause` is a direct call, so `msg.sender` and `_msgSender()` are the same account today. A later forwarder would see the forwarder in the pause event, not the signer.

```diff
--- /tmp/oz560/openzeppelin-contracts-5.6.0/contracts/utils/Pausable.sol	2026-02-25 17:05:01.000000000 +0000
+++ /agent/repos/fxed-main/contracts/lib/openzeppelin-contracts/contracts/utils/Pausable.sol	2026-12-07 13:50:07.335387491 +0000
@@ -1,112 +1,41 @@
 // SPDX-License-Identifier: MIT
-// OpenZeppelin Contracts (last updated v5.3.0) (utils/Pausable.sol)
-
+// OpenZeppelin Contracts (last updated v5.0.0) (utils/Pausable.sol)
 pragma solidity ^0.8.20;
 
-import {Context} from "../utils/Context.sol";
-
-/**
- * @dev Contract module which allows children to implement an emergency stop
- * mechanism that can be triggered by an authorized account.
- *
- * This module is used through inheritance. It will make available the
- * modifiers `whenNotPaused` and `whenPaused`, which can be applied to
- * the functions of your contract. Note that they will not be pausable by
- * simply including this module, only once the modifiers are put in place.
- */
-abstract contract Pausable is Context {
+abstract contract Pausable {
     bool private _paused;
 
-    /**
-     * @dev Emitted when the pause is triggered by `account`.
-     */
     event Paused(address account);
-
-    /**
-     * @dev Emitted when the pause is lifted by `account`.
-     */
     event Unpaused(address account);
 
-    /**
-     * @dev The operation failed because the contract is paused.
-     */
     error EnforcedPause();
-
-    /**
-     * @dev The operation failed because the contract is not paused.
-     */
     error ExpectedPause();
 
-    /**
-     * @dev Modifier to make a function callable only when the contract is not paused.
-     *
-     * Requirements:
-     *
-     * - The contract must not be paused.
-     */
+    constructor() {
+        _paused = false;
+    }
+
     modifier whenNotPaused() {
-        _requireNotPaused();
+        if (_paused) revert EnforcedPause();
         _;
     }
 
-    /**
-     * @dev Modifier to make a function callable only when the contract is paused.
-     *
-     * Requirements:
-     *
-     * - The contract must be paused.
-     */
     modifier whenPaused() {
-        _requirePaused();
+        if (!_paused) revert ExpectedPause();
         _;
     }
 
-    /**
-     * @dev Returns true if the contract is paused, and false otherwise.
-     */
     function paused() public view virtual returns (bool) {
         return _paused;
     }
 
-    /**
-     * @dev Throws if the contract is paused.
-     */
-    function _requireNotPaused() internal view virtual {
-        if (paused()) {
-            revert EnforcedPause();
-        }
-    }
-
-    /**
-     * @dev Throws if the contract is not paused.
-     */
-    function _requirePaused() internal view virtual {
-        if (!paused()) {
-            revert ExpectedPause();
-        }
-    }
-
-    /**
-     * @dev Triggers stopped state.
-     *
-     * Requirements:
-     *
-     * - The contract must not be paused.
-     */
     function _pause() internal virtual whenNotPaused {
         _paused = true;
-        emit Paused(_msgSender());
+        emit Paused(msg.sender);
     }
 
-    /**
-     * @dev Returns to normal state.
-     *
-     * Requirements:
-     *
-     * - The contract must be paused.
-     */
     function _unpause() internal virtual whenPaused {
         _paused = false;
-        emit Unpaused(_msgSender());
+        emit Unpaused(msg.sender);
     }
 }
```

## Ownable2Step.sol

`access/Ownable2Step.sol` is a shortened copy with one behavior change.

Upstream v5.6.0 allows `transferOwnership(address(0))` and documents that as the way to cancel a pending owner. This copy reverts with `OwnableInvalidOwner(address(0))`. A pending transfer can be replaced by another non-zero address. It cannot be cleared by transferring to zero. `acceptOwnership` still deletes the pending owner when the transfer completes.

`_transferOwnership` is the same function, moved below `acceptOwnership`.

```diff
--- /tmp/oz560/openzeppelin-contracts-5.6.0/contracts/access/Ownable2Step.sol	2026-02-25 17:05:01.000000000 +0000
+++ /agent/repos/fxed-main/contracts/lib/openzeppelin-contracts/contracts/access/Ownable2Step.sol	2026-12-07 13:50:07.334833165 +0000
@@ -1,67 +1,32 @@
 // SPDX-License-Identifier: MIT
 // OpenZeppelin Contracts (last updated v5.1.0) (access/Ownable2Step.sol)
-
 pragma solidity ^0.8.20;
 
 import {Ownable} from "./Ownable.sol";
 
-/**
- * @dev Contract module which provides access control mechanism, where
- * there is an account (an owner) that can be granted exclusive access to
- * specific functions.
- *
- * This extension of the {Ownable} contract includes a two-step mechanism to transfer
- * ownership, where the new owner must call {acceptOwnership} in order to replace the
- * old one. This can help prevent common mistakes, such as transfers of ownership to
- * incorrect accounts, or to contracts that are unable to interact with the
- * permission system.
- *
- * The initial owner is specified at deployment time in the constructor for `Ownable`. This
- * can later be changed with {transferOwnership} and {acceptOwnership}.
- *
- * This module is used through inheritance. It will make available all functions
- * from parent (Ownable).
- */
 abstract contract Ownable2Step is Ownable {
     address private _pendingOwner;
 
     event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
 
-    /**
-     * @dev Returns the address of the pending owner.
-     */
     function pendingOwner() public view virtual returns (address) {
         return _pendingOwner;
     }
 
-    /**
-     * @dev Starts the ownership transfer of the contract to a new account. Replaces the pending transfer if there is one.
-     * Can only be called by the current owner.
-     *
-     * Setting `newOwner` to the zero address is allowed; this can be used to cancel an initiated ownership transfer.
-     */
     function transferOwnership(address newOwner) public virtual override onlyOwner {
+        if (newOwner == address(0)) revert OwnableInvalidOwner(address(0));
         _pendingOwner = newOwner;
         emit OwnershipTransferStarted(owner(), newOwner);
     }
 
-    /**
-     * @dev Transfers ownership of the contract to a new account (`newOwner`) and deletes any pending owner.
-     * Internal function without access restriction.
-     */
-    function _transferOwnership(address newOwner) internal virtual override {
-        delete _pendingOwner;
-        super._transferOwnership(newOwner);
-    }
-
-    /**
-     * @dev The new owner accepts the ownership transfer.
-     */
     function acceptOwnership() public virtual {
         address sender = _msgSender();
-        if (pendingOwner() != sender) {
-            revert OwnableUnauthorizedAccount(sender);
-        }
+        if (pendingOwner() != sender) revert OwnableUnauthorizedAccount(sender);
         _transferOwnership(sender);
     }
+
+    function _transferOwnership(address newOwner) internal virtual override {
+        delete _pendingOwner;
+        super._transferOwnership(newOwner);
+    }
 }
```
