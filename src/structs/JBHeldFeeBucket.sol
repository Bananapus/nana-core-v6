// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @custom:member amount The cumulative gross amount of held fees unlocking on this day, as a fixed point number with
/// the same number of decimals as the token's accounting context.
/// @custom:member nextDay The next unlock day in the singly linked held-fee queue, or 0 if this bucket is the tail.
struct JBHeldFeeBucket {
    uint224 amount;
    uint32 nextDay;
}
