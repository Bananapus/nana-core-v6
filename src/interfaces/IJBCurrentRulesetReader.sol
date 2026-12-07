// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {JBRuleset} from "../structs/JBRuleset.sol";
import {JBRulesetMetadata} from "../structs/JBRulesetMetadata.sol";

/// @notice Minimal stable interface for reading a project's currently active ruleset and its decoded metadata.
/// @dev Advertised alongside `IJBController` via ERC-165 so long-lived consumers such as `JBSucker` remain
/// compatible across future `JBController` upgrades even when the full `IJBController` interface ID changes.
interface IJBCurrentRulesetReader {
    /// @notice Returns a project's currently active ruleset and its metadata.
    /// @param projectId The ID of the project to get the current ruleset of.
    /// @return ruleset The current ruleset.
    /// @return metadata The current ruleset's metadata.
    function currentRulesetOf(uint256 projectId)
        external
        view
        returns (JBRuleset memory ruleset, JBRulesetMetadata memory metadata);
}
