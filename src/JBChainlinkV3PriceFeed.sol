// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

import {IJBPriceFeed} from "./interfaces/IJBPriceFeed.sol";
import {JBFixedPointNumber} from "./libraries/JBFixedPointNumber.sol";

/// @notice A price feed adapter that reads from a Chainlink V3 aggregator. Returns `0` (unavailable) if the price is
/// stale (older than `THRESHOLD` seconds), non-positive, or from an incomplete round — letting `JBPrices` fall through
/// to configured backup feeds deterministically while still failing closed on reverts. Used by `JBPrices` to convert
/// between currencies (e.g. ETH/USD).
contract JBChainlinkV3PriceFeed is IJBPriceFeed {
    // A library that provides utility for fixed point numbers.
    using JBFixedPointNumber for uint256;

    //*********************************************************************//
    // --------------- public immutable stored properties ---------------- //
    //*********************************************************************//

    /// @notice The Chainlink feed that prices are reported from.
    AggregatorV3Interface public immutable FEED;

    /// @notice How many seconds old a Chainlink price update is allowed to be before considered "stale".
    uint256 public immutable THRESHOLD;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param feed The Chainlink feed to report prices from.
    /// @param threshold How many seconds old a price update may be.
    constructor(AggregatorV3Interface feed, uint256 threshold) {
        FEED = feed;
        THRESHOLD = threshold;
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice Gets the current price (per 1 unit) from the feed, or `0` if the feed data is incomplete, stale, or
    /// non-positive.
    /// @param decimals The number of decimals the return value should use.
    /// @return The current unit price from the feed, as a fixed point number with the specified number of decimals, or
    /// `0` if unavailable.
    function currentUnitPrice(uint256 decimals) public view virtual override returns (uint256) {
        // Get the latest round information from the feed.
        (uint80 roundId, int256 price,, uint256 updatedAt, uint80 answeredInRound) = FEED.latestRoundData();

        // Return 0 (unavailable) if the round is incomplete, stale, or non-positive so `JBPrices` can fall through to
        // backup feeds deterministically without relying on revert catching.
        // forge-lint: disable-next-line(block-timestamp)
        if (
            updatedAt == 0 || answeredInRound < roundId || price <= 0
                || (block.timestamp > updatedAt && block.timestamp - updatedAt > THRESHOLD)
        ) {
            return 0;
        }

        // Get a reference to the number of decimals the feed uses.
        uint256 feedDecimals = FEED.decimals();

        // Return the price, adjusted to the specified number of decimals.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(price).adjustDecimals({decimals: feedDecimals, targetDecimals: decimals});
    }
}
