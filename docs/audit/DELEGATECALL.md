# Delegatecall into PerpTradeModule

`PerpEngine` executes opens, increases, closes, liquidations, and copy relays by `delegatecall` into `PerpTradeModule`. The target is the address created in the engine constructor (`new PerpTradeModule()`). It is an immutable. No function can replace it.

## The calldata is not a free-form selector

`_delegateModule` forwards `msg.data`. That function is internal. The only callers are the four external engine functions whose selectors are identical to the module functions they invoke:

- `openOrUpdatePosition`
- `liquidate`
- `triggerRisk`
- `relayCopy`

A caller who wants a different selector has to call a different engine function. Those other functions do not delegatecall. They cannot aim `msg.data` at `transferOwnership`, `setStork`, or any other engine entry point.

## Direct calls do not touch engine storage

`PerpTradeModule` stores its own address in the immutable `_self`. `onlyDelegatecall` reverts with `PerpError_Invalid` when `address(this) == _self`. A normal call uses the module's storage. A delegatecall uses the engine's storage, and `address(this)` is the engine, so the guard passes. Calling the module directly cannot write the engine.

## Storage layout

`PerpEngine` and `PerpTradeModule` both inherit `PerpEngineStore` and add no storage variables of their own. Immutables are not storage slots. `forge inspect PerpEngine storageLayout` reports 67 entries, the same slots as before the split, including the packed `pendingCriticalAdmin` / `opensPaused` word. The module therefore reads and writes the engine's variables, not a second layout.

Slither's `uninitialized-state` detector looks at each contract separately and reports variables the module reads but does not assign. Those assignments live on the engine. The declarations carry `slither-disable-next-line uninitialized-state` for that reason. The zeros that used to be written in the module constructor were removed. They were not part of the engine's storage.

## Reentrancy

The four engine entry points are `nonReentrant` before the delegatecall. The guard is the OpenZeppelin reentrancy slot in the engine's storage. The module does not apply `nonReentrant` again, because the guard is already entered and a second check would revert. A vault callback into another guarded engine function hits that same slot and reverts. Unguarded views (`vaultOpenPnl`) stay callable, as they were before the split.

## Pause

`onlyOperator`, `onlyGuardian`, and `onlyLiquidator` run on the engine before the delegatecall. Inside the module, opens and copy relays still revert when `opensPaused` or `marketPaused` is set. Closes, liquidations, and the risk trigger do not check that flag. `pauseSystem` remains on the engine: it pauses new opens and calls `vault.pause()`, and it does not block closes, liquidations, margin withdrawals, or redemption claims.
