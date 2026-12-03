// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @custom:member netAmount The cumulative post-fee net outflow amount backed by this unlock day's held fees, as a
/// fixed point number with the same number of decimals as the token's accounting context.
/// @custom:member feeAmount The exact cumulative fee amount withheld and locked in this unlock day's bucket, as a fixed
/// point number with the same number of decimals as the token's accounting context.
/// @custom:member nextDay The next unlock day in the singly linked held-fee queue, or 0 if this bucket is the tail.
/// @custom:member beneficiary The address that receives fee-project tokens when this bucket's fees are processed.
struct JBHeldFeeBucket {
    uint112 netAmount;
    uint112 feeAmount;
    uint32 nextDay;
    address beneficiary;
}
