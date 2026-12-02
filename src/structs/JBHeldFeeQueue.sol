// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @custom:member headDay The earliest unlock day currently linked in the held-fee queue, or 0 if the queue is empty.
/// @custom:member tailDay The latest unlock day currently linked in the held-fee queue, or 0 if the queue is empty.
struct JBHeldFeeQueue {
    uint32 headDay;
    uint32 tailDay;
}
