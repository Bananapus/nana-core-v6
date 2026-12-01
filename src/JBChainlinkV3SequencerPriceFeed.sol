// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AggregatorV2V3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV2V3Interface.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

import {JBChainlinkV3PriceFeed} from "./JBChainlinkV3PriceFeed.sol";

/// @notice Extends `JBChainlinkV3PriceFeed` with L2 sequencer uptime checks (for Optimism, Arbitrum, etc.). Returns
/// `0` (unavailable) if the sequencer is down or has not been back online for at least `GRACE_PERIOD_TIME` seconds —
/// letting `JBPrices` fall through to configured backup feeds deterministically while still failing closed on reverts.
contract JBChainlinkV3SequencerPriceFeed is JBChainlinkV3PriceFeed {
    //*********************************************************************//
    // --------------- public immutable stored properties ---------------- //
    //*********************************************************************//

    /// @notice How long the sequencer must be re-active in order to return a price.
    uint256 public immutable GRACE_PERIOD_TIME;

    /// @notice The Chainlink sequencer feed that prices are reported from.
    AggregatorV2V3Interface public immutable SEQUENCER_FEED;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param feed The Chainlink feed to report prices from.
    /// @param threshold How many seconds old a price update may be.
    /// @param sequencerFeed The Chainlink feed to report sequencer status.
    /// @param gracePeriod How long the sequencer should have been re-active before returning prices.
    constructor(
        AggregatorV3Interface feed,
        uint256 threshold,
        AggregatorV2V3Interface sequencerFeed,
        uint256 gracePeriod
    )
        JBChainlinkV3PriceFeed(feed, threshold)
    {
        GRACE_PERIOD_TIME = gracePeriod;
        SEQUENCER_FEED = sequencerFeed;
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice Gets the current price (per 1 unit) from the feed, or `0` if the sequencer is uninitialized, down, or
    /// still in its restart grace period.
    /// @param decimals The number of decimals the return value should use.
    /// @return The current unit price from the feed, as a fixed point number with the specified number of decimals, or
    /// `0` if unavailable.
    function currentUnitPrice(uint256 decimals) public view override returns (uint256) {
        // Fetch sequencer status.
        (, int256 answer, uint256 startedAt,,) = SEQUENCER_FEED.latestRoundData();

        // Return 0 (unavailable) if the uptime contract is uninitialized, the sequencer is down, or the restart grace
        // period has not elapsed, so `JBPrices` can fall through to backup feeds deterministically.
        // forge-lint: disable-next-line(block-timestamp)
        if (
            startedAt == 0 || answer != 0 || block.timestamp <= startedAt
                || block.timestamp - startedAt <= GRACE_PERIOD_TIME
        ) {
            return 0;
        }

        return super.currentUnitPrice(decimals);
    }
}
