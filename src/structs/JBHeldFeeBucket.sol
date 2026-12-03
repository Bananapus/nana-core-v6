// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @custom:member netAmount The cumulative post-fee net outflow amount backed by this unlock day's held fees, as a
/// fixed point number with the same number of decimals as the token's accounting context.
/// @custom:member feeAmount The exact cumulative fee amount withheld and locked in this unlock day's bucket, as a fixed
/// point number with the same number of decimals as the token's accounting context.
/// @custom:member beneficiary The address that receives fee-project tokens when this bucket's fees are processed.
/// @custom:member nextDay The next unlock day in the singly linked held-fee queue, or 0 if this bucket is the tail.
struct JBHeldFeeBucket {
    uint256 netAmount;
    uint256 feeAmount;
    address beneficiary;
    uint32 nextDay;
}
