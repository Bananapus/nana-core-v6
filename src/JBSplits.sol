// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {JBControlled} from "./abstract/JBControlled.sol";
import {IJBDirectory} from "./interfaces/IJBDirectory.sol";
import {IJBSplitHook} from "./interfaces/IJBSplitHook.sol";
import {IJBSplits} from "./interfaces/IJBSplits.sol";
import {JBConstants} from "./libraries/JBConstants.sol";
import {JBSplit} from "./structs/JBSplit.sol";
import {JBSplitGroup} from "./structs/JBSplitGroup.sol";

/// @notice Manages how a project distributes its payouts and reserved tokens. Each "split" specifies a recipient and
/// their share (as a fraction of 1,000,000,000). Splits can be locked until a timestamp — locked splits cannot be
/// removed or reduced until the lock expires, providing recipients with guaranteed revenue streams.
/// @dev Splits are organized by project, ruleset, and group. Ruleset 0 is the fallback used when no splits are set for
/// the active ruleset. The payout group ID is derived from the token address to distribute.
contract JBSplits is JBControlled, IJBSplits {
    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when a split passed to `setLockedSplitGroupsOf` does not have a lock timestamp in the future.
    error JBSplits_LockedSplitNotLocked(uint256 projectId, uint256 groupId, uint256 splitIndex, uint256 lockedUntil);

    /// @notice Thrown when a new set of splits omits a still-locked split from the previous set.
    error JBSplits_PreviousLockedSplitsNotIncluded(uint256 projectId, uint256 rulesetId);

    /// @notice Thrown when the splits in a group sum to more than 100%.
    error JBSplits_TotalPercentExceeds100(uint256 projectId, uint256 rulesetId, uint256 groupId, uint256 percentTotal);

    /// @notice Thrown when a split is configured with a percent of zero.
    error JBSplits_ZeroSplitPercent(uint256 projectId, uint256 rulesetId, uint256 groupId, uint256 splitIndex);

    //*********************************************************************//
    // ------------------------- public constants ------------------------ //
    //*********************************************************************//

    /// @notice The ID of the ruleset that will be checked if nothing was found in the provided rulesetId.
    uint256 public constant override FALLBACK_RULESET_ID = 0;

    //*********************************************************************//
    // --------------------- internal stored properties ------------------ //
    //*********************************************************************//

    /// @notice The number of cross-ruleset durable locked splits currently stored in a group given a project ID and
    /// group ID.
    /// @custom:param projectId The ID of the project the durable locked splits apply to.
    /// @custom:param groupId The ID of the group to count the durable locked splits of.
    mapping(uint256 projectId => mapping(uint256 groupId => uint256)) internal _lockedSplitCountOf;

    /// @notice Packed durable locked split data given the split's project and group IDs, as well as the split's index
    /// within that group.
    /// @dev `percent` in bits 0-31, `projectId` in bits 32-95, and `beneficiary` in bits 96-255.
    /// @custom:param projectId The ID of the project that the durable locked split applies to.
    /// @custom:param groupId The ID of the group the durable locked split is in.
    /// @custom:param index The durable locked split's index within the group (in the order that the splits were set).
    mapping(uint256 projectId => mapping(uint256 groupId => mapping(uint256 index => uint256))) internal
        _packedLockedSplitParts1Of;

    /// @notice More packed durable locked split data given the split's project and group IDs, as well as the split's
    /// index within that group.
    /// @dev `preferAddToBalance` in bit 0, `lockedUntil` in bits 1-48, and `hook` address in bits 49-208.
    /// @custom:param projectId The ID of the project that the durable locked split applies to.
    /// @custom:param groupId The ID of the group the durable locked split is in.
    /// @custom:param index The durable locked split's index within the group (in the order that the splits were set).
    mapping(uint256 projectId => mapping(uint256 groupId => mapping(uint256 index => uint256))) internal
        _packedLockedSplitParts2Of;

    /// @notice Packed split data given the split's project, ruleset, and group IDs, as well as the split's index within
    /// that group.
    /// @dev `percent` in bits 0-31, `projectId` in bits 32-95, and `beneficiary` in bits 96-255.
    /// @custom:param projectId The ID of the project that the split applies to.
    /// @custom:param rulesetId The ID of the ruleset that the group is in.
    /// @custom:param groupId The ID of the group the split is in.
    /// @custom:param index The split's index within the group (in the order that the split were set).
    mapping(
        uint256 projectId => mapping(uint256 rulesetId => mapping(uint256 groupId => mapping(uint256 index => uint256)))
    ) internal _packedSplitParts1Of;

    /// @notice More packed split data given the split's project, ruleset, and group IDs, as well as the split's index
    /// within that group.
    /// @dev `preferAddToBalance` in bit 0, `lockedUntil` in bits 1-48, and `hook` address in bits 49-208.
    /// @dev This packed data is often 0.
    /// @custom:param projectId The ID of the project that the ruleset applies to.
    /// @custom:param rulesetId The ID of the ruleset that the group is in.
    /// @custom:param groupId The ID of the group the split is in.
    /// @custom:param index The split's index within the group (in the order that the split were set).
    mapping(
        uint256 projectId => mapping(uint256 rulesetId => mapping(uint256 groupId => mapping(uint256 index => uint256)))
    ) internal _packedSplitParts2Of;

    /// @notice The number of splits currently stored in a group given a project ID, ruleset ID, and group ID.
    /// @custom:param projectId The ID of the project the split applies to.
    /// @custom:param rulesetId The ID of the ruleset that the group is specified within.
    /// @custom:param groupId The ID of the group to count this splits of.
    mapping(uint256 projectId => mapping(uint256 rulesetId => mapping(uint256 groupId => uint256))) internal
        _splitCountOf;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param directory A contract storing directories of terminals and controllers for each project.
    constructor(IJBDirectory directory) JBControlled(directory) {}

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Configure cross-ruleset durable locked splits for a project's split groups. Durable locked splits
    /// persist across ruleset changes until their lock expires and take strict priority over discretionary splits.
    /// @dev Only the project's controller can set durable locked splits — unless the group ID encodes `msg.sender` in
    /// its lower 160 bits with non-zero upper 96 bits, which enables self-managed splits.
    /// @dev Every split passed must have `lockedUntil > block.timestamp`. Active durable locked splits cannot be
    /// removed or reduced until their lock expires; expired durable locked splits can be dropped.
    /// @param projectId The ID of the project to set the durable locked split groups of.
    /// @param splitGroups An array of split groups containing durable locked splits to set.
    function setLockedSplitGroupsOf(uint256 projectId, JBSplitGroup[] calldata splitGroups) external override {
        // Cache whether the controller check has already passed to avoid repeated external calls.
        bool controllerChecked;

        // Set each grouped durable locked splits. Access calldata directly to avoid copying each split group to memory.
        for (uint256 i; i < splitGroups.length;) {
            controllerChecked = _authorizeSplitGroup({
                projectId: projectId, groupId: splitGroups[i].groupId, controllerChecked: controllerChecked
            });

            // Set the durable locked splits for the group.
            _setLockedSplitsOf({projectId: projectId, groupId: splitGroups[i].groupId, splits: splitGroups[i].splits});
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Configure how a project distributes funds to its split recipients. Each split group defines a list of
    /// recipients (with percentage shares) for a specific purpose (e.g. payouts in ETH, reserved token distribution).
    /// @dev Only the project's controller can set splits — unless the group ID encodes `msg.sender` in its lower 160
    /// bits with non-zero upper 96 bits, which enables self-managed splits (e.g. hooks managing their own groups).
    /// @dev Locked splits cannot be removed or reduced until their lock expires. The new groups must include all
    /// currently-locked splits.
    /// @param projectId The ID of the project to set the split groups of.
    /// @param rulesetId The ID of the ruleset the split groups should be active in. Pass 0 to set the default splits
    /// (used when no ruleset-specific splits are configured). The default's default is the project's owner.
    /// @param splitGroups An array of split groups to set.
    function setSplitGroupsOf(
        uint256 projectId,
        uint256 rulesetId,
        JBSplitGroup[] calldata splitGroups
    )
        external
        override
    {
        // Cache whether the controller check has already passed to avoid repeated external calls.
        bool controllerChecked;

        // Set each grouped splits. Access calldata directly to avoid copying each split group to memory.
        for (uint256 i; i < splitGroups.length;) {
            controllerChecked = _authorizeSplitGroup({
                projectId: projectId, groupId: splitGroups[i].groupId, controllerChecked: controllerChecked
            });

            // Set the splits for the group.
            _setSplitsOf({
                projectId: projectId,
                rulesetId: rulesetId,
                groupId: splitGroups[i].groupId,
                splits: splitGroups[i].splits
            });
            unchecked {
                ++i;
            }
        }
    }

    //*********************************************************************//
    // ------------------------- external views -------------------------- //
    //*********************************************************************//

    /// @notice Get the currently active cross-ruleset durable locked splits for a project and group.
    /// @param projectId The ID of the project to get durable locked splits for.
    /// @param groupId The split group ID (e.g. token address for payout groups, or a custom ID for reserved tokens).
    /// @return splits An array of currently active durable locked splits for the project and group.
    function lockedSplitsOf(
        uint256 projectId,
        uint256 groupId
    )
        external
        view
        override
        returns (JBSplit[] memory splits)
    {
        return _getActiveLockedStructsFor({projectId: projectId, groupId: groupId});
    }

    /// @notice Get the list of split recipients for a project's group within a given ruleset. Merges active
    /// cross-ruleset durable locked splits first, followed by discretionary splits for the ruleset (falling back to
    /// ruleset 0 if none are set for the specific ruleset) that fit within the remaining percentage budget.
    /// @param projectId The ID of the project to get splits for.
    /// @param rulesetId The ruleset to look up splits in. Falls back to ruleset 0 if none are found.
    /// @param groupId The split group ID (e.g. token address for payout groups, or a custom ID for reserved tokens).
    /// @return splits An array of all active splits for the project, ruleset, and group.
    function splitsOf(
        uint256 projectId,
        uint256 rulesetId,
        uint256 groupId
    )
        external
        view
        override
        returns (JBSplit[] memory splits)
    {
        // Fetch active cross-ruleset durable locked splits for the project and group.
        JBSplit[] memory activeLocked = _getActiveLockedStructsFor({projectId: projectId, groupId: groupId});

        // Fetch discretionary splits for the ruleset, falling back to ruleset 0 if none are configured.
        JBSplit[] memory discretionary = _getStructsFor({projectId: projectId, rulesetId: rulesetId, groupId: groupId});
        if (discretionary.length == 0 && rulesetId != FALLBACK_RULESET_ID) {
            discretionary = _getStructsFor({projectId: projectId, rulesetId: FALLBACK_RULESET_ID, groupId: groupId});
        }

        uint256 lockedCount = activeLocked.length;
        // Fast path when no durable locked splits are active.
        if (lockedCount == 0) return discretionary;

        uint256 discretionaryCount = discretionary.length;
        // Fast path when no discretionary splits are configured.
        if (discretionaryCount == 0) return activeLocked;

        // Calculate the total percentage reserved by active durable locked splits.
        uint256 lockedTotal;
        for (uint256 i; i < lockedCount;) {
            lockedTotal += activeLocked[i].percent;
            unchecked {
                ++i;
            }
        }

        // Durable locked splits take strict priority; omit any discretionary split that would push the combined total
        // above 100% so pre-queued rulesets cannot overflow distribution or block durable locked splits.
        uint256 remainingPercent = JBConstants.SPLITS_TOTAL_PERCENT - lockedTotal;
        uint256 runningDiscretionary;
        uint256 includedDiscretionaryCount;

        for (uint256 i; i < discretionaryCount;) {
            uint256 splitPercent = discretionary[i].percent;
            if (runningDiscretionary + splitPercent <= remainingPercent) {
                runningDiscretionary += splitPercent;
                unchecked {
                    ++includedDiscretionaryCount;
                }
            }
            unchecked {
                ++i;
            }
        }

        // Fast path when no discretionary split fits within the remaining budget.
        if (includedDiscretionaryCount == 0) return activeLocked;

        // Allocate the merged array with active durable locked splits first, followed by fitting discretionary splits.
        splits = new JBSplit[](lockedCount + includedDiscretionaryCount);

        for (uint256 i; i < lockedCount;) {
            splits[i] = activeLocked[i];
            unchecked {
                ++i;
            }
        }

        runningDiscretionary = 0;
        uint256 writeIndex = lockedCount;
        for (uint256 i; i < discretionaryCount;) {
            uint256 splitPercent = discretionary[i].percent;
            if (runningDiscretionary + splitPercent <= remainingPercent) {
                runningDiscretionary += splitPercent;
                splits[writeIndex] = discretionary[i];
                unchecked {
                    ++writeIndex;
                }
            }
            unchecked {
                ++i;
            }
        }
    }

    //*********************************************************************//
    // ---------------------- internal transactions ---------------------- //
    //*********************************************************************//

    /// @notice Sets the cross-ruleset durable locked splits for a group given a project and group ID.
    /// @dev Every currently active durable locked split must be preserved with matching multiplicity; expired durable
    /// locked splits can be dropped. Every split being set must have `percent > 0` and `lockedUntil > block.timestamp`,
    /// and the sum of `percent`s must not exceed 100%.
    /// @param projectId The ID of the project to set durable locked splits for.
    /// @param groupId The ID of the group to set durable locked splits within.
    /// @param splits An array of durable locked splits to set.
    function _setLockedSplitsOf(uint256 projectId, uint256 groupId, JBSplit[] memory splits) internal {
        // Get a reference to the current durable locked split structs within the project and group.
        JBSplit[] memory currentLockedSplits = _getLockedStructsFor({projectId: projectId, groupId: groupId});

        // Enforce that all currently active durable locked splits are preserved with matching multiplicity.
        _validateLockedSplitsPreserved({
            projectId: projectId, rulesetId: 0, currentSplits: currentLockedSplits, newSplits: splits
        });

        // Add up all the `percent`s to make sure their total does not exceed 100%.
        uint256 percentTotal;

        // Keep a reference to the number of splits to set.
        uint256 numberOfSplits = splits.length;

        for (uint256 i; i < numberOfSplits;) {
            // Set the split being iterated on.
            JBSplit memory split = splits[i];

            // The percent must be greater than 0.
            if (split.percent == 0) {
                revert JBSplits_ZeroSplitPercent({projectId: projectId, rulesetId: 0, groupId: groupId, splitIndex: i});
            }

            // Durable locked splits must have a lock timestamp strictly in the future.
            // forge-lint: disable-next-line(block-timestamp)
            if (split.lockedUntil <= block.timestamp) {
                revert JBSplits_LockedSplitNotLocked({
                    projectId: projectId, groupId: groupId, splitIndex: i, lockedUntil: split.lockedUntil
                });
            }

            // Add to the `percent` total.
            percentTotal += split.percent;

            // Ensure the total does not exceed 100%.
            if (percentTotal > JBConstants.SPLITS_TOTAL_PERCENT) {
                revert JBSplits_TotalPercentExceeds100({
                    projectId: projectId, rulesetId: 0, groupId: groupId, percentTotal: percentTotal
                });
            }

            // Pack and store both split parts. Because `lockedUntil > block.timestamp`, part 2 is always non-zero.
            (uint256 packedSplitParts1, uint256 packedSplitParts2) = _packSplit(split);
            _packedLockedSplitParts1Of[projectId][groupId][i] = packedSplitParts1;
            _packedLockedSplitParts2Of[projectId][groupId][i] = packedSplitParts2;

            emit SetLockedSplit({projectId: projectId, groupId: groupId, split: split, caller: msg.sender});
            unchecked {
                ++i;
            }
        }

        // Store the number of durable locked splits for the project and group.
        _lockedSplitCountOf[projectId][groupId] = numberOfSplits;

        // Clean up stale storage slots if the new split count is less than the previous count.
        // This zeroes out leftover packed data to reclaim gas via storage refunds.
        uint256 numberOfCurrentSplits = currentLockedSplits.length;
        for (uint256 i = numberOfSplits; i < numberOfCurrentSplits;) {
            delete _packedLockedSplitParts1Of[projectId][groupId][i];
            delete _packedLockedSplitParts2Of[projectId][groupId][i];
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Sets the splits for a group given a project, ruleset, and group ID.
    /// @dev The new splits must include any currently set splits that are locked.
    /// @dev The sum of the split `percent`s plus active durable locked split `percent`s within one group must not
    /// exceed 100%.
    /// @param projectId The ID of the project to set splits for.
    /// @param rulesetId The ID of the ruleset the splits should be considered active within.
    /// @param groupId The ID of the group to set the splits within.
    /// @param splits An array of splits to set.
    function _setSplitsOf(uint256 projectId, uint256 rulesetId, uint256 groupId, JBSplit[] memory splits) internal {
        // Get a reference to the current split structs within the project, ruleset, and group.
        JBSplit[] memory currentSplits = _getStructsFor({projectId: projectId, rulesetId: rulesetId, groupId: groupId});

        // Keep a reference to the current number of splits within the group.
        uint256 numberOfCurrentSplits = currentSplits.length;

        // Check to see if all locked splits are included in the array of splits which is being set.
        _validateLockedSplitsPreserved({
            projectId: projectId, rulesetId: rulesetId, currentSplits: currentSplits, newSplits: splits
        });

        // Account for active cross-ruleset durable locked splits in the combined 100% cap.
        uint256 activeLockedPercent = _activeLockedPercentOf({projectId: projectId, groupId: groupId});

        // Add up all the `percent`s to make sure the combined total is at most 100%.
        uint256 percentTotal;

        // Keep a reference to the number of splits to set.
        uint256 numberOfSplits = splits.length;

        for (uint256 i; i < numberOfSplits;) {
            // Set the split being iterated on.
            JBSplit memory split = splits[i];

            // The percent should be greater than 0.
            if (split.percent == 0) {
                revert JBSplits_ZeroSplitPercent({
                    projectId: projectId, rulesetId: rulesetId, groupId: groupId, splitIndex: i
                });
            }

            // Add to the `percent` total.
            percentTotal += split.percent;

            // Ensure the combined total with active durable locked splits does not exceed 100%.
            if (activeLockedPercent + percentTotal > JBConstants.SPLITS_TOTAL_PERCENT) {
                revert JBSplits_TotalPercentExceeds100({
                    projectId: projectId,
                    rulesetId: rulesetId,
                    groupId: groupId,
                    percentTotal: activeLockedPercent + percentTotal
                });
            }

            // Pack and store the split parts.
            (uint256 packedSplitParts1, uint256 packedSplitParts2) = _packSplit(split);
            _packedSplitParts1Of[projectId][rulesetId][groupId][i] = packedSplitParts1;

            if (packedSplitParts2 > 0) {
                _packedSplitParts2Of[projectId][rulesetId][groupId][i] = packedSplitParts2;
            } else if (_packedSplitParts2Of[projectId][rulesetId][groupId][i] > 0) {
                // If there's a value stored in the indexed position, delete it.
                delete _packedSplitParts2Of[projectId][rulesetId][groupId][i];
            }

            emit SetSplit({
                projectId: projectId, rulesetId: rulesetId, groupId: groupId, split: split, caller: msg.sender
            });
            unchecked {
                ++i;
            }
        }

        // Store the number of splits for the project, ruleset, and group.
        _splitCountOf[projectId][rulesetId][groupId] = numberOfSplits;

        // Clean up stale storage slots if the new split count is less than the previous count.
        // This zeroes out leftover packed data to reclaim gas via storage refunds.
        for (uint256 i = numberOfSplits; i < numberOfCurrentSplits;) {
            delete _packedSplitParts1Of[projectId][rulesetId][groupId][i];
            delete _packedSplitParts2Of[projectId][rulesetId][groupId][i];
            unchecked {
                ++i;
            }
        }
    }

    //*********************************************************************//
    // -------------------------- internal views ------------------------- //
    //*********************************************************************//

    /// @notice Sum the percentages of all currently active cross-ruleset durable locked splits for a project and group.
    /// @param projectId The ID of the project to sum active durable locked splits for.
    /// @param groupId The ID of the group to sum active durable locked splits for.
    /// @return percentTotal The combined percentage of active durable locked splits.
    function _activeLockedPercentOf(uint256 projectId, uint256 groupId) internal view returns (uint256 percentTotal) {
        uint256 splitCount = _lockedSplitCountOf[projectId][groupId];

        for (uint256 i; i < splitCount;) {
            JBSplit memory split = _unpackSplit({
                packedSplitPart1: _packedLockedSplitParts1Of[projectId][groupId][i],
                packedSplitPart2: _packedLockedSplitParts2Of[projectId][groupId][i]
            });

            // Only active durable locked splits count toward the 100% cap.
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < split.lockedUntil) {
                percentTotal += split.percent;
            }

            unchecked {
                ++i;
            }
        }
    }

    /// @notice Enforce split group authorization, allowing self-managed groups or the project's controller.
    /// @dev Self-auth requires the lower 160 bits of `groupId` to match `msg.sender` AND the upper 96 bits to be
    /// non-zero. Group IDs with zero upper bits are reserved for protocol use (e.g. terminal payout groups) and always
    /// require controller authorization to prevent token contracts from hijacking payouts.
    /// @param projectId The ID of the project being configured.
    /// @param groupId The split group ID being configured.
    /// @param controllerChecked Whether controller authorization has already been verified in the current call.
    /// @return Whether controller authorization has been verified after checking this group.
    function _authorizeSplitGroup(
        uint256 projectId,
        uint256 groupId,
        bool controllerChecked
    )
        internal
        view
        returns (bool)
    {
        bool isSelfManaged = groupId >> 160 != 0 && address(uint160(groupId)) == msg.sender;

        if (!isSelfManaged && !controllerChecked) {
            _onlyControllerOf(projectId);
            return true;
        }

        return controllerChecked;
    }

    /// @notice Unpack only the currently active cross-ruleset durable locked splits for a project and group.
    /// @param projectId The ID of the project the durable locked splits belong to.
    /// @param groupId The ID of the group to get active durable locked splits of.
    /// @return activeSplits The currently active durable locked split structs (`block.timestamp < lockedUntil`).
    function _getActiveLockedStructsFor(
        uint256 projectId,
        uint256 groupId
    )
        internal
        view
        returns (JBSplit[] memory activeSplits)
    {
        JBSplit[] memory lockedSplits = _getLockedStructsFor({projectId: projectId, groupId: groupId});
        uint256 lockedCount = lockedSplits.length;
        uint256 activeCount;

        // Count active durable locked splits so the returned array has exact length without empty entries.
        for (uint256 i; i < lockedCount;) {
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < lockedSplits[i].lockedUntil) {
                unchecked {
                    ++activeCount;
                }
            }
            unchecked {
                ++i;
            }
        }

        // Fast path when every stored durable locked split is active (including when empty).
        if (activeCount == lockedCount) return lockedSplits;

        // Filter out expired durable locked splits.
        activeSplits = new JBSplit[](activeCount);
        uint256 writeIndex;
        for (uint256 i; i < lockedCount;) {
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < lockedSplits[i].lockedUntil) {
                activeSplits[writeIndex] = lockedSplits[i];
                unchecked {
                    ++writeIndex;
                }
            }
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Unpack all stored cross-ruleset durable locked split structs for a project and group, including expired
    /// entries awaiting pruning.
    /// @param projectId The ID of the project the durable locked splits belong to.
    /// @param groupId The ID of the group to get the durable locked split structs of.
    /// @return splits The stored durable locked split structs, as an array of `JBSplit`s.
    function _getLockedStructsFor(uint256 projectId, uint256 groupId) internal view returns (JBSplit[] memory splits) {
        // Get a reference to the number of durable locked splits stored for the group.
        uint256 splitCount = _lockedSplitCountOf[projectId][groupId];

        // Initialize an array to be returned that has the appropriate length.
        splits = new JBSplit[](splitCount);

        // Loop through each durable locked split and unpack the values into structs.
        for (uint256 i; i < splitCount;) {
            splits[i] = _unpackSplit({
                packedSplitPart1: _packedLockedSplitParts1Of[projectId][groupId][i],
                packedSplitPart2: _packedLockedSplitParts2Of[projectId][groupId][i]
            });
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Unpack an array of `JBSplit` structs for all of the splits in a group, given project, ruleset, and group
    /// IDs.
    /// @param projectId The ID of the project the splits belong to.
    /// @param rulesetId The ID of the ruleset the group of splits should be considered active within.
    /// @param groupId The ID of the group to get the splits structs of.
    /// @return splits The split structs, as an array of `JBSplit`s.
    function _getStructsFor(
        uint256 projectId,
        uint256 rulesetId,
        uint256 groupId
    )
        internal
        view
        returns (JBSplit[] memory splits)
    {
        // Get a reference to the number of splits that need to be added to the returned array.
        uint256 splitCount = _splitCountOf[projectId][rulesetId][groupId];

        // Initialize an array to be returned that has the appropriate length.
        splits = new JBSplit[](splitCount);

        // Loop through each split and unpack the values into structs.
        for (uint256 i; i < splitCount;) {
            splits[i] = _unpackSplit({
                packedSplitPart1: _packedSplitParts1Of[projectId][rulesetId][groupId][i],
                packedSplitPart2: _packedSplitParts2Of[projectId][rulesetId][groupId][i]
            });
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Count the splits in the provided array that include the locked split.
    /// @param splits The array of splits to check within.
    /// @param lockedSplit The locked split.
    /// @return count The number of matching splits.
    function _includedLockedSplitCount(
        JBSplit[] memory splits,
        JBSplit memory lockedSplit
    )
        internal
        pure
        returns (uint256 count)
    {
        // Keep a reference to the number of splits.
        uint256 numberOfSplits = splits.length;

        for (uint256 i; i < numberOfSplits;) {
            if (_isLockedSplitIncluded({split: splits[i], lockedSplit: lockedSplit})) ++count;
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Determine if a split satisfies the locked split's immutable fields and lock length.
    /// @param split The split to check.
    /// @param lockedSplit The locked split.
    /// @return A flag indicating whether the split includes the locked split.
    function _isLockedSplitIncluded(JBSplit memory split, JBSplit memory lockedSplit) internal pure returns (bool) {
        // Allow the lock to be extended.
        return split.percent == lockedSplit.percent && split.beneficiary == lockedSplit.beneficiary
            && split.hook == lockedSplit.hook && split.projectId == lockedSplit.projectId
            && split.preferAddToBalance == lockedSplit.preferAddToBalance
            && split.lockedUntil >= lockedSplit.lockedUntil;
    }

    /// @notice Pack a `JBSplit` struct into two `uint256` storage words.
    /// @param split The split to pack.
    /// @return packedSplitPart1 `percent` in bits 0-31, `projectId` in bits 32-95, and `beneficiary` in bits 96-255.
    /// @return packedSplitPart2 `preferAddToBalance` in bit 0, `lockedUntil` in bits 1-48, and `hook` in bits 49-208.
    function _packSplit(JBSplit memory split)
        internal
        pure
        returns (uint256 packedSplitPart1, uint256 packedSplitPart2)
    {
        // Pack `percent` in bits 0-31.
        packedSplitPart1 = split.percent;
        // Pack `projectId` in bits 32-95.
        packedSplitPart1 |= uint256(split.projectId) << 32;
        // Pack `beneficiary` in bits 96-255.
        packedSplitPart1 |= uint256(uint160(address(split.beneficiary))) << 96;

        // If there's data to store in the second packed split part, pack it.
        if (split.preferAddToBalance || split.lockedUntil > 0 || split.hook != IJBSplitHook(address(0))) {
            // Pack `preferAddToBalance` in bit 0.
            packedSplitPart2 = split.preferAddToBalance ? 1 : 0;
            // Pack `lockedUntil` in bits 1-48.
            packedSplitPart2 |= uint256(split.lockedUntil) << 1;
            // Pack `hook` in bits 49-208.
            packedSplitPart2 |= uint256(uint160(address(split.hook))) << 49;
        }
    }

    /// @notice Unpack two `uint256` storage words into a `JBSplit` struct.
    /// @param packedSplitPart1 `percent` in bits 0-31, `projectId` in bits 32-95, and `beneficiary` in bits 96-255.
    /// @param packedSplitPart2 `preferAddToBalance` in bit 0, `lockedUntil` in bits 1-48, and `hook` in bits 49-208.
    /// @return split The unpacked split struct.
    function _unpackSplit(
        uint256 packedSplitPart1,
        uint256 packedSplitPart2
    )
        internal
        pure
        returns (JBSplit memory split)
    {
        // `percent` in bits 0-31.
        // forge-lint: disable-next-line(unsafe-typecast)
        split.percent = uint32(packedSplitPart1);
        // `projectId` in bits 32-95.
        // forge-lint: disable-next-line(unsafe-typecast)
        split.projectId = uint64(packedSplitPart1 >> 32);
        // `beneficiary` in bits 96-255.
        // forge-lint: disable-next-line(unsafe-typecast)
        split.beneficiary = payable(address(uint160(packedSplitPart1 >> 96)));

        // If there's anything in the second word, unpack it.
        if (packedSplitPart2 > 0) {
            // `preferAddToBalance` in bit 0.
            split.preferAddToBalance = packedSplitPart2 & 1 == 1;
            // `lockedUntil` in bits 1-48.
            // forge-lint: disable-next-line(unsafe-typecast)
            split.lockedUntil = uint48(packedSplitPart2 >> 1);
            // `hook` in bits 49-208.
            // forge-lint: disable-next-line(unsafe-typecast)
            split.hook = IJBSplitHook(address(uint160(packedSplitPart2 >> 49)));
        }
    }

    /// @notice Verify that all currently locked splits in `currentSplits` are preserved in `newSplits` with matching
    /// multiplicity.
    /// @dev Duplicate locked splits must be preserved with the same multiplicity. Otherwise a table with two identical
    /// locked splits could be collapsed into one matching split and one unrelated split while each existing split sees
    /// the same new match.
    /// @param projectId The ID of the project whose splits are being updated.
    /// @param rulesetId The ID of the ruleset being updated, or 0 for cross-ruleset durable locked splits.
    /// @param currentSplits The currently stored splits to check for active locks.
    /// @param newSplits The replacement splits that must preserve all active locks.
    function _validateLockedSplitsPreserved(
        uint256 projectId,
        uint256 rulesetId,
        JBSplit[] memory currentSplits,
        JBSplit[] memory newSplits
    )
        internal
        view
    {
        uint256 numberOfCurrentSplits = currentSplits.length;

        for (uint256 i; i < numberOfCurrentSplits;) {
            // If not locked, continue.
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < currentSplits[i].lockedUntil) {
                uint256 requiredCount;
                for (uint256 j; j < numberOfCurrentSplits;) {
                    if (
                        // forge-lint: disable-next-line(block-timestamp)
                        block.timestamp < currentSplits[j].lockedUntil
                            && _isLockedSplitIncluded({split: currentSplits[j], lockedSplit: currentSplits[i]})
                    ) {
                        ++requiredCount;
                    }
                    unchecked {
                        ++j;
                    }
                }

                if (_includedLockedSplitCount({splits: newSplits, lockedSplit: currentSplits[i]}) < requiredCount) {
                    revert JBSplits_PreviousLockedSplitsNotIncluded({projectId: projectId, rulesetId: rulesetId});
                }
            }
            unchecked {
                ++i;
            }
        }
    }
}
