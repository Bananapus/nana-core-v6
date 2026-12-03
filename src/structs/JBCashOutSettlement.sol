// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Breakdown of a cash out's token burn, bonding-curve pricing inputs, gross reclaim, protocol fee, and net
/// beneficiary delivery.
/// @custom:member tokensToBurn The number of project tokens burned from the holder (18 decimals), decoupled from
/// `effectivePricingCount` when a data hook overrides pricing weight or prices non-fungible redemptions.
/// @custom:member effectivePricingCount The effective token count evaluated on the bonding curve (caller-supplied
/// `cashOutCount`, or the data hook's `effectiveCashOutCount` override).
/// @custom:member effectiveSupply The effective total token supply evaluated on the bonding curve (local total supply
/// with reserved tokens, or the data hook's `effectiveTotalSupply` override).
/// @custom:member reclaimAmount The gross amount of terminal tokens reclaimed from surplus before deducting the
/// protocol fee.
/// @custom:member feeAmount The protocol fee deducted from `reclaimAmount`, accounting for beneficiary feeless status,
/// cash-out tax rate, and `feeFreeSurplusOf`.
/// @custom:member deliveredOutput The net amount of terminal tokens transferred to the beneficiary after deducting
/// protocol fees (`reclaimAmount - feeAmount`), prior to any recipient-side ERC-20 transfer tax.
struct JBCashOutSettlement {
    uint256 tokensToBurn;
    uint256 effectivePricingCount;
    uint256 effectiveSupply;
    uint256 reclaimAmount;
    uint256 feeAmount;
    uint256 deliveredOutput;
}
