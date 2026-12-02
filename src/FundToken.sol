// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {InvestorRegistry} from "./InvestorRegistry.sol";

/// @title FundToken
/// @notice Shares in the fund. A standard ERC-20 with one big difference: every
///         balance change is checked against the investor registry, so shares can
///         only ever move between approved, unfrozen wallets.
///
/// @dev Where the rules live: OpenZeppelin v5 sends every mint, burn and transfer
///      through a single internal function, `_update(from, to, value)`. Overriding
///      that one function is enough to enforce the rules everywhere. There's no way
///      around it via `transferFrom`, a DEX router, or anything else, because they
///      all end up in `_update`.
///
///      Roles:
///        FUND_ROLE   - mint and burn. Granted only to the Fund contract, so no person
///                      can create shares without USDC going in.
///        AGENT_ROLE  - freeze wallets and force transfers (the "transfer agent" or
///                      "issuer agent" in ERC-3643 terms).
///        PAUSER_ROLE - emergency stop for all share movements.
contract FundToken is ERC20, AccessControl, Pausable {
    bytes32 public constant FUND_ROLE = keccak256("FUND_ROLE");
    bytes32 public constant AGENT_ROLE = keccak256("AGENT_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    InvestorRegistry public immutable registry;

    mapping(address => bool) public frozen;

    event Frozen(address indexed account, bool isFrozen);
    event ForcedTransfer(address indexed from, address indexed to, uint256 amount, bytes32 reason);

    error NotVerified(address account);
    error AccountFrozen(address account);
    error ZeroAddress();

    constructor(string memory name_, string memory symbol_, InvestorRegistry registry_, address admin)
        ERC20(name_, symbol_)
    {
        if (address(registry_) == address(0) || admin == address(0)) revert ZeroAddress();
        registry = registry_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ---------------------------------------------------------------------
    // Fund operations
    // ---------------------------------------------------------------------

    /// @notice Create new shares. Called by the Fund when it settles a subscription.
    function mint(address to, uint256 amount) external onlyRole(FUND_ROLE) {
        _mint(to, amount);
    }

    /// @notice Destroy shares held by the caller. The Fund calls this to retire shares
    ///         it holds in escrow for a redemption.
    /// @dev This deliberately burns from msg.sender only. If the Fund could burn from any
    ///      address, a bug in the Fund would put every investor's balance at risk.
    function burn(uint256 amount) external onlyRole(FUND_ROLE) {
        _burn(msg.sender, amount);
    }

    // ---------------------------------------------------------------------
    // Agent controls
    // ---------------------------------------------------------------------

    /// @notice Freeze or unfreeze a wallet. A frozen wallet can't send or receive shares.
    /// @dev Use cases: a court order, a sanctions hit, or a wallet reported as compromised.
    function setFrozen(address account, bool isFrozen) external onlyRole(AGENT_ROLE) {
        frozen[account] = isFrozen;
        emit Frozen(account, isFrozen);
    }

    /// @notice Move shares without the owner's signature.
    /// @dev This is what makes a regulated token different from a normal one. If an
    ///      investor loses their keys, dies, or a court orders a transfer, the issuer
    ///      has to be able to move the shares. Traditional transfer agents can do this
    ///      in their own ledger; on-chain it has to be an explicit function.
    ///
    ///      The sender side is not checked: the point is to move shares out of a
    ///      frozen, expired or lost wallet. It also works while paused. The receiver
    ///      must still be verified and unfrozen, because a forced transfer should never
    ///      be a way to hand shares to someone who isn't allowed to hold them.
    ///
    ///      Calling `ERC20._update` directly skips this contract's override (and its
    ///      sender checks) while still doing the normal balance bookkeeping.
    function forcedTransfer(address from, address to, uint256 amount, bytes32 reason)
        external
        onlyRole(AGENT_ROLE)
    {
        if (from == address(0) || to == address(0)) revert ZeroAddress();
        _requireEligible(to);
        ERC20._update(from, to, amount);
        emit ForcedTransfer(from, to, amount, reason);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // ---------------------------------------------------------------------
    // Transfer rules
    // ---------------------------------------------------------------------

    /// @dev On a mint `from` is address(0); on a burn `to` is address(0). Only the real
    ///      parties are checked.
    function _update(address from, address to, uint256 value) internal override {
        _requireNotPaused();
        if (from != address(0)) _requireEligible(from);
        if (to != address(0)) _requireEligible(to);
        super._update(from, to, value);
    }

    function _requireEligible(address account) internal view {
        if (!registry.isVerified(account)) revert NotVerified(account);
        if (frozen[account]) revert AccountFrozen(account);
    }
}
