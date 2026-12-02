// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/// @title InvestorRegistry
/// @notice The fund's allowlist. This stands in for a real KYC/identity system: a
///         compliance officer records which wallets have been approved, for which
///         jurisdiction, and until when.
///
/// @dev Why this is its own contract instead of a mapping inside the token:
///      identity belongs to the investor, not to any one asset. In ERC-3643 (T-REX)
///      a single identity registry can back many tokens, so an investor who has been
///      onboarded once can hold every fund the issuer runs. Freezing is different:
///      it is an action against one asset, so it lives on FundToken.
contract InvestorRegistry is AccessControl {
    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");

    struct Investor {
        bool approved;
        // ISO 3166-1 alpha-2 country code, e.g. "US". Recorded and emitted so that
        // off-chain reporting can use it; no on-chain rule depends on it yet.
        bytes2 jurisdiction;
        // Approvals are not forever. KYC has to be refreshed periodically, so every
        // approval carries an expiry. After it passes the wallet can no longer send
        // or receive shares until compliance renews it.
        uint64 expiry;
    }

    mapping(address => Investor) private _investors;

    event InvestorSet(address indexed investor, bytes2 jurisdiction, uint64 expiry);
    event InvestorRevoked(address indexed investor);

    error ZeroAddress();
    error ExpiryNotInFuture(uint64 expiry);

    constructor(address admin) {
        if (admin == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /// @notice Approve a wallet, or update an existing approval.
    function setInvestor(address investor, bytes2 jurisdiction, uint64 expiry)
        external
        onlyRole(COMPLIANCE_ROLE)
    {
        if (investor == address(0)) revert ZeroAddress();
        if (expiry <= block.timestamp) revert ExpiryNotInFuture(expiry);

        _investors[investor] = Investor({approved: true, jurisdiction: jurisdiction, expiry: expiry});
        emit InvestorSet(investor, jurisdiction, expiry);
    }

    /// @notice Remove a wallet's approval immediately.
    /// @dev Revoking does not touch the wallet's existing shares. The token cannot
    ///      take them back on its own; it just stops them from moving. Getting them
    ///      out requires either re-approval or a forced transfer by the token agent.
    function revokeInvestor(address investor) external onlyRole(COMPLIANCE_ROLE) {
        delete _investors[investor];
        emit InvestorRevoked(investor);
    }

    /// @notice True if the wallet is approved and the approval has not expired.
    function isVerified(address account) public view returns (bool) {
        Investor memory inv = _investors[account];
        return inv.approved && inv.expiry > block.timestamp;
    }

    function getInvestor(address account) external view returns (Investor memory) {
        return _investors[account];
    }
}
