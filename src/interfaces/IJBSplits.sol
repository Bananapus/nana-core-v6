// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {JBSplit} from "./../structs/JBSplit.sol";
import {JBSplitGroup} from "./../structs/JBSplitGroup.sol";

/// @notice Interface for the split storage contract. Splits define how payouts and reserved tokens are distributed —
/// each split specifies a recipient and their percentage share. Splits can be locked until a timestamp, either within
/// a specific ruleset or durably across rulesets.
interface IJBSplits {
    /// @notice A cross-ruleset durable locked split was set for a project.
    /// @param projectId The ID of the project the durable locked split was set for.
    /// @param groupId The ID of the split group.
    /// @param split The durable locked split that was set.
    /// @param caller The address that set the durable locked split.
    event SetLockedSplit(uint256 indexed projectId, uint256 indexed groupId, JBSplit split, address caller);

    /// @notice A split was set for a project.
    /// @param projectId The ID of the project the split was set for.
    /// @param rulesetId The ID of the ruleset the split is active in.
    /// @param groupId The ID of the split group.
    /// @param split The split that was set.
    /// @param caller The address that set the split.
    event SetSplit(
        uint256 indexed projectId, uint256 indexed rulesetId, uint256 indexed groupId, JBSplit split, address caller
    );

    /// @notice The ruleset ID used as a fallback when no splits are set for a specific ruleset.
    function FALLBACK_RULESET_ID() external view returns (uint256);

    /// @notice Returns the currently active cross-ruleset durable locked splits for a project and group.
    /// @param projectId The ID of the project to get the durable locked splits of.
    /// @param groupId The ID of the group to get the durable locked splits of.
    /// @return The currently active durable locked splits.
    function lockedSplitsOf(uint256 projectId, uint256 groupId) external view returns (JBSplit[] memory);

    /// @notice Returns the splits for a project, ruleset, and group.
    /// @param projectId The ID of the project to get the splits of.
    /// @param rulesetId The ID of the ruleset the splits should be active in.
    /// @param groupId The ID of the group to get the splits of.
    /// @return The splits.
    function splitsOf(uint256 projectId, uint256 rulesetId, uint256 groupId) external view returns (JBSplit[] memory);

    /// @notice Sets a project's cross-ruleset durable locked split groups.
    /// @param projectId The ID of the project to set the durable locked split groups of.
    /// @param splitGroups An array of split groups containing durable locked splits to set.
    function setLockedSplitGroupsOf(uint256 projectId, JBSplitGroup[] calldata splitGroups) external;

    /// @notice Sets a project's split groups.
    /// @param projectId The ID of the project to set the split groups of.
    /// @param rulesetId The ID of the ruleset the split groups should be active in.
    /// @param splitGroups An array of split groups to set.
    function setSplitGroupsOf(uint256 projectId, uint256 rulesetId, JBSplitGroup[] calldata splitGroups) external;
}
