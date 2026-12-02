# Permissioned Tokenized Fund

A small Solidity system that works like a tokenized money market fund. Only approved wallets can hold shares, and investors subscribe and redeem at a published NAV (net asset value per share) rather than at a market price.

This is a learning project. It is not a real fund, it has not been audited, and it does no real identity verification. The allowlist is managed by hand and USDC is mocked on testnets.

## How it works

There are three contracts, plus a mock USDC for testing.

```
 InvestorRegistry      who is allowed to hold shares (approval, jurisdiction, expiry)
        ▲
        │ isVerified()
 FundToken             ERC-20 shares; every mint, burn and transfer checks the registry
        ▲
        │ mint / burn (only the Fund can)
 Fund                  takes USDC, publishes NAV, settles subscriptions and redemptions
```

A subscription goes through three steps:

1. Alice calls `requestSubscribe(1000 USDC)`. Her USDC moves into escrow inside `Fund`. She has no shares yet.
2. The NAV agent posts today's NAV, say $1.00. The fund's real assets (T-bills) live off-chain, so a trusted role reports their value.
3. The transfer agent calls `process([id])`. `Fund` mints `1000 / 1.00 = 1000` shares to Alice. Her USDC is now fund money.

A redemption is the same in reverse. Shares go into escrow, and at the next NAV they are burned and paid out as `shares × NAV` in USDC.

If the fund earns interest, the NAV rises. Run the demo to see it: 1,000 USDC buys 1,000 shares at $1.00, the NAV moves to $1.01, and 900 of those shares redeem for 909 USDC.

## Design decisions

**The rules live in one function.** OpenZeppelin v5 routes every balance change (mint, burn, `transfer`, `transferFrom`) through `_update(from, to, amount)`. `FundToken` overrides only that function. Shares can't reach an unapproved wallet through a DEX router, an approval, or anything else, because every path ends there.

**Forward pricing instead of a cutoff time.** Traditional funds take orders until a daily cutoff and fill them at that day's NAV, which nobody knows yet when they place the order. Without that, someone could watch bond prices move, realize the next NAV will be higher, and buy at the old price at the expense of existing holders. `Fund.process` enforces the same idea directly: a request can only fill at a NAV posted *after* the request was made. That avoids timezone and calendar logic.

**Requests and escrow, not instant swaps.** Requests are what make forward pricing possible, since a request waits for the next NAV. Escrow means a pending request can be cancelled and the investor gets back exactly what they put in. Escrowed USDC is tracked separately (`pendingSubscriptionUsdc`) and is excluded from what the admin can sweep or what redemptions can be paid from.

**NAV guardrails.** The NAV is the single most sensitive input, so it has several checks:
- Each update can move the NAV by at most `maxDeviationBps` (2% by default).
- Updates need at least `minNavUpdateInterval` between them, so a compromised key can't take ten 2% steps in one block.
- If the NAV is older than `maxNavAge`, `process` refuses to run.
- A real move larger than the cap goes through `adminSetNav`. With the timelock in place, that override is visible a day before it happens.

**Rounding always favors the fund.** Both directions round down: you get slightly fewer shares, then slightly less USDC. If either direction rounded up, someone could loop tiny subscribe/redeem cycles and slowly drain other holders. Fuzz tests check that a round trip never returns more than went in, and loses at most 0.000001 USDC.

**Roles are split.** No single operational key can both set a price and trade at it.

| Role | Contract | Can | Can't |
|---|---|---|---|
| Compliance | Registry | approve, renew, revoke investors | move shares or money |
| NAV agent | Fund | post NAV within bounds | settle orders |
| Transfer agent | Fund | settle or reject requests | set the price |
| Token agent | Token | freeze wallets, forced transfer | mint, or send shares to unapproved wallets |
| Pauser | Fund, Token | stop activity | move anything |
| Admin | all | configure, grant roles, override NAV, sweep cash to custodian | mint shares (only the Fund contract can) |

**Forced transfer exists, but it has limits.** A regulated issuer has to be able to move shares without the holder's signature, for lost keys, a court order, or an estate. `forcedTransfer` skips every check on the sender (frozen, expired, paused) but still requires the receiver to be approved and unfrozen. It can't be used to put shares in an unapproved wallet.

**Revoking approval doesn't confiscate.** If an investor's approval expires or is revoked, their shares stay where they are but can't move. The invariant tests reflect this: the property is "unapproved wallets never *receive* shares", not "never *hold*" them.

**Pausing doesn't trap money.** A pause stops new requests and settlement. `cancel` still works, so investors can always pull their escrow back out.

## Running it

