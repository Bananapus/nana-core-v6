// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Bitmask constants for one-way project seals stored in `JBRulesets.sealedFlagsOf`.
/// @dev Metadata flag constants occupy the exact same bit positions (bits 68 through 76) as in
/// `JBRulesetMetadataResolver`, allowing `JBRulesets` to reject conflicting queued rulesets and clear sealed bits on
/// read with single bitwise operations and no shifting. `QUEUE_RULESETS` occupies bit 0 outside the metadata flag
/// range.
library JBSealedFlags {
    /// @notice Seals `allowAddAccountingContext` to false (metadata bit 75).
    uint256 public constant ALLOW_ADD_ACCOUNTING_CONTEXT = 1 << 75;

    /// @notice Seals `allowAddPriceFeed` to false (metadata bit 76).
    uint256 public constant ALLOW_ADD_PRICE_FEED = 1 << 76;

    /// @notice Seals `allowOwnerMinting` to false (metadata bit 70).
    uint256 public constant ALLOW_OWNER_MINTING = 1 << 70;

    /// @notice Seals `allowSetController` to false (metadata bit 74).
    uint256 public constant ALLOW_SET_CONTROLLER = 1 << 74;

    /// @notice Seals `allowSetCustomToken` to false (metadata bit 71).
    uint256 public constant ALLOW_SET_CUSTOM_TOKEN = 1 << 71;

    /// @notice Seals `allowSetTerminals` to false (metadata bit 73).
    uint256 public constant ALLOW_SET_TERMINALS = 1 << 73;

    /// @notice Seals `allowTerminalMigration` to false (metadata bit 72).
    uint256 public constant ALLOW_TERMINAL_MIGRATION = 1 << 72;

    /// @notice Bitwise OR of all sealable ruleset metadata flags (bits 68 through 76).
    uint256 public constant METADATA_FLAGS_MASK = PAUSE_PAY | PAUSE_CREDIT_TRANSFERS | ALLOW_OWNER_MINTING
        | ALLOW_SET_CUSTOM_TOKEN | ALLOW_TERMINAL_MIGRATION | ALLOW_SET_TERMINALS | ALLOW_SET_CONTROLLER
        | ALLOW_ADD_ACCOUNTING_CONTEXT | ALLOW_ADD_PRICE_FEED;

    /// @notice Seals `pauseCreditTransfers` to false (metadata bit 69).
    uint256 public constant PAUSE_CREDIT_TRANSFERS = 1 << 69;

    /// @notice Seals `pausePay` to false (metadata bit 68).
    uint256 public constant PAUSE_PAY = 1 << 68;

    /// @notice Permanently blocks queueing any new rulesets in `JBRulesets` (bit 0).
    uint256 public constant QUEUE_RULESETS = 1 << 0;

    /// @notice Bitwise OR of all valid seal bits accepted by `JBRulesets.sealFlagsOf`.
    uint256 public constant VALID_MASK = METADATA_FLAGS_MASK | QUEUE_RULESETS;
}
