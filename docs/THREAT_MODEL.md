# Threat model

This covers who could attack or break the system, what each of them can actually do with the contracts as written, and what a production version would add. Everything here is scoped to the prototype. It has not been audited.

## Assets at risk

- **Investor escrow**: USDC and shares sitting in `Fund` for pending requests.
- **Fund cash**: USDC in `Fund` that belongs to the fund (`availableLiquidity`).
- **Share register integrity**: who holds how many shares, and that only approved wallets ever receive them.
- **Price integrity**: the NAV used to mint and burn.

## Actors

### Compromised NAV agent

*Can:* post a wrong NAV. Too high means redemptions overpay and drain other holders. Too low means subscriptions get too many shares.

*Limited by:*
- `maxDeviationBps` caps each step (2% by default).
- `minNavUpdateInterval` caps how often steps can happen. With the defaults (2%, 1 hour), the fastest possible drift is about 2% an hour, which monitoring has time to catch.
- The NAV agent can't settle anything. Exploiting a bad NAV also needs the transfer agent to call `process`, so a single stolen key isn't enough.
- Forward pricing means even a colluding investor has to place their order *before* the bad NAV is posted, and it's visible on-chain the whole time.

*Production would add:* a NAV computed independently by a fund administrator, several signers or an oracle network posting it, off-chain monitoring that compares the on-chain NAV against the administrator's figure and pauses automatically on mismatch.

### Compromised transfer agent

*Can:* process or reject pending requests.

*Limited by:* it can only settle at the posted NAV and can't choose a price. `reject` only sends escrow back to the investor who deposited it. It can't mint, sweep, or redirect funds.

*Worst case:* griefing. It can refuse to process anyone, or reject everything. Investors can still `cancel` and get their escrow back.

### Compromised compliance officer

*Can:* approve arbitrary wallets, revoke legitimate investors.

*Limited by:* an approved wallet still has to deposit real USDC to get shares, so approving an attacker doesn't steal anything by itself. Revoking a legitimate investor freezes their shares in place but doesn't take them.

*Production would add:* approvals backed by verifiable credentials from a KYC provider instead of a single key's say-so, and multisig on compliance changes.

### Compromised token agent

This is the most powerful operational role, and it's worth being direct about that.

*Can:* `forcedTransfer` shares out of any wallet, including the Fund's own escrow, into any *approved* wallet. Freeze any wallet.

*Limited by:* the receiver must be approved and unfrozen, so stolen shares can only go to a wallet compliance has already approved. Every forced transfer emits an event with a reason code.

*Production would add:* forced transfers that require a second signer, or that go through a timelock unless they're tied to a documented legal process. Real issuers treat this power as a legal function, not a technical one.

### Lost or stolen admin key

*Can (without timelock):* change NAV config, override NAV, sweep fund cash to a new custodian address, grant any role to anyone.

*Limited by:*
- `sweepToCustodian` can never touch escrowed subscription USDC.
- The admin can't mint shares directly. Only the Fund contract has `FUND_ROLE`. The admin *could* grant `FUND_ROLE` to itself, which is exactly why the next point matters.
- `script/HandOverAdmin.s.sol` moves admin to a `TimelockController` owned by a multisig. After that, every admin action is public for the length of the delay before it can run, and investors can redeem in the meantime. The pauser is deliberately *not* behind the timelock, so emergency stops stay instant.

*If the admin key is simply lost:* operations continue, since the other roles are separate, but nothing can be reconfigured. With the timelock and a multisig, losing one signer's key is recoverable.

### Malicious investor

| Attempt | What stops it |
|---|---|
| Send shares to an unapproved wallet, directly or through `transferFrom` | `_update` checks both sides on every path |
| Buy at a known stale NAV ahead of a price move | forward pricing in `process` |
| Profit from rounding by looping small subscribe/redeem cycles | both directions round down; fuzz-tested |
| Spam the queue with dust requests | `minSubscription`; the transfer agent picks which ids to process, so spam can't block anyone |
| Re-enter during settlement | `ReentrancyGuard`, checks-effects-interactions ordering, `SafeERC20`. USDC and the share token don't call back into user code, so there's no realistic hook anyway |
| Cancel someone else's request | `cancel` checks `msg.sender` is the request owner |

### Investor loses their wallet

Their shares are safe but stuck. The token agent can freeze the old wallet and `forcedTransfer` the balance to a new approved wallet. The demo shows this.

## Known limitations

These are real gaps in the prototype, listed so nobody mistakes it for something it isn't.

- **Shares sent directly to the Fund contract are stuck** until the token agent moves them out with a forced transfer. The Fund has to be an approved holder for escrow to work, so the token can't block transfers to it.
- **A redemption refund can fail** if the investor was frozen or lost approval after requesting. The shares stay in escrow until the token agent resolves it. This is intentional, since handing shares back to a frozen wallet would undo the freeze, but it needs a manual step.
- **No upgradeability.** A bug means deploying new contracts and migrating holders with forced transfers. That's a reasonable choice for a prototype, but a production issuer would need a deliberate upgrade or migration policy.
- **Dependence on USDC itself.** Circle can blacklist any address, including the Fund contract. That would freeze all of its cash. A depeg would also break the "1 USDC = 1 dollar" assumption in the NAV math.
- **The registry is public.** Anyone can read which wallets are approved and their jurisdiction code. Real systems use attestations or zero-knowledge proofs so that eligibility can be checked without publishing personal data.
- **NAV is a single number from a single source.** There's no on-chain check that it matches the assets actually held.
