// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IJBFeeTerminal} from "../interfaces/IJBFeeTerminal.sol";
import {JBFee} from "../structs/JBFee.sol";
import {JBHeldFeeBucket} from "../structs/JBHeldFeeBucket.sol";
import {JBHeldFeeQueue} from "../structs/JBHeldFeeQueue.sol";
import {JBConstants} from "./JBConstants.sol";
import {JBFees} from "./JBFees.sol";

/// @notice Day-bucketed held-fee queue operations for `JBMultiTerminal`.
/// @dev Coalesces held fees into daily unlock buckets (`currentDay + 29`, guaranteeing at least 28 full days of hold)
/// linked in chronological order. Returning held fees scans only the 29-day locked window directly, keeping gas
/// strictly O(1) regardless of historical queue depth.
library JBHeldFees {
    /// @notice Thrown when adding a held fee would overflow the `uint224` bucket accumulator.
    error JBHeldFees_OverflowAlert(uint256 value, uint256 limit);

    /// @notice Number of day boundaries added to the current UTC day when computing a held fee's unlock day.
    /// @dev Adding 29 days ensures every held fee remains locked for at least 28 full days regardless of the time of
    /// day it was recorded.
    uint32 internal constant FEE_HOLDING_DAYS = 29;

    /// @notice Records a held fee into the current day's unlock bucket, coalescing with any existing entries for that
    /// unlock day and linking the bucket at the queue tail if needed.
    /// @param heldFeeQueueOf The terminal's per-project/token held-fee queue mapping.
    /// @param heldFeeBucketOf The terminal's per-project/token/unlock-day bucket mapping.
    /// @param projectId The ID of the project holding the fee.
    /// @param token The token the fee is held in.
    /// @param amount The gross amount the fee will be taken from.
    /// @param beneficiary The address emitted as the fee beneficiary in `HoldFee`.
    /// @param caller The address that triggered the hold, forwarded into the `HoldFee` event.
    function hold(
        mapping(uint256 => mapping(address => JBHeldFeeQueue)) storage heldFeeQueueOf,
        mapping(uint256 => mapping(address => mapping(uint32 => JBHeldFeeBucket))) storage heldFeeBucketOf,
        uint256 projectId,
        address token,
        uint256 amount,
        address beneficiary,
        address caller
    )
        internal
    {
        // Skip empty holds so zero-amount payouts do not link empty buckets into the queue.
        if (amount == 0) return;

        // Compute the unlock day as `currentDay + 29` to guarantee at least 28 full days of lock.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint32 unlockDay = uint32((block.timestamp / 1 days) + FEE_HOLDING_DAYS);

        // Coalesce the gross amount into the unlock day's bucket and guard against `uint224` truncation.
        JBHeldFeeBucket storage bucket = heldFeeBucketOf[projectId][token][unlockDay];
        uint256 newAmount = uint256(bucket.amount) + amount;
        if (newAmount > type(uint224).max) {
            revert JBHeldFees_OverflowAlert({value: newAmount, limit: type(uint224).max});
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        bucket.amount = uint224(newAmount);

        // Link the unlock day at the tail of the chronological queue if it is not already the tail.
        JBHeldFeeQueue storage queue = heldFeeQueueOf[projectId][token];
        uint32 tailDay = queue.tailDay;
        if (tailDay == 0) {
            queue.headDay = unlockDay;
            queue.tailDay = unlockDay;
        } else if (unlockDay != tailDay) {
            heldFeeBucketOf[projectId][token][tailDay].nextDay = unlockDay;
            queue.tailDay = unlockDay;
        }

        // Emit through the interface qualifier so the event topic matches what `IJBFeeTerminal` declares.
        emit IJBFeeTerminal.HoldFee({
            projectId: projectId,
            token: token,
            amount: amount,
            fee: JBConstants.STANDARD_FEE,
            beneficiary: beneficiary,
            caller: caller
        });
    }

    /// @notice Returns locked held fees back to a project's balance based on the specified incoming amount.
    /// @dev Scans only the live 29-day locked window `[max(headDay, currentDay + 1) .. min(tailDay, currentDay + 29)]`
    /// directly by unlock day, bounding execution to at most 29 iterations regardless of how many older unlocked
    /// buckets remain queued for processing.
    /// @dev Partial refunds use `standardFeeAmountResultingIn` so repaying a dust amount cannot both credit the
    /// payer project and leave the fee project owed the 1-unit minimum fee.
    /// @param heldFeeQueueOf The terminal's per-project/token held-fee queue mapping.
    /// @param heldFeeBucketOf The terminal's per-project/token/unlock-day bucket mapping.
    /// @param projectId The project to return held fees to.
    /// @param token The token that the held fees are in.
    /// @param amount The incoming amount available to match against held fees.
    /// @param caller The address that triggered the return, forwarded into the `ReturnHeldFees` event.
    /// @return returnedFees The total fee amount returned to the project (sum of fully and partially refunded fees).
    function returnHeldFees(
        mapping(uint256 => mapping(address => JBHeldFeeQueue)) storage heldFeeQueueOf,
        mapping(uint256 => mapping(address => mapping(uint32 => JBHeldFeeBucket))) storage heldFeeBucketOf,
        uint256 projectId,
        address token,
        uint256 amount,
        address caller
    )
        internal
        returns (uint256 returnedFees)
    {
        JBHeldFeeQueue storage queue = heldFeeQueueOf[projectId][token];
        mapping(uint32 => JBHeldFeeBucket) storage buckets = heldFeeBucketOf[projectId][token];
        uint32 headDay = queue.headDay;

        // No queued buckets — return early.
        if (headDay == 0) return 0;

        // Restrict the scan to buckets that are still locked (`unlockDay >= currentDay + 1`).
        uint32 startDay;
        uint32 endDay;
        bool queueAllLocked;
        {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint32 currentDay = uint32(block.timestamp / 1 days);
            uint32 minLockedDay = currentDay + 1;
            uint32 maxLockedDay = currentDay + FEE_HOLDING_DAYS;
            uint32 tailDay = queue.tailDay;

            startDay = headDay > minLockedDay ? headDay : minLockedDay;
            endDay = tailDay < maxLockedDay ? tailDay : maxLockedDay;
            queueAllLocked = headDay >= minLockedDay;
        }

        // Every queued bucket has already unlocked for processing, so none are refundable.
        if (startDay > endDay) return 0;

        // Walk at most 29 day slots directly by unlock day.
        uint256 leftoverAmount;
        (returnedFees, leftoverAmount) =
            _refundWindow({buckets: buckets, startDay: startDay, endDay: endDay, amount: amount});

        // If the queue contains no older unlocked buckets, trim leading zeroed buckets (at most 29) so a fully
        // refunded queue clears `headDay`/`tailDay` immediately and frees storage.
        if (queueAllLocked) _trimRefundedHead({queue: queue, buckets: buckets, headDay: headDay});

        // Emit through the interface qualifier so the event topic matches what `IJBFeeTerminal` declares.
        emit IJBFeeTerminal.ReturnHeldFees({
            projectId: projectId,
            token: token,
            amount: amount,
            returnedFees: returnedFees,
            leftoverAmount: leftoverAmount,
            caller: caller
        });
    }

    /// @notice Returns up to `count` live held-fee buckets for a project/token, walking the queue from `headDay`.
    /// @param heldFeeQueueOf The terminal's per-project/token held-fee queue mapping.
    /// @param heldFeeBucketOf The terminal's per-project/token/unlock-day bucket mapping.
    /// @param projectId The ID of the project to read held fees for.
    /// @param token The token the fees are denominated in.
    /// @param beneficiary The beneficiary address reported for each held-fee bucket.
    /// @param count The maximum number of held-fee buckets to return.
    /// @return heldFees A view-only copy of the live held-fee buckets, in unlock-day order.
    function viewHeldFees(
        mapping(uint256 => mapping(address => JBHeldFeeQueue)) storage heldFeeQueueOf,
        mapping(uint256 => mapping(address => mapping(uint32 => JBHeldFeeBucket))) storage heldFeeBucketOf,
        uint256 projectId,
        address token,
        address beneficiary,
        uint256 count
    )
        internal
        view
        returns (JBFee[] memory heldFees)
    {
        uint32 headDay = heldFeeQueueOf[projectId][token].headDay;
        if (headDay == 0 || count == 0) return new JBFee[](0);

        mapping(uint32 => JBHeldFeeBucket) storage buckets = heldFeeBucketOf[projectId][token];

        // First pass: count live (non-zero) buckets up to `count` so the return array is sized exactly.
        uint256 matched;
        uint32 day = headDay;
        while (day != 0 && matched < count) {
            JBHeldFeeBucket storage bucket = buckets[day];
            if (bucket.amount != 0) {
                unchecked {
                    ++matched;
                }
            }
            day = bucket.nextDay;
        }

        heldFees = new JBFee[](matched);
        if (matched == 0) return heldFees;

        // Second pass: populate `JBFee` structs in chronological unlock-day order.
        uint256 index;
        day = headDay;
        while (day != 0 && index < matched) {
            JBHeldFeeBucket storage bucket = buckets[day];
            uint224 bucketAmount = bucket.amount;
            if (bucketAmount != 0) {
                heldFees[index] = JBFee({
                    amount: bucketAmount,
                    beneficiary: beneficiary,
                    // forge-lint: disable-next-line(unsafe-typecast)
                    unlockTimestamp: uint48(uint256(day) * 1 days)
                });
                unchecked {
                    ++index;
                }
            }
            day = bucket.nextDay;
        }
    }

    /// @notice Refunds locked buckets across `[startDay .. endDay]` (at most 29 days).
    /// @param buckets The per-unlock-day bucket mapping for a project and token.
    /// @param startDay The first locked unlock day to inspect.
    /// @param endDay The last locked unlock day to inspect.
    /// @param amount The incoming amount available to match against locked buckets.
    /// @return returnedFees The total fee amount returned across the scanned window.
    /// @return leftoverAmount The unmatched remainder of `amount`.
    function _refundWindow(
        mapping(uint32 => JBHeldFeeBucket) storage buckets,
        uint32 startDay,
        uint32 endDay,
        uint256 amount
    )
        private
        returns (uint256 returnedFees, uint256 leftoverAmount)
    {
        leftoverAmount = amount;

        for (uint32 day = startDay; day <= endDay;) {
            if (leftoverAmount == 0) break;

            JBHeldFeeBucket storage bucket = buckets[day];
            uint224 bucketAmount = bucket.amount;
            if (bucketAmount != 0) {
                // Recompute the standard fee withheld from this bucket's gross amount.
                uint256 feeAmount = JBFees.standardFeeAmountFrom(bucketAmount);

                // The net payout amount this incoming deposit must match to fully release the bucket's fee.
                uint256 amountPaidOut;
                // `feeAmount` is 2.5% of `bucketAmount`, so `feeAmount <= bucketAmount`.
                unchecked {
                    amountPaidOut = uint256(bucketAmount) - feeAmount;
                }

                if (leftoverAmount >= amountPaidOut) {
                    // Full bucket refund: zero `amount` while preserving `nextDay` so the linked list stays intact.
                    unchecked {
                        leftoverAmount -= amountPaidOut;
                        returnedFees += feeAmount;
                    }
                    bucket.amount = 0;
                } else {
                    // Partial refund: back-calculate the fee corresponding to the refunded net amount and shrink the
                    // bucket's gross amount in place.
                    feeAmount = JBFees.standardFeeAmountResultingIn(leftoverAmount);
                    unchecked {
                        // `leftoverAmount < amountPaidOut` guarantees `leftoverAmount + feeAmount < bucketAmount`.
                        // forge-lint: disable-next-line(unsafe-typecast)
                        bucket.amount = bucketAmount - uint224(leftoverAmount + feeAmount);
                        returnedFees += feeAmount;
                    }
                    leftoverAmount = 0;
                }
            }

            unchecked {
                ++day;
            }
        }
    }

    /// @notice Advances `queue.headDay` past leading zeroed buckets when the entire queue is within the locked window.
    /// @param queue The project/token held-fee queue metadata.
    /// @param buckets The per-unlock-day bucket mapping for the project and token.
    /// @param headDay The initial `queue.headDay`.
    function _trimRefundedHead(
        JBHeldFeeQueue storage queue,
        mapping(uint32 => JBHeldFeeBucket) storage buckets,
        uint32 headDay
    )
        private
    {
        uint32 newHead = headDay;
        while (newHead != 0 && buckets[newHead].amount == 0) {
            uint32 nextDay = buckets[newHead].nextDay;
            delete buckets[newHead];
            newHead = nextDay;
        }
        if (newHead != headDay) {
            queue.headDay = newHead;
            if (newHead == 0) queue.tailDay = 0;
        }
    }
}