You need [Foundry](https://book.getfoundry.sh/getting-started/installation).

```sh
git clone --recursive https://github.com/axlolo/Crypto-Fund.git
cd Crypto-Fund
forge test
```

For longer fuzz and invariant runs (10,000 fuzz runs per test):

```sh
FOUNDRY_PROFILE=deep forge test
```

### Local demo

In one terminal:

```sh
anvil
```

In another, deploy with anvil's first dev key and run the walkthrough:

```sh
forge script script/Deploy.s.sol --rpc-url localhost --broadcast \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
./script/demo.sh
```

The demo uses `cast` to act out each role. For steps that are supposed to fail, it simulates the call and prints the decoded error:

```
== 3. The transfer agent tries to fill it at the NAV that was already public.
   Forward pricing: an order only fills at a NAV struck after it was placed.
   reverted: NavNotAfterRequest(0)

== 5. Alice tries to send 100 shares to Bob.
   reverted: NotVerified(0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC)
   Compliance onboards Bob, and the same transfer goes through.

== 6. The fund's T-bills earn 1%. Interest comes back and the NAV goes up.
   A fat-fingered 5% jump is rejected by the deviation check:
   reverted: NavChangeTooLarge(1000000000000000000 [1e18], 1050000000000000000 [1.05e18])
   NAV: $1.0000 -> $1.0100

== 7. Alice redeems 900 shares. They're escrowed, then burned at the next NAV.
   Paid out 909 USDC for 900 shares at $1.0100
```

## Tests

| File | What it covers |
|---|---|
| `test/InvestorRegistry.t.sol` | approval, expiry, revocation, role checks |
| `test/FundToken.t.sol` | every transfer rule: unapproved, expired, revoked, frozen, paused; forced transfer limits |
| `test/Fund.t.sol` | subscribe/redeem lifecycle, forward pricing, stale NAV, cancel/reject, deposit cap, escrow protection, liquidity |
| `test/Nav.t.sol` | deviation bounds at the exact edges, update interval, staleness, admin override |
| `test/Access.t.sol` | every privileged function called without its role; separation of duties |
| `test/Timelock.t.sol` | admin behind a timelock; pause and NAV posting stay fast |
| `test/FundMath.fuzz.t.sol` | rounding never favors the investor; splitting orders doesn't help; deviation check matches an independent formula |
| `test/invariant/` | random sequences of subscribe, redeem, cancel, reject, process, NAV updates, freezes, revocations, sweeps and time jumps |

The invariants checked after every random sequence:

- total supply equals the sum of all balances
- a never-approved wallet never holds shares, and no transfer ever succeeds into an ineligible wallet
- USDC in the contract always covers pending subscriptions
- shares in escrow always equal pending redemptions
- the contract's running totals match a recount of the request log

To make sure the invariant suite actually catches bugs, I broke the code on purpose twice: once letting `availableLiquidity` include escrowed USDC, and once removing the receiver check in `_update`. The suite failed both times.

## Deploying to Base Sepolia

```sh
cp .env.example .env          # fill in the RPC URL and an Etherscan API key
source .env
cast wallet import deployer --interactive    # encrypted keystore, no raw keys in files

forge script script/Deploy.s.sol --rpc-url base_sepolia --broadcast --verify \
  --account deployer --sender <deployer address>
```

This writes the addresses to `deployments/84532.json`. NAV updates are limited to one per hour by default. If you plan to run the demo on testnet, add `MIN_NAV_INTERVAL=30` to the deploy command so it doesn't take hours.

To put the admin role behind a timelock owned by a Safe multisig:

```sh
OWNER=<safe address> TIMELOCK_DELAY=86400 \
forge script script/HandOverAdmin.s.sol --rpc-url base_sepolia --broadcast --verify \
  --account deployer --sender <deployer address>
```

To run the demo against the testnet, give it three funded test wallets:

```sh
RPC_URL=$BASE_SEPOLIA_RPC_URL OPS_KEY=... ALICE_KEY=... BOB_KEY=... ./script/demo.sh
```

### Deployments

Base Sepolia (chain 84532). Source is verified on Basescan, and the demo above has been run against this deployment, so the Fund's transaction history shows a full subscribe, NAV update and redeem cycle.

| Contract | Address |
|---|---|
| Fund | [`0x623FFE7082e530267d88D78A58C70Afdb422a8E4`](https://sepolia.basescan.org/address/0x623FFE7082e530267d88D78A58C70Afdb422a8E4) |
| FundToken (dMMF) | [`0x59D041D32E594Df7D1746E0D6CF7382Ed1a7a805`](https://sepolia.basescan.org/address/0x59D041D32E594Df7D1746E0D6CF7382Ed1a7a805) |
| InvestorRegistry | [`0x40D2E1D41Ee26b937218a1D2B37830CB9304bD20`](https://sepolia.basescan.org/address/0x40D2E1D41Ee26b937218a1D2B37830CB9304bD20) |
| MockUSDC | [`0xE935D14C9F926BE769cEB805EE47a32dF050f091`](https://sepolia.basescan.org/address/0xE935D14C9F926BE769cEB805EE47a32dF050f091) |

On this testnet deployment one operator wallet holds every role and NAV updates are allowed every 30 seconds, both to keep the demo short. The full list of role holders is in `deployments/84532.json`.

### Capped mainnet demo

`Fund` takes an immutable `depositCap`, so a mainnet instance can be limited to a few dollars with no way to raise it later. For a $20 cap on Base with real USDC:

```sh
DEPOSIT_CAP=20000000 DEPLOY_MOCK_USDC=false USDC=<Base USDC address> \
forge script script/Deploy.s.sol --rpc-url base --broadcast --verify --account deployer --sender <address>
```

Only wallets I control would ever be approved. It is a demo, not an investment product.

## Repository layout

```
src/
  InvestorRegistry.sol    allowlist
  FundToken.sol           restricted ERC-20
  Fund.sol                NAV, requests, settlement
  mocks/MockUSDC.sol
script/
  Deploy.s.sol            deploy + wire roles, writes deployments/<chainid>.json
  HandOverAdmin.s.sol     move admin to a TimelockController
  demo.sh                 narrated walkthrough using cast
test/                     unit, fuzz and invariant tests
docs/
  THREAT_MODEL.md
  WRITEUP.md              on-chain compliance, composability, 24/7 settlement, production gap
```

## Further reading

- [ERC-3643 (T-REX)](https://eips.ethereum.org/EIPS/eip-3643), the standard this borrows its vocabulary from: identity registry, agent, freeze, forced transfer. This project is much smaller and doesn't implement the interface.
- [OpenZeppelin Contracts v5](https://docs.openzeppelin.com/contracts/5.x/) for `ERC20`, `AccessControl` and `TimelockController`.
- [Foundry invariant testing](https://book.getfoundry.sh/forge/invariant-testing).

## License

MIT
