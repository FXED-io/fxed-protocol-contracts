# Bot delegate registry

A trader can name a bot key. The bot signs the same EIP-712 `Trade` the trader signs. The `trader` field stays the owner's address. Margin and PnL stay on that account. The bot cannot withdraw, transfer shares, or authorize another bot.

## Trade signature

Domain: `{ name: "FXED", version: "1", chainId: 42161, verifyingContract: <PerpEngine> }`.

The bot produces the signature. The owner can still sign the same payload. The type is unchanged:

```
Trade(address trader,bytes32 pair,uint256 margin,uint256 leverage,bool isLong,bool isClose,uint256 fractionBps,uint256 takeProfit,uint256 stopLoss,uint256 nonce,uint256 deadline,uint256 acceptablePrice,uint256 issuedAt)
```

## Authorizing a bot

The trader calls `setDelegate` directly, or signs a `DelegatePermit` and the backend submits `submitPermit`. Revoke is `revokeDelegate` or `revokeAllDelegates`, also available as permit actions 2 and 3.

Domain: `{ name: "FXED Delegates", version: "1", chainId: 42161, verifyingContract: <DelegateRegistry> }`.

```
DelegatePermit(address trader,address bot,uint256 maxLeverage,uint256 maxMarginPerOrder,uint256 maxOpenNotional,bytes32[] markets,uint256 expiry,uint256 nonce,uint256 deadline,uint8 action)
```

`action` is 1 to set or update, 2 to revoke `bot`, 3 to revoke every bot. `markets` are right-padded pair ids, the same encoding as a Trade pair. `maxLeverage` cannot exceed the engine's global max. A non-zero margin or notional cap cannot exceed the global position cap when that cap is on. Nonce and deadline stop replay. Expiry is a unix second.

Opens must be inside the bot's leverage, per-order margin, open notional, market list, and expiry. Closes in an allowed market are still accepted after those limits are reduced or the open notional is already above the new cap. A revoked or expired bot cannot sign either.

`delegatesOf(trader)` and `marketsOf(trader, bot)` plus `limits(trader, bot)` are the reads for the bot page.
