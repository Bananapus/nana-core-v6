// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {mulDiv} from "@prb/math/src/Common.sol";

import {IJBFeeTerminal} from "../interfaces/IJBFeeTerminal.sol";
import {JBFee} from "../structs/JBFee.sol";
import {JBHeldFeeBucket} from "../structs/JBHeldFeeBucket.sol";
import {JBHeldFeeQueue} from "../structs/JBHeldFeeQueue.sol";
import {JBConstants} from "./JBConstants.sol";

/// @notice Day-bucketed held-fee queue operations for `JBMultiTerminal`.
/// @dev Coalesces held fees into daily unlock buckets (`currentDay + 29`, guaranteeing at least 28 full days of hold)
/// linked in chronological order, storing exact withheld fee amounts and beneficiaries per bucket. Returning held fees
/// scans only the 29-day locked window directly, keeping gas strictly O(1) regardless of historical queue depth.
library JBHeldFees {
    /// @notice Thrown when adding a held fee would overflow a `uint112` bucket accumulator.
    error JBHeldFees_OverflowAlert(uint256 value, uint256 limit);

    /// @notice Number of day boundaries added to the current UTC day when computing a held fee's unlock day.
    /// @dev Adding 29 days ensures every held fee remains locked for at least 28 full days regardless of the time of
    /// day it was recorded.
    uint32 internal constant FEE_HOLDING_DAYS = 29;

    /// @notice Records a held fee into the current day's unlock bucket, coalescing with any existing entries for that
    /// unlock day and beneficiary and linking the bucket at the queue tail if needed.
    /// @dev Returns `false` without mutating storage if the unlock day's bucket is already active for a different
    /// beneficiary so callers can settle immediately without merging or overwriting another beneficiary's claim.
    /// @param heldFeeQueueOf The terminal's per-project/token held-fee queue mapping.
    /// @param heldFeeBucketOf The terminal's per-project/token/unlock-day bucket mapping.
    /// @param projectId The ID of the project holding the fee.
    /// @param token The token the fee is held in.
    /// @param netAmount The post-fee net outflow amount backed by this held fee.
    /// @param feeAmount The exact withheld fee amount to hold.
    /// @param beneficiary The address that receives fee-project tokens when this fee is processed.
    /// @param caller The address that triggered the hold, forwarded into the `HoldFee` event.
    /// @return held Whether the fee was recorded in the unlock-day bucket (`false` on same-day beneficiary conflict).
    function hold(
        mapping(uint256 => mapping(address => JBHeldFeeQueue)) storage heldFeeQueueOf,
        mapping(uint256 => mapping(address => mapping(uint32 => JBHeldFeeBucket))) storage heldFeeBucketOf,
        uint256 projectId,
        address token,
        uint256 netAmount,
        uint256 feeAmount,
        address beneficiary,
        address caller
    )
        internal
        returns (bool held)
    {
        // Skip empty fees so zero-fee dust outflows never create bucket entries or dust liability.
        if (feeAmount == 0) return true;

        // Compute the unlock day as `currentDay + 29` to guarantee at least 28 full days of lock.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint32 unlockDay = uint32((block.timestamp / 1 days) + FEE_HOLDING_DAYS);

        // Update the unlock day's bucket in a scoped block so temporaries do not stay live across queue linking.
        {
            JBHeldFeeBucket storage bucket = heldFeeBucketOf[projectId][token][unlockDay];
            uint112 currentFeeAmount = bucket.feeAmount;

            // Do not coalesce fees belonging to different beneficiaries into the same bucket; let the caller settle
            // this fee immediately to preserve every beneficiary's exact entitlement.
            if (currentFeeAmount != 0 && bucket.beneficiary != beneficiary) return false;

            // Accumulate exact net and withheld fee amounts and guard against `uint112` truncation.
            uint256 newNetAmount = uint256(bucket.netAmount) + netAmount;
            if (newNetAmount > type(uint112).max) {
                revert JBHeldFees_OverflowAlert({value: newNetAmount, limit: type(uint112).max});
            }
            uint256 newFeeAmount = uint256(currentFeeAmount) + feeAmount;
            if (newFeeAmount > type(uint112).max) {
                revert JBHeldFees_OverflowAlert({value: newFeeAmount, limit: type(uint112).max});
            }

            // forge-lint: disable-next-line(unsafe-typecast)
            bucket.netAmount = uint112(newNetAmount);
            // forge-lint: disable-next-line(unsafe-typecast)
            bucket.feeAmount = uint112(newFeeAmount);
            if (currentFeeAmount == 0) bucket.beneficiary = beneficiary;
        }

        // Link the unlock day at the tail of the chronological queue if it is not already the tail.
        {
            JBHeldFeeQueue storage queue = heldFeeQueueOf[projectId][token];
            uint32 tailDay = queue.tailDay;
            if (tailDay == 0) {
                queue.headDay = unlockDay;
                queue.tailDay = unlockDay;
            } else if (unlockDay != tailDay) {
                heldFeeBucketOf[projectId][token][tailDay].nextDay = unlockDay;
                queue.tailDay = unlockDay;
            }
        }

        // Emit through the interface qualifier so the event topic matches what `IJBFeeTerminal` declares.
        emit IJBFeeTerminal.HoldFee({
            projectId: projectId,
            token: token,
            amount: netAmount + feeAmount,
            fee: JBConstants.STANDARD_FEE,
            beneficiary: beneficiary,
            caller: caller
        });

        return true;
    }

    /// @notice Returns locked held fees back to a project's balance based on the specified incoming amount.
    /// @dev Scans only the live 29-day locked window `[max(headDay, currentDay + 1) .. min(tailDay, currentDay + 29)]`
    /// directly by unlock day, bounding execution to at most 29 iterations regardless of how many older unlocked
    /// buckets remain queued for processing.
    /// @dev Partial refunds floor `bucket.feeAmount * leftoverAmount / bucket.netAmount`, guaranteeing cumulative
    /// refunds never exceed the exact fee withheld.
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

    /// @notice Returns live held-fee buckets found within the first `count` queued unlock-day buckets for a
    /// project/token, walking the queue from `headDay`.
    /// @dev Bounds traversal by visited nodes (`visited < count`) so linked zeroed buckets cannot cause unbounded
    /// scanning.
    /// @param heldFeeQueueOf The terminal's per-project/token held-fee queue mapping.
    /// @param heldFeeBucketOf The terminal's per-project/token/unlock-day bucket mapping.
    /// @param projectId The ID of the project to read held fees for.
    /// @param token The token the fees are denominated in.
    /// @param count The maximum number of queued unlock-day buckets to inspect.
    /// @return heldFees A view-only copy of the live held-fee buckets found within the inspected prefix, in unlock-day
    /// order.
    function viewHeldFees(
        mapping(uint256 => mapping(address => JBHeldFeeQueue)) storage heldFeeQueueOf,
        mapping(uint256 => mapping(address => mapping(uint32 => JBHeldFeeBucket))) storage heldFeeBucketOf,
        uint256 projectId,
        address token,
        uint256 count
    )
        internal
        view
        returns (JBFee[] memory heldFees)
    {
        uint32 headDay = heldFeeQueueOf[projectId][token].headDay;
        if (headDay == 0 || count == 0) return new JBFee[](0);

        mapping(uint32 => JBHeldFeeBucket) storage buckets = heldFeeBucketOf[projectId][token];

        // First pass: count live (non-zero) buckets while inspecting at most `count` queued nodes so linked zeroed
        // buckets cannot cause unbounded scanning.
        uint256 matched;
        uint256 visited;
        uint32 day = headDay;
        while (day != 0 && visited < count) {
            JBHeldFeeBucket storage bucket = buckets[day];
            if (bucket.feeAmount != 0) {
                unchecked {
                    ++matched;
                }
            }
            day = bucket.nextDay;
            unchecked {
                ++visited;
            }
        }

        heldFees = new JBFee[](matched);
        if (matched == 0) return heldFees;

        // Second pass: populate `JBFee` structs in chronological unlock-day order over the same bounded prefix.
        uint256 index;
        visited = 0;
        day = headDay;
        while (day != 0 && visited < count && index < matched) {
            JBHeldFeeBucket storage bucket = buckets[day];
            uint112 bucketFee = bucket.feeAmount;
            if (bucketFee != 0) {
                heldFees[index] = JBFee({
                    amount: uint224(bucket.netAmount) + uint224(bucketFee),
                    beneficiary: bucket.beneficiary,
                    // forge-lint: disable-next-line(unsafe-typecast)
                    unlockTimestamp: uint48(uint256(day) * 1 days)
                });
                unchecked {
                    ++index;
                }
            }
            day = bucket.nextDay;
            unchecked {
                ++visited;
            }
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
            uint112 bucketFee = bucket.feeAmount;
            if (bucketFee != 0) {
                uint112 bucketNet = bucket.netAmount;

                if (leftoverAmount >= bucketNet) {
                    // Full bucket refund: return the exact withheld fee and clear the bucket while preserving
                    // `nextDay` so the linked list stays intact.
                    unchecked {
                        leftoverAmount -= bucketNet;
                        returnedFees += bucketFee;
                    }
                    bucket.netAmount = 0;
                    bucket.feeAmount = 0;
                    bucket.beneficiary = address(0);
                } else {
                    // Partial refund: return the floored proportional share of the withheld fee so cumulative refunds
                    // can never exceed `bucketFee`, and shrink both `netAmount` and `feeAmount` in place.
                    uint256 partialFee = mulDiv({x: bucketFee, y: leftoverAmount, denominator: bucketNet});
                    unchecked {
                        // `leftoverAmount < bucketNet` guarantees `partialFee < bucketFee` and no underflow.
                        // forge-lint: disable-next-line(unsafe-typecast)
                        bucket.netAmount = bucketNet - uint112(leftoverAmount);
                        // forge-lint: disable-next-line(unsafe-typecast)
                        bucket.feeAmount = bucketFee - uint112(partialFee);
                        returnedFees += partialFee;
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
        while (newHead != 0 && buckets[newHead].feeAmount == 0) {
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
