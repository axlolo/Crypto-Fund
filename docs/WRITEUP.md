# Tokenized funds: notes from building a prototype

I built a small permissioned fund on Ethereum to understand how tokenized money market funds work under the hood. Investors deposit USDC, get shares priced at a published NAV, and can redeem them later. Only approved wallets can hold shares. This note covers what I learned about four questions: why compliance belongs in the token, what that does to DeFi composability, what 24/7 settlement actually changes, and what's missing before anything like this could hold real money.

The prototype is not compliant with any regulation and hasn't been audited. It's a model for reasoning about the design, not a product.

## Why put compliance in the token

In a traditional fund, the share register is a database run by a transfer agent. Rules about who can own shares are enforced wherever a transaction is processed: the broker checks, the transfer agent checks, and the register is reconciled afterwards.

A plain ERC-20 has no such checkpoint. Anyone holding the token can send it anywhere, through any app. If a fund issued plain tokens and tried to enforce eligibility off-chain, the on-chain balances and the legal register would drift apart the first time someone sent shares to an unapproved wallet.

Putting the rules in the token closes that gap. In this prototype every balance change goes through one function, `_update`, which checks both sides against an investor registry. It doesn't matter whether the transfer comes from a wallet, a DEX router or another contract: it hits the same check. The token balances *are* the register, and there's nothing to reconcile.

The cost is that the rules are now code. A bug in a rule either locks legitimate investors out or lets ineligible ones in, and fixing it means an upgrade or a migration. It also puts more on-chain than you might want. My registry stores each investor's jurisdiction in public, which a real system would never do. ERC-3643 handles this with identity contracts and signed claims, and newer designs use zero-knowledge proofs so a contract can check "this wallet is eligible" without learning anything else.

## What it does to composability

Most of DeFi's value comes from tokens moving freely between protocols. A permissioned token breaks that by design, and building this made the consequences concrete.

**Every contract that holds shares has to be approved.** My own Fund contract needed a registry entry (jurisdiction "XX") just to hold shares in escrow during redemptions. An AMM pool, lending market or vault would need the same. Once a pool is approved, though, anyone who can trade with the pool can get exposure to the fund through it. So the pool either has to check its own users, or it becomes a hole in the compliance perimeter. In practice that means permissioned venues: pools and lending markets that check the same allowlist.

**Transfers can fail for reasons the other protocol doesn't control.** Lending protocols assume they can seize collateral and hand it to whoever liquidates. With a permissioned token, that transfer reverts unless the liquidator is approved. A lending market built around these tokens needs an approved liquidator set, or a liquidation path that redeems through the fund instead of selling on the open market.

**There's no market price, only NAV.** Protocols that use these tokens need a NAV oracle and have to decide how stale a NAV they'll accept. That's the same question `maxNavAge` answers inside the fund.

None of this makes composability impossible. It makes it opt-in, one integration at a time, with the issuer involved. That's very different from the permissionless composability that makes ERC-20s useful, and it's worth being clear-eyed about.

## What 24/7 settlement changes

The token side of this system never closes. Shares can move between approved wallets at 3am on a Sunday and settle in seconds, with no T+1 settlement window and no counterparty risk in between. That's a real improvement. Fund shares can be used as collateral or moved between accounts any time, which matters most when markets are stressed.

The assets don't work that way. T-bills trade during market hours and the NAV is struck once a day. So there's a mismatch: you can always *move* shares, but you can only *redeem* them at a fresh price when a new NAV comes out.

I handled this with forward pricing. A request only fills at a NAV posted after the request was made. That keeps it fair: nobody can trade on a price they already know is about to change. The cost is that redemptions aren't instant.

Making them instant means two things. First, the fund has to hold a cash buffer on-chain to pay redemptions immediately, which is cash that isn't earning T-bill yield. Second, an instant redemption fills at the last NAV, which might be hours old. For a money market fund whose NAV moves a few hundredths of a percent a day, that's tolerable. For a fund with a volatile NAV, it's an arbitrage opportunity at the expense of other holders. The deviation cap and staleness check in this prototype are a small version of the question every tokenized fund has to answer: how stale a price is acceptable, and who absorbs the difference.

24/7 also changes operations. If USDC depegs or a sanctions designation lands on a Saturday, someone has to be able to act. That's why the pause role here is deliberately *not* behind the timelock: emergency response has to be fast even when everything else is slow and deliberate.

## What production would need

The contracts are the small part. A real tokenized fund needs:

- **A legal wrapper.** A fund entity with offering documents that say the token *is* the share register. That means a registered fund or a private fund relying on an exemption, depending on who can invest. In the US, the party keeping the register generally has to be a registered transfer agent.
- **Real KYC and AML.** An identity provider, ongoing sanctions screening, re-verification on a schedule (the expiry field here is a placeholder for that), and a privacy-preserving way to prove eligibility on-chain.
- **Independent NAV and custody.** A custodian holding the actual T-bills, a fund administrator computing NAV independently of whoever posts it, and an auditor. The on-chain NAV should be checked against the administrator's figure automatically.
- **Security work.** Independent audits, a bug bounty, monitoring that pauses on anomalies, and incident runbooks. The invariant tests here are a start, not a substitute.
- **Key management.** Multisig with independent signers and hardware-backed keys, a timelock on admin actions (included here), and real separation between the people holding each role.
- **An upgrade and migration policy.** These contracts are immutable. A real issuer needs a defined, governed path for fixing bugs and changing rules, and investors need to know what it is.
- **Yield mechanics that match real funds.** Most government money market funds keep a stable $1.00 NAV and pay yield as new shares each day. I used a rising NAV instead, like an accumulating share class, because it's simpler and makes NAV pricing visible. A production fund would pick deliberately, and the choice has tax and accounting consequences.
- **A plan for stablecoin risk.** The fund settles in USDC, so it inherits USDC's risks: issuer blacklisting of the fund's address, depegs, and redemption delays at the stablecoin issuer.

The interesting part of building this wasn't the Solidity, which is short. It was seeing how many decisions that look technical (rounding direction, when a price is stale, who can move whose tokens) are really policy decisions that a real fund would make with lawyers in the room.
