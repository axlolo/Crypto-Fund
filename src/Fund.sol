// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {InvestorRegistry} from "./InvestorRegistry.sol";
import {FundToken} from "./FundToken.sol";

/// @title Fund
/// @notice Subscriptions and redemptions for a money-market-style fund, priced at a
///         published NAV (net asset value per share).
///
///         How a subscription works:
///           1. Investor calls `requestSubscribe(usdc)`. The USDC goes into escrow here.
///           2. The NAV agent posts a new NAV (struck off-chain from the real portfolio).
///           3. The transfer agent calls `process([id])`. Shares are minted at that NAV.
///         Redemptions are the same in reverse: shares go into escrow, then get burned
///         and paid out in USDC at the next NAV.
///
/// @dev Why requests instead of instant swaps? A fund's assets (T-bills, repo) live
///      off-chain and are valued once or a few times a day. If anyone could mint at the
///      last posted NAV, they could watch the bond market move, see that the next NAV
///      will be higher, and buy in at the old, stale price at the expense of existing
///      holders. Traditional funds prevent this with a daily cutoff and "forward
///      pricing": orders received before 4pm fill at the 4pm NAV, which nobody knows yet
///      when they place the order. `process` enforces the same rule on-chain: a request
///      can only fill at a NAV posted *after* the request was made.
///
///      Units: USDC has 6 decimals, shares have 18, NAV is USD per share with 18
///      decimals (1.00 USD = 1e18).
contract Fund is AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant NAV_ROLE = keccak256("NAV_ROLE");
    bytes32 public constant TRANSFER_AGENT_ROLE = keccak256("TRANSFER_AGENT_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    uint256 private constant BPS = 10_000;
    // shares (18 dec) * nav (18 dec) / 1e30 = USDC (6 dec)
    uint256 private constant SHARES_X_NAV_TO_USDC = 1e30;

    IERC20 public immutable usdc;
    FundToken public immutable shares;
    InvestorRegistry public immutable registry;

    /// @notice Lifetime cap on USDC subscribed. Immutable on purpose: for a mainnet demo
    ///         there must be no admin function that can raise it later.
    uint256 public immutable depositCap;

    // ---------------------------------------------------------------------
    // NAV state
    // ---------------------------------------------------------------------

    uint256 public nav;
    uint64 public navUpdatedAt;

    /// Largest move a single `postNav` may make, in basis points. A money market fund's
    /// NAV barely moves, so a big jump is far more likely to be a fat finger or a
    /// compromised key than a real price change.
    uint16 public maxDeviationBps;
    /// NAV older than this is stale and blocks processing. Better to stop than to keep
    /// filling orders at a price that may no longer be true.
    uint32 public maxNavAge;
    /// Minimum seconds between `postNav` calls. Without this, a compromised NAV key could
    /// get around the deviation cap with many small steps in one block.
    uint32 public minNavUpdateInterval;

    // ---------------------------------------------------------------------
    // Requests
    // ---------------------------------------------------------------------

    enum Kind {
        Subscribe,
        Redeem
    }

    enum Status {
        Pending,
        Processed,
        Cancelled,
        Rejected
    }

    struct Request {
        address investor;
        Kind kind;
        Status status;
        uint64 createdAt;
        uint256 amount; // USDC in for a subscription, shares in for a redemption
        uint256 settled; // shares out for a subscription, USDC out for a redemption
    }

    Request[] private _requests;

    uint256 public minSubscription;
    uint256 public totalSubscribed;

    /// USDC sitting in escrow for subscriptions that haven't been processed. This money
    /// still belongs to the investors and must never be swept or used for redemptions.
    uint256 public pendingSubscriptionUsdc;
    /// Shares sitting in escrow for redemptions that haven't been processed.
    uint256 public pendingRedemptionShares;

    /// Where invested cash goes. Stands in for the custodian/broker that buys T-bills.
    address public custodian;

    // ---------------------------------------------------------------------
    // Events and errors
    // ---------------------------------------------------------------------

    event NavPosted(uint256 oldNav, uint256 newNav, uint64 timestamp, bool adminOverride);
    event NavConfigSet(uint16 maxDeviationBps, uint32 maxNavAge, uint32 minNavUpdateInterval);
    event Requested(uint256 indexed id, address indexed investor, Kind kind, uint256 amount);
    event Processed(
        uint256 indexed id, address indexed investor, Kind kind, uint256 amount, uint256 settled, uint256 nav
    );
    event Cancelled(uint256 indexed id);
    event Rejected(uint256 indexed id, bytes32 reason);
    event CustodianSet(address custodian);
    event SweptToCustodian(address indexed custodian, uint256 amount);
    event MinSubscriptionSet(uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error NotVerified(address account);
    error AccountFrozen(address account);
    error BelowMinimum(uint256 amount, uint256 minimum);
    error DepositCapExceeded(uint256 requested, uint256 remaining);
    error NavChangeTooLarge(uint256 oldNav, uint256 newNav);
    error NavUpdateTooSoon(uint256 nextAllowedAt);
    error NavStale(uint64 updatedAt);
    error NavNotAfterRequest(uint256 id);
    error NotPending(uint256 id);
    error NotRequestOwner(uint256 id);
    error InsufficientLiquidity(uint256 needed, uint256 available);
    error UnexpectedDecimals();

    struct NavConfig {
        uint256 initialNav;
        uint16 maxDeviationBps;
        uint32 maxNavAge;
        uint32 minNavUpdateInterval;
    }

    constructor(
        IERC20 usdc_,
        FundToken shares_,
        address admin,
        address custodian_,
        uint256 depositCap_,
        uint256 minSubscription_,
        NavConfig memory navConfig
    ) {
        if (address(usdc_) == address(0) || address(shares_) == address(0)) {
            revert ZeroAddress();
        }
        if (admin == address(0) || custodian_ == address(0)) revert ZeroAddress();
        if (IERC20Metadata(address(usdc_)).decimals() != 6) revert UnexpectedDecimals();
        if (navConfig.initialNav == 0) revert ZeroAmount();

        usdc = usdc_;
        shares = shares_;
        registry = shares_.registry();
        depositCap = depositCap_;
        minSubscription = minSubscription_;
        custodian = custodian_;

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _setNavConfig(navConfig.maxDeviationBps, navConfig.maxNavAge, navConfig.minNavUpdateInterval);
        _setNav(navConfig.initialNav, true);
    }

    // =====================================================================
    // NAV
    // =====================================================================

    /// @notice Publish a new NAV. This is the routine daily update.
    function postNav(uint256 newNav) external onlyRole(NAV_ROLE) {
        if (newNav == 0) revert ZeroAmount();

        uint256 nextAllowed = uint256(navUpdatedAt) + minNavUpdateInterval;
        if (block.timestamp < nextAllowed) revert NavUpdateTooSoon(nextAllowed);

        // |new - old| / old <= maxDeviationBps / 10_000, rearranged so there's no division.
        uint256 diff = newNav > nav ? newNav - nav : nav - newNav;
        if (diff * BPS > nav * maxDeviationBps) revert NavChangeTooLarge(nav, newNav);

        _setNav(newNav, false);
    }

    /// @notice Escape hatch for a NAV move larger than the deviation cap allows, for
    ///         example after a long market closure or a credit event.
    /// @dev Only the admin can do this. In the timelocked setup (see
    ///      script/HandOverAdmin.s.sol) it goes through a delay, so investors can see an
    ///      override coming and react before it takes effect.
    function adminSetNav(uint256 newNav) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newNav == 0) revert ZeroAmount();
        _setNav(newNav, true);
    }

    function setNavConfig(uint16 maxDeviationBps_, uint32 maxNavAge_, uint32 minNavUpdateInterval_)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        _setNavConfig(maxDeviationBps_, maxNavAge_, minNavUpdateInterval_);
    }

    function isNavStale() public view returns (bool) {
        return block.timestamp > uint256(navUpdatedAt) + maxNavAge;
    }

    // =====================================================================
    // Investor actions
    // =====================================================================

    /// @notice Put USDC into escrow and queue a subscription. Requires a prior
    ///         `usdc.approve(fund, amount)`.
    /// @return id The request id, used to process or cancel it.
    function requestSubscribe(uint256 amount) external nonReentrant whenNotPaused returns (uint256 id) {
        _requireEligible(msg.sender);
        if (amount < minSubscription || amount == 0) revert BelowMinimum(amount, minSubscription);

        uint256 remaining = depositCap - totalSubscribed;
        if (amount > remaining) revert DepositCapExceeded(amount, remaining);

        // Effects before interactions: update our books first, then move tokens.
        totalSubscribed += amount;
        pendingSubscriptionUsdc += amount;
        id = _push(Kind.Subscribe, amount);

        usdc.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Put shares into escrow and queue a redemption. Requires a prior
    ///         `shares.approve(fund, amount)`.
    /// @dev Shares are escrowed rather than burned right away, so a redemption can be
    ///      cancelled and the shares returned unchanged. The Fund is itself registered
    ///      as an approved holder so the token's rules allow this.
    function requestRedeem(uint256 shareAmount) external nonReentrant whenNotPaused returns (uint256 id) {
        if (shareAmount == 0) revert ZeroAmount();
        _requireEligible(msg.sender);

        pendingRedemptionShares += shareAmount;
        id = _push(Kind.Redeem, shareAmount);

        IERC20(address(shares)).safeTransferFrom(msg.sender, address(this), shareAmount);
    }

    /// @notice Withdraw a request that hasn't been processed yet.
    /// @dev Works while paused on purpose. Pausing should freeze new activity, not lock
    ///      investors' money in escrow.
    function cancel(uint256 id) external nonReentrant {
        Request storage r = _pending(id);
        if (r.investor != msg.sender) revert NotRequestOwner(id);
        r.status = Status.Cancelled;
        emit Cancelled(id);
        _refund(r);
    }

    // =====================================================================
    // Transfer agent
    // =====================================================================

    /// @notice Settle a batch of pending requests at the current NAV.
    /// @dev The transfer agent picks ids rather than draining a strict FIFO queue. If one
    ///      request can't be filled (say the investor was frozen after requesting), it
    ///      gets `reject`ed instead of blocking everything behind it.
    function process(uint256[] calldata ids)
        external
        nonReentrant
        onlyRole(TRANSFER_AGENT_ROLE)
        whenNotPaused
    {
        if (isNavStale()) revert NavStale(navUpdatedAt);

        for (uint256 i = 0; i < ids.length; i++) {
            uint256 id = ids[i];
            Request storage r = _pending(id);

            // Forward pricing: the NAV must have been struck after the order came in.
            if (navUpdatedAt <= r.createdAt) revert NavNotAfterRequest(id);

            // Re-check at settlement time. Approval may have expired, or the wallet may
            // have been frozen, while the request was waiting.
            _requireEligible(r.investor);

            r.status = Status.Processed;
            if (r.kind == Kind.Subscribe) {
                _settleSubscription(id, r);
            } else {
                _settleRedemption(id, r);
            }
        }
    }

    /// @notice Refuse a pending request and return the investor's escrow.
    function reject(uint256 id, bytes32 reason) external nonReentrant onlyRole(TRANSFER_AGENT_ROLE) {
        Request storage r = _pending(id);
        r.status = Status.Rejected;
        emit Rejected(id, reason);
        _refund(r);
    }

    // =====================================================================
    // Admin
    // =====================================================================

    /// @notice Send invested cash to the custodian, i.e. "go buy T-bills".
    /// @dev Escrowed subscription money is excluded. It isn't the fund's money yet.
    function sweepToCustodian(uint256 amount) external nonReentrant onlyRole(DEFAULT_ADMIN_ROLE) {
        uint256 available = availableLiquidity();
        if (amount > available) revert InsufficientLiquidity(amount, available);
        emit SweptToCustodian(custodian, amount);
        usdc.safeTransfer(custodian, amount);
    }

    function setCustodian(address custodian_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (custodian_ == address(0)) revert ZeroAddress();
        custodian = custodian_;
        emit CustodianSet(custodian_);
    }

    function setMinSubscription(uint256 amount) external onlyRole(DEFAULT_ADMIN_ROLE) {
        minSubscription = amount;
        emit MinSubscriptionSet(amount);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // =====================================================================
    // Views
    // =====================================================================

    /// @notice Shares minted for `usdcAmount` at the current NAV, rounded down.
    function previewSubscribe(uint256 usdcAmount) public view returns (uint256) {
        return _usdcToShares(usdcAmount, nav);
    }

    /// @notice USDC paid for `shareAmount` at the current NAV, rounded down.
    function previewRedeem(uint256 shareAmount) public view returns (uint256) {
        return _sharesToUsdc(shareAmount, nav);
    }

    /// @notice USDC held here that belongs to the fund (not escrow). This is what can pay
    ///         redemptions or be swept to the custodian.
    function availableLiquidity() public view returns (uint256) {
        return usdc.balanceOf(address(this)) - pendingSubscriptionUsdc;
    }

    function getRequest(uint256 id) external view returns (Request memory) {
        return _requests[id];
    }

    function requestCount() external view returns (uint256) {
        return _requests.length;
    }

    // =====================================================================
    // Internals
    // =====================================================================

    function _settleSubscription(uint256 id, Request storage r) private {
        uint256 shareOut = _usdcToShares(r.amount, nav);
        if (shareOut == 0) revert ZeroAmount();

        r.settled = shareOut;
        // The escrowed USDC now belongs to the fund. It stays in this contract and
        // becomes part of availableLiquidity until swept to the custodian.
        pendingSubscriptionUsdc -= r.amount;

        // The only calls before this event are view calls (registry/token checks).
        // forge-lint: disable-next-line(reentrancy-events)
        emit Processed(id, r.investor, Kind.Subscribe, r.amount, shareOut, nav);
        shares.mint(r.investor, shareOut);
    }

    function _settleRedemption(uint256 id, Request storage r) private {
        uint256 usdcOut = _sharesToUsdc(r.amount, nav);

        // Pay in full or not at all. Redemptions are never left as an IOU, so the fund's
        // USDC always covers what it owes. If cash is with the custodian, the operator
        // has to bring it back before processing.
        uint256 available = availableLiquidity();
        if (usdcOut > available) revert InsufficientLiquidity(usdcOut, available);

        r.settled = usdcOut;
        pendingRedemptionShares -= r.amount;

        // forge-lint: disable-next-line(reentrancy-events)
        emit Processed(id, r.investor, Kind.Redeem, r.amount, usdcOut, nav);
        shares.burn(r.amount);
        usdc.safeTransfer(r.investor, usdcOut);
    }

    function _refund(Request storage r) private {
        if (r.kind == Kind.Subscribe) {
            pendingSubscriptionUsdc -= r.amount;
            // Cancelled money never entered the fund, so give back the cap room too.
            totalSubscribed -= r.amount;
            usdc.safeTransfer(r.investor, r.amount);
        } else {
            pendingRedemptionShares -= r.amount;
            // Goes through the token's normal rules: if the investor has since been frozen
            // or lost approval, this reverts and the shares stay in escrow until the token
            // agent resolves it with a forced transfer.
            IERC20(address(shares)).safeTransfer(r.investor, r.amount);
        }
    }

    /// Rounding always goes against the person transacting and in favour of the fund.
    /// If it went the other way, someone could loop tiny subscribe/redeem cycles and
    /// pocket the rounding error from every other holder.
    function _usdcToShares(uint256 usdcAmount, uint256 nav_) private pure returns (uint256) {
        return Math.mulDiv(usdcAmount, SHARES_X_NAV_TO_USDC, nav_, Math.Rounding.Floor);
    }

    function _sharesToUsdc(uint256 shareAmount, uint256 nav_) private pure returns (uint256) {
        return Math.mulDiv(shareAmount, nav_, SHARES_X_NAV_TO_USDC, Math.Rounding.Floor);
    }

    function _push(Kind kind, uint256 amount) private returns (uint256 id) {
        id = _requests.length;
        _requests.push(
            Request({
                investor: msg.sender,
                kind: kind,
                status: Status.Pending,
                createdAt: _now(),
                amount: amount,
                settled: 0
            })
        );
        emit Requested(id, msg.sender, kind, amount);
    }

    function _pending(uint256 id) private view returns (Request storage r) {
        if (id >= _requests.length) revert NotPending(id);
        r = _requests[id];
        if (r.status != Status.Pending) revert NotPending(id);
    }

    function _requireEligible(address account) private view {
        if (!registry.isVerified(account)) revert NotVerified(account);
        if (shares.frozen(account)) revert AccountFrozen(account);
    }

    function _setNav(uint256 newNav, bool adminOverride) private {
        uint256 oldNav = nav;
        nav = newNav;
        navUpdatedAt = _now();
        emit NavPosted(oldNav, newNav, navUpdatedAt, adminOverride);
    }

    /// Timestamps are stored as uint64 to pack request fields into fewer storage slots.
    /// uint64 seconds runs out in about 585 billion years.
    function _now() private view returns (uint64) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(block.timestamp);
    }

    function _setNavConfig(uint16 maxDeviationBps_, uint32 maxNavAge_, uint32 minNavUpdateInterval_) private {
        maxDeviationBps = maxDeviationBps_;
        maxNavAge = maxNavAge_;
        minNavUpdateInterval = minNavUpdateInterval_;
        emit NavConfigSet(maxDeviationBps_, maxNavAge_, minNavUpdateInterval_);
    }
}
