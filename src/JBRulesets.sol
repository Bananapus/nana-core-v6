// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {mulDiv} from "@prb/math/src/Common.sol";

import {JBControlled} from "./abstract/JBControlled.sol";
import {JBApprovalStatus} from "./enums/JBApprovalStatus.sol";
import {IJBDirectory} from "./interfaces/IJBDirectory.sol";
import {IJBRulesetApprovalHook} from "./interfaces/IJBRulesetApprovalHook.sol";
import {IJBRulesets} from "./interfaces/IJBRulesets.sol";
import {JBConstants} from "./libraries/JBConstants.sol";
import {JBSealedFlags} from "./libraries/JBSealedFlags.sol";
import {JBRuleset} from "./structs/JBRuleset.sol";
import {JBRulesetWeightCache} from "./structs/JBRulesetWeightCache.sol";

/// @notice Stores and manages the economic rules for every Juicebox project. A "ruleset" defines how a project behaves
/// for a period of time: its token issuance weight, cash-out tax rate, payout limits, reserved rate, and more.
/// Projects queue future rulesets to schedule changes; once a ruleset's duration expires, the next approved ruleset
/// takes effect automatically.
/// @dev Rulesets form a linked list via `basedOnId`. Each ruleset ID is the unix timestamp when it was first stored.
/// Weight decays across cycles using `weightCutPercent` — if many cycles elapse, the decay is computed iteratively
/// (capped at 20,000 iterations; use `updateRulesetWeightCache` for longer gaps). Approval hooks can gate whether a
/// queued ruleset actually takes effect.
contract JBRulesets is JBControlled, IJBRulesets {
    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when the approval hook is not a contract or does not support the `IJBRulesetApprovalHook`
    /// interface.
    error JBRulesets_InvalidRulesetApprovalHook(IJBRulesetApprovalHook hook);

    /// @notice Thrown when the ruleset duration exceeds the uint32 maximum.
    error JBRulesets_InvalidRulesetDuration(uint256 duration, uint256 limit);

    /// @notice Thrown when the ruleset's start plus duration exceeds the uint48 maximum.
    error JBRulesets_InvalidRulesetEndTime(uint256 timestamp, uint256 limit);

    /// @notice Thrown when `sealFlagsOf` receives bits outside `JBSealedFlags.VALID_MASK`, so undefined bits cannot be
    /// permanently written into storage.
    error JBRulesets_InvalidSealMask(uint256 mask);

    /// @notice Thrown when the ruleset weight exceeds the uint112 maximum.
    error JBRulesets_InvalidWeight(uint256 weight, uint256 limit);

    /// @notice Thrown when the weight cut percent exceeds 100%.
    error JBRulesets_InvalidWeightCutPercent(uint256 percent);

    /// @notice Thrown when queueing a new ruleset for a project whose `JBSealedFlags.QUEUE_RULESETS` seal is active.
    error JBRulesets_RulesetQueueSealed(uint256 projectId);

    /// @notice Thrown when a queued ruleset's metadata enables one or more flags that have been permanently sealed.
    error JBRulesets_SealedFlagEnabled(uint256 projectId, uint256 conflictingFlags);

    /// @notice Thrown when too many weight-cut iterations remain and the weight cache must be populated first.
    error JBRulesets_WeightCacheRequired(uint256 projectId);

    //*********************************************************************//
    // ------------------------- internal constants ----------------------- //
    //*********************************************************************//

    /// @notice The maximum number of weight cut iterations allowed per call.
    /// If more cycles are needed, callers must populate the cache via updateRulesetWeightCache() first.
    uint256 internal constant _WEIGHT_CUT_MULTIPLE_CACHE_LOOKUP_THRESHOLD = 20_000;

    //*********************************************************************//
    // --------------------- public stored properties -------------------- //
    //*********************************************************************//

    /// @notice The ID of the ruleset with the latest start time for a specific project, whether the ruleset has been
    /// approved or not.
    /// @dev If a project has multiple rulesets queued, `latestRulesetIdOf` is the last "changeable" cycle.
    /// @custom:param projectId The ID of the project to get the latest ruleset ID of.
    /// @return latestRulesetIdOf The `rulesetId` of the project's latest ruleset.
    mapping(uint256 projectId => uint256) public override latestRulesetIdOf;

    /// @notice The one-way bitmap of permanently sealed ruleset flags for a project.
    /// @dev Bits are OR-only and can never be cleared once set. Bits 68 through 76 match the corresponding metadata
    /// flag positions in `JBRulesetMetadataResolver` and are masked to zero on effective ruleset reads (while approval
    /// hooks receive raw stored metadata); bit 0 (`JBSealedFlags.QUEUE_RULESETS`) permanently blocks queueing new
    /// rulesets.
    /// @custom:param projectId The ID of the project to get the sealed flags of.
    mapping(uint256 projectId => uint256) public override sealedFlagsOf;

    //*********************************************************************//
    // --------------------- internal stored properties ------------------- //
    //*********************************************************************//

    /// @notice The metadata for each ruleset, packed into one storage slot.
    /// @custom:param projectId The ID of the project to get metadata of.
    /// @custom:param rulesetId The ID of the ruleset to get metadata of.
    mapping(uint256 projectId => mapping(uint256 rulesetId => uint256)) internal _metadataOf;

    /// @notice The mechanism-added properties to manage and schedule each ruleset, packed into one storage slot.
    /// @custom:param projectId The ID of the project to get the intrinsic properties of.
    /// @custom:param rulesetId The ID of the ruleset to get the intrinsic properties of.
    mapping(uint256 projectId => mapping(uint256 rulesetId => uint256)) internal _packedIntrinsicPropertiesOf;

    /// @notice The user-defined properties of each ruleset, packed into one storage slot.
    /// @custom:param projectId The ID of the project to get the user-defined properties of.
    /// @custom:param rulesetId The ID of the ruleset to get the user-defined properties of.
    mapping(uint256 projectId => mapping(uint256 rulesetId => uint256)) internal _packedUserPropertiesOf;

    /// @notice Cached weight values to derive rulesets from.
    /// @custom:param projectId The ID of the project to which the cache applies.
    /// @custom:param rulesetId The ID of the ruleset to which the cache applies.
    mapping(uint256 projectId => mapping(uint256 rulesetId => JBRulesetWeightCache)) internal _weightCacheOf;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param directory A contract storing directories of terminals and controllers for each project.
    // solhint-disable-next-line no-empty-blocks
    constructor(IJBDirectory directory) JBControlled(directory) {}

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Queues a new ruleset for a project. The ruleset takes effect after the current one ends (or immediately
    /// if the current ruleset has `duration = 0`). Must be approved by the previous ruleset's approval hook.
    /// @dev Only the project's current controller can call this.
    /// @dev A latest queued ruleset with `ApprovalExpected` can still be replaced within its scheduled cycle, but can
    /// be used as the base for a later cycle because it is expected to become `Approved` unless replaced. A latest
    /// queued ruleset with `Approved` is final for its scheduled cycle; later queued rulesets derive from it.
    /// @param projectId The ID of the project to queue the ruleset for.
    /// @param duration How long the ruleset lasts (seconds). 0 = no auto-cycling (stays active until explicitly
    /// replaced). When a duration ends without a queued replacement, the ruleset rolls over with decayed weight.
    /// @param weight Tokens minted per unit paid (18 decimals). Terminals divide payment amount by weight to determine
    /// issuance. A value of 1 means "inherit decayed weight from previous ruleset".
    /// @param weightCutPercent How much to reduce weight each auto-cycle, out of
    /// `JBConstants.MAX_WEIGHT_CUT_PERCENT`. Only applies when no explicit replacement is queued. 0 = no decay.
    /// 100,000,000 = 10% cut per cycle.
    /// @param approvalHook A contract that gates whether the *next* queued ruleset can take effect (e.g. `JBDeadline`
    /// for minimum notice periods). Set to address(0) for no approval gate.
    /// @param metadata Packed 256-bit field decoded by `JBRulesetMetadataResolver`. Not used by `JBRulesets` itself.
    /// @param mustStartAtOrAfter The earliest unix timestamp the ruleset can start.
    /// @return The struct of the new ruleset.
    function queueFor(
        uint256 projectId,
        uint256 duration,
        uint256 weight,
        uint256 weightCutPercent,
        IJBRulesetApprovalHook approvalHook,
        uint256 metadata,
        uint256 mustStartAtOrAfter
    )
        external
        override
        onlyControllerOf(projectId)
        returns (JBRuleset memory)
    {
        // Enforce one-way seals before queuing a new ruleset.
        _enforceSealsForQueue({projectId: projectId, metadata: metadata});

        // Duration must fit in a uint32.
        if (duration > type(uint32).max) revert JBRulesets_InvalidRulesetDuration(duration, type(uint32).max);

        // Weight cut percent must be less than or equal to 100%.
        if (weightCutPercent > JBConstants.MAX_WEIGHT_CUT_PERCENT) {
            revert JBRulesets_InvalidWeightCutPercent({percent: weightCutPercent});
        }

        // Weight must fit into a uint112.
        if (weight > type(uint112).max) revert JBRulesets_InvalidWeight(weight, type(uint112).max);

        // If the start date is not set, set it to be the current timestamp.
        if (mustStartAtOrAfter == 0) {
            mustStartAtOrAfter = block.timestamp;
        }

        // Make sure the min start date fits in a uint48, and that the start date of the following ruleset will also fit
        // within the max.
        if (mustStartAtOrAfter + duration > type(uint48).max) {
            revert JBRulesets_InvalidRulesetEndTime({timestamp: mustStartAtOrAfter + duration, limit: type(uint48).max});
        }

        // Approval hook should be a valid contract, supporting the correct interface
        if (approvalHook != IJBRulesetApprovalHook(address(0))) {
            // Revert if there isn't a contract at the address
            if (address(approvalHook).code.length == 0) revert JBRulesets_InvalidRulesetApprovalHook(approvalHook);

            // Make sure the approval hook supports the expected interface.
            try approvalHook.supportsInterface(type(IJBRulesetApprovalHook).interfaceId) returns (bool doesSupport) {
                if (!doesSupport) revert JBRulesets_InvalidRulesetApprovalHook(approvalHook); // Contract exists at the
                // address but
                // with the
                // wrong interface
            } catch {
                revert JBRulesets_InvalidRulesetApprovalHook({hook: approvalHook}); // No ERC165 support
            }
        }

        // Get a reference to the latest ruleset's ID.
        uint256 latestId = latestRulesetIdOf[projectId];

        // The new rulesetId timestamp is now, or an increment from now if the current timestamp is taken.
        // forge-lint: disable-next-line(block-timestamp)
        uint256 rulesetId = latestId >= block.timestamp ? latestId + 1 : block.timestamp;

        // Set up the ruleset by configuring intrinsic properties.
        _configureIntrinsicPropertiesFor({
            projectId: projectId, rulesetId: rulesetId, weight: weight, mustStartAtOrAfter: mustStartAtOrAfter
        });

        // Efficiently stores the ruleset's user-defined properties.
        // If all user config properties are zero, no need to store anything as the default value will have the same
        // outcome.
        if (approvalHook != IJBRulesetApprovalHook(address(0)) || duration > 0 || weightCutPercent > 0) {
            // approval hook in bits 0-159 bytes.
            uint256 packed = uint160(address(approvalHook));

            // duration in bits 160-191 bytes.
            packed |= duration << 160;

            // weightCutPercent in bits 192-223 bytes.
            packed |= weightCutPercent << 192;

            // Set in storage.
            _packedUserPropertiesOf[projectId][rulesetId] = packed;
        }

        // Set the metadata if needed.
        if (metadata > 0) _metadataOf[projectId][rulesetId] = metadata;

        emit RulesetQueued({
            rulesetId: rulesetId,
            projectId: projectId,
            duration: duration,
            weight: weight,
            weightCutPercent: weightCutPercent,
            approvalHook: approvalHook,
            metadata: metadata,
            mustStartAtOrAfter: mustStartAtOrAfter,
            caller: msg.sender
        });

        // Return the struct for the new ruleset's ID, with effective metadata.
        JBRuleset memory ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});
        ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});
        return ruleset;
    }

    /// @notice Permanently seals one or more ruleset flags for a project.
    /// @dev Only the project's current controller can call this. Sealed bits are OR-ed into `sealedFlagsOf` and can
    /// never be cleared. Sealing a metadata flag bit immediately clears it on all ruleset reads and blocks future
    /// rulesets from enabling it; sealing `JBSealedFlags.QUEUE_RULESETS` permanently blocks queueing new rulesets.
    /// @param projectId The ID of the project to seal flags for.
    /// @param mask The bitwise OR of `JBSealedFlags` constants to seal.
    function sealFlagsOf(uint256 projectId, uint256 mask) external override onlyControllerOf(projectId) {
        // Reject any bit outside the defined seal flags so undefined bits can never be permanently locked in storage.
        if ((mask & ~JBSealedFlags.VALID_MASK) != 0) revert JBRulesets_InvalidSealMask(mask);

        // Combine the new seal bits into the project's OR-only bitmap.
        uint256 updated = sealedFlagsOf[projectId] | mask;
        sealedFlagsOf[projectId] = updated;

        emit SealFlags({projectId: projectId, mask: mask, sealedFlags: updated, caller: msg.sender});
    }

    /// @notice Cache the value of the ruleset weight for a specific ruleset.
    /// @dev The caller should pass the ruleset ID that `currentOf()` actually uses. When a queued ruleset is rejected
    /// by an approval hook, `currentOf()` falls back to the base ruleset, not the rejected latest.
    /// @param projectId The ID of the project having its ruleset weight cached.
    /// @param rulesetId The ID of the ruleset to update the cache for.
    function updateRulesetWeightCache(uint256 projectId, uint256 rulesetId) external override {
        // Get the target ruleset.
        JBRuleset memory targetRuleset =
            _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: false});

        // Nothing to cache if the target ruleset doesn't have a duration or a weight cut percent.
        if (targetRuleset.duration == 0 || targetRuleset.weightCutPercent == 0) return;

        // Get a reference to the current cache.
        JBRulesetWeightCache storage cache = _weightCacheOf[projectId][targetRuleset.id];

        // Determine the largest start timestamp the cache can be filled to.
        // Cap the advance to the cache lookup threshold per call to stay within the iteration limit in
        // deriveWeightFrom.
        // Multiple calls are needed to advance the cache for large cycle gaps.
        uint256 maxStart = targetRuleset.start + (cache.weightCutMultiple + _WEIGHT_CUT_MULTIPLE_CACHE_LOOKUP_THRESHOLD)
            * targetRuleset.duration;

        // Determine the start timestamp to derive a weight from for the cache.
        // forge-lint: disable-next-line(block-timestamp)
        uint256 start = block.timestamp < maxStart ? block.timestamp : maxStart;

        // The difference between the start of the latest queued ruleset and the start of the ruleset we're caching the
        // weight of.
        uint256 startDistance = start - targetRuleset.start;

        // Calculate the weight cut multiple.
        uint168 weightCutMultiple;
        unchecked {
            // forge-lint: disable-next-line(unsafe-typecast)
            weightCutMultiple = uint168(startDistance / targetRuleset.duration);
        }

        // Store the new values.
        cache.weight = uint112(
            deriveWeightFrom({
                projectId: projectId,
                baseRulesetStart: targetRuleset.start,
                baseRulesetDuration: targetRuleset.duration,
                baseRulesetWeight: targetRuleset.weight,
                baseRulesetWeightCutPercent: targetRuleset.weightCutPercent,
                baseRulesetCacheId: targetRuleset.id,
                start: start
            })
        );
        cache.weightCutMultiple = weightCutMultiple;

        emit WeightCacheUpdated({
            projectId: projectId, weight: cache.weight, weightCutMultiple: weightCutMultiple, caller: msg.sender
        });
    }

    //*********************************************************************//
    // ------------------------- external views -------------------------- //
    //*********************************************************************//

    /// @notice Returns a paginated history of a project's rulesets, sorted newest-first.
    /// @param projectId The ID of the project to get the rulesets of.
    /// @param startingId The ID of the ruleset to begin with. This will be the latest ruleset in the result. If 0 is
    /// passed, the project's latest ruleset will be used.
    /// @param size The maximum number of rulesets to return.
    /// @return rulesets The rulesets as an array of `JBRuleset` structs.
    function allOf(
        uint256 projectId,
        uint256 startingId,
        uint256 size
    )
        external
        view
        override
        returns (JBRuleset[] memory rulesets)
    {
        // If no starting ID was provided, set it to the latest ruleset's ID.
        if (startingId == 0) startingId = latestRulesetIdOf[projectId];

        // Keep a reference to the number of rulesets being returned.
        uint256 count = 0;

        // Keep a reference to the starting ruleset (metadata not needed — only counting).
        JBRuleset memory ruleset = _getStructFor({projectId: projectId, rulesetId: startingId, withMetadata: false});

        // First, count the number of rulesets to include in the result by iterating backwards from the starting
        // ruleset.
        while (ruleset.id != 0 && count < size) {
            // Increment the counter.
            count++;

            // Iterate to the ruleset it was based on.
            ruleset = _getStructFor({projectId: projectId, rulesetId: ruleset.basedOnId, withMetadata: false});
        }

        // Keep a reference to the array of rulesets that'll be populated.
        rulesets = new JBRuleset[](count);

        // Return an empty array if there are no rulesets to return.
        if (count == 0) {
            return rulesets;
        }

        // Reset the ruleset being iterated on to the starting ruleset, now with metadata for the return array.
        ruleset = _getStructFor({projectId: projectId, rulesetId: startingId, withMetadata: true});

        // Set the counter.
        uint256 i;

        // Populate the array of rulesets to return.
        while (i < count) {
            // Apply any permanently sealed metadata flags before returning the ruleset.
            ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});

            // Add the ruleset to the array.
            rulesets[i++] = ruleset;

            // Get the ruleset it was based on if needed, with metadata for the return array.
            if (i != count) {
                ruleset = _getStructFor({projectId: projectId, rulesetId: ruleset.basedOnId, withMetadata: true});
            }
        }
    }

    /// @notice Whether the project's most recently queued ruleset has been approved, rejected, or is still pending.
    /// @param projectId The ID of the project to check the approval status of.
    /// @return The project's current approval status.
    function currentApprovalStatusForLatestRulesetOf(uint256 projectId)
        external
        view
        override
        returns (JBApprovalStatus)
    {
        // Get a reference to the latest ruleset ID.
        uint256 rulesetId = latestRulesetIdOf[projectId];

        // Resolve the struct for the latest ruleset with raw stored metadata for the external approval hook.
        JBRuleset memory ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});

        return _approvalStatusOf({projectId: projectId, ruleset: ruleset});
    }

    /// @notice Returns the ruleset currently governing a project. If the stored ruleset has auto-cycled, simulates
    /// cycling with weight decay and returns the simulated current cycle.
    /// @dev Returns an empty ruleset (all zeros) if the project has never had a ruleset queued.
    /// @dev Payout limits reset each cycle (keyed by `cycleNumber`), but the `rulesetId` stays the same across
    /// auto-cycles of the same stored ruleset.
    /// @param projectId The ID of the project to get the current ruleset of.
    /// @return ruleset The project's current ruleset.
    function currentOf(uint256 projectId) external view override returns (JBRuleset memory ruleset) {
        // If the project does not have a ruleset, return an empty struct.
        if (latestRulesetIdOf[projectId] == 0) {
            return _getStructFor({projectId: 0, rulesetId: 0, withMetadata: false});
        }

        // Get a reference to the currently approvable ruleset's ID.
        uint256 rulesetId = _currentlyApprovableRulesetIdOf(projectId);

        // If a currently approvable ruleset exists...
        if (rulesetId != 0) {
            // Resolve the struct with raw stored metadata for the external approval hook.
            ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});

            // Get a reference to the approval status.
            JBApprovalStatus approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: ruleset});

            // Check to see if this ruleset's approval hook is approved if it exists.
            // If so, return it with effective metadata.
            if (approvalStatus == JBApprovalStatus.Approved || approvalStatus == JBApprovalStatus.Empty) {
                ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});
                return ruleset;
            }

            // If it hasn't been approved, set the ruleset configuration to be the configuration of the ruleset that
            // it's based on,
            // which carries the last approved configuration.
            rulesetId = ruleset.basedOnId;

            // Keep a reference to its ruleset, with metadata (used by `_simulateCycledRulesetBasedOn` and may be
            // returned).
            ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});
        } else {
            // No upcoming ruleset found that is currently approvable,
            // so use the latest ruleset ID.
            rulesetId = latestRulesetIdOf[projectId];

            // Get the struct for the latest ID with raw stored metadata for external approval hooks.
            ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});

            // Get a reference to the approval status.
            JBApprovalStatus approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: ruleset});

            // While the ruleset has an approval hook that isn't approved or if it hasn't yet started, get a reference
            // to the ruleset that the latest is based on, which has the latest approved configuration.
            while (
                (approvalStatus != JBApprovalStatus.Approved && approvalStatus != JBApprovalStatus.Empty)
                    // forge-lint: disable-next-line(block-timestamp)
                    || block.timestamp < ruleset.start
            ) {
                rulesetId = ruleset.basedOnId;
                ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});
                approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: ruleset});
            }
        }

        // If the base has no duration, it's still the current one.
        if (ruleset.duration == 0) {
            ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});
            return ruleset;
        }

        // Return a simulation of the current ruleset.
        return _simulateCycledRulesetBasedOn({projectId: projectId, baseRuleset: ruleset, allowMidRuleset: true});
    }

    /// @notice Get the ruleset struct for a given `rulesetId` and `projectId`.
    /// @param projectId The ID of the project to which the ruleset belongs.
    /// @param rulesetId The ID of the ruleset to get the struct of.
    /// @return ruleset The ruleset struct.
    function getRulesetOf(
        uint256 projectId,
        uint256 rulesetId
    )
        external
        view
        override
        returns (JBRuleset memory ruleset)
    {
        ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});
        ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});
    }

    /// @notice The latest ruleset queued for a project. Returns the ruleset's struct and its current approval status.
    /// @dev Returns struct and status for the ruleset initialized furthest in the future (at the end of the ruleset
    /// queue).
    /// @param projectId The ID of the project to get the latest queued ruleset of.
    /// @return ruleset The project's latest queued ruleset's struct.
    /// @return approvalStatus The approval hook's status for the ruleset.
    function latestQueuedOf(uint256 projectId)
        external
        view
        override
        returns (JBRuleset memory ruleset, JBApprovalStatus approvalStatus)
    {
        // Get a reference to the latest ruleset's ID.
        uint256 rulesetId = latestRulesetIdOf[projectId];

        // Resolve the struct for the latest ruleset with raw stored metadata for the external approval hook.
        ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: true});

        // Resolve the approval status against the raw stored metadata.
        approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: ruleset});

        // Apply any permanently sealed metadata flags to the returned ruleset.
        ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});
    }

    /// @notice Returns the ruleset that will take effect after the current one ends. This could be an explicitly queued
    /// ruleset or a simulated auto-cycle of the current one (with decayed weight).
    /// @dev Returns an empty ruleset (all zeros) if there is no upcoming ruleset.
    /// @param projectId The ID of the project to get the upcoming ruleset of.
    /// @return ruleset The struct for the project's upcoming ruleset.
    function upcomingOf(uint256 projectId) external view override returns (JBRuleset memory ruleset) {
        // If the project does not have a latest ruleset, return an empty struct.
        if (latestRulesetIdOf[projectId] == 0) {
            return _getStructFor({projectId: 0, rulesetId: 0, withMetadata: false});
        }

        // Get a reference to the upcoming approvable ruleset's ID.
        uint256 upcomingApprovableRulesetId = _upcomingApprovableRulesetIdOf(projectId);

        // Keep a reference to its approval status.
        JBApprovalStatus approvalStatus;

        // If an upcoming approvable ruleset has been queued, and its approval status is Approved or ApprovalExpected,
        // return its ruleset struct.
        if (upcomingApprovableRulesetId != 0) {
            ruleset = _getStructFor({projectId: projectId, rulesetId: upcomingApprovableRulesetId, withMetadata: true});

            // Get a reference to the approval status against the raw stored metadata.
            approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: ruleset});

            // If the approval hook is empty, expects approval, or has approved the ruleset, return it with effective
            // metadata.
            if (
                approvalStatus == JBApprovalStatus.Approved || approvalStatus == JBApprovalStatus.ApprovalExpected
                    || approvalStatus == JBApprovalStatus.Empty
            ) {
                ruleset.metadata = _applySealedMetadataMask({projectId: projectId, metadata: ruleset.metadata});
                return ruleset;
            }

            // Resolve the ruleset for the ruleset the upcoming approvable ruleset was based on, with raw stored
            // metadata (forwarded to external approval hooks and `_simulateCycledRulesetBasedOn`).
            ruleset = _getStructFor({projectId: projectId, rulesetId: ruleset.basedOnId, withMetadata: true});
        } else {
            // Resolve the ruleset for the latest queued ruleset, with raw stored metadata (forwarded to external
            // approval hooks and `_simulateCycledRulesetBasedOn`).
            ruleset = _getStructFor({projectId: projectId, rulesetId: latestRulesetIdOf[projectId], withMetadata: true});

            // If the latest ruleset starts in the future, it must start in the distant future
            // Since it's not the upcoming approvable ruleset. In this case, base the upcoming ruleset on the base
            // ruleset.
            // forge-lint: disable-next-line(block-timestamp)
            while (ruleset.start > block.timestamp) {
                ruleset = _getStructFor({projectId: projectId, rulesetId: ruleset.basedOnId, withMetadata: true});
            }
        }

        // There's no queued if the current has a duration of 0.
        if (ruleset.duration == 0) return _getStructFor({projectId: 0, rulesetId: 0, withMetadata: false});

        // Get a reference to the approval status.
        approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: ruleset});

        // Check to see if this ruleset's approval hook hasn't failed.
        // If so, return a ruleset based on it.
        if (approvalStatus == JBApprovalStatus.Approved || approvalStatus == JBApprovalStatus.Empty) {
            return _simulateCycledRulesetBasedOn({projectId: projectId, baseRuleset: ruleset, allowMidRuleset: false});
        }

        // Get the ruleset of its base ruleset, which carries the last approved configuration. Metadata is needed by
        // `_simulateCycledRulesetBasedOn`.
        ruleset = _getStructFor({projectId: projectId, rulesetId: ruleset.basedOnId, withMetadata: true});

        // There's no queued if the base, which must still be the current, has a duration of 0.
        if (ruleset.duration == 0) return _getStructFor({projectId: 0, rulesetId: 0, withMetadata: false});

        // Return a simulated cycled ruleset.
        return _simulateCycledRulesetBasedOn({projectId: projectId, baseRuleset: ruleset, allowMidRuleset: false});
    }

    //*********************************************************************//
    // --------------------------- public views -------------------------- //
    //*********************************************************************//

    /// @notice The cycle number of the next ruleset given the specified ruleset.
    /// @dev Each time a ruleset starts, whether it was queued or cycled over, the cycle number is incremented by 1.
    /// @param baseRulesetCycleNumber The cycle number of the base ruleset.
    /// @param baseRulesetStart The start time of the base ruleset.
    /// @param baseRulesetDuration The duration of the base ruleset.
    /// @param start The start time of the ruleset to derive a cycle number for.
    /// @return The ruleset's cycle number.
    function deriveCycleNumberFrom(
        uint256 baseRulesetCycleNumber,
        uint256 baseRulesetStart,
        uint256 baseRulesetDuration,
        uint256 start
    )
        public
        pure
        returns (uint256)
    {
        // A subsequent ruleset to one with a duration of 0 should be the next number.
        if (baseRulesetDuration == 0) {
            return baseRulesetCycleNumber + 1;
        }

        // The difference between the start of the base ruleset and the proposed start.
        uint256 startDistance = start - baseRulesetStart;

        // Find the number of base rulesets that fit in the start distance.
        return baseRulesetCycleNumber + (startDistance / baseRulesetDuration);
    }

    /// @notice The date that is the nearest multiple of the base ruleset's duration from the start of the next cycle.
    /// @param baseRulesetStart The start time of the base ruleset.
    /// @param baseRulesetDuration The duration of the base ruleset.
    /// @param mustStartAtOrAfter The earliest timestamp the next ruleset can start at.
    /// @return start The next start time.
    function deriveStartFrom(
        uint256 baseRulesetStart,
        uint256 baseRulesetDuration,
        uint256 mustStartAtOrAfter
    )
        public
        pure
        returns (uint256 start)
    {
        // A subsequent ruleset to one with a duration of 0 should start as soon as possible.
        if (baseRulesetDuration == 0) return mustStartAtOrAfter;

        // The time when the ruleset immediately after the specified ruleset starts.
        uint256 nextImmediateStart = baseRulesetStart + baseRulesetDuration;

        // If the next immediate start is now or in the future, return it.
        if (nextImmediateStart >= mustStartAtOrAfter) {
            return nextImmediateStart;
        }

        // The amount of seconds since the `mustStartAtOrAfter` time which results in a start time that might satisfy
        // the specified limits.
        uint256 timeFromImmediateStartMultiple = (mustStartAtOrAfter - nextImmediateStart) % baseRulesetDuration;

        // A reference to the first possible start timestamp.
        start = mustStartAtOrAfter - timeFromImmediateStartMultiple;

        // Add increments of duration as necessary to satisfy the threshold.
        while (mustStartAtOrAfter > start) {
            start += baseRulesetDuration;
        }
    }

    /// @notice The accumulated weight change since the specified ruleset.
    /// @param projectId The ID of the project to which the ruleset weights apply.
    /// @param baseRulesetStart The start time of the base ruleset.
    /// @param baseRulesetDuration The duration of the base ruleset.
    /// @param baseRulesetWeight The weight of the base ruleset.
    /// @param baseRulesetWeightCutPercent The weight cut percent of the base ruleset, out of
    /// `JBConstants.MAX_WEIGHT_CUT_PERCENT`.
    /// @param baseRulesetCacheId The ID of the ruleset to base the calculation on (the previous ruleset).
    /// @param start The start time of the ruleset to derive a weight for.
    /// @return weight The derived weight, as a fixed point number with 18 decimals.
    function deriveWeightFrom(
        uint256 projectId,
        uint256 baseRulesetStart,
        uint256 baseRulesetDuration,
        uint256 baseRulesetWeight,
        uint256 baseRulesetWeightCutPercent,
        uint256 baseRulesetCacheId,
        uint256 start
    )
        public
        view
        returns (uint256 weight)
    {
        // A subsequent ruleset to one with a duration of 0 should have the next possible weight.
        if (baseRulesetDuration == 0) {
            return mulDiv({
                x: baseRulesetWeight,
                y: JBConstants.MAX_WEIGHT_CUT_PERCENT - baseRulesetWeightCutPercent,
                denominator: JBConstants.MAX_WEIGHT_CUT_PERCENT
            });
        }

        // The weight should be based off the base ruleset's weight.
        weight = baseRulesetWeight;

        // If the weight cut percent is 0, the weight doesn't change.
        if (baseRulesetWeightCutPercent == 0) return weight;

        // The difference between the start of the base ruleset and the proposed start.
        uint256 startDistance = start - baseRulesetStart;

        // Apply the base ruleset's weight cut percent for each ruleset that has passed.
        uint256 weightCutMultiple;
        unchecked {
            weightCutMultiple = startDistance / baseRulesetDuration; // Non-null duration is excluded above
        }

        // Check the cache if needed.
        if (baseRulesetCacheId > 0 && weightCutMultiple > _WEIGHT_CUT_MULTIPLE_CACHE_LOOKUP_THRESHOLD) {
            // Get a cached weight for the rulesetId.
            JBRulesetWeightCache memory cache = _weightCacheOf[projectId][baseRulesetCacheId];

            // If a cached value is available, use it.
            if (cache.weightCutMultiple > 0) {
                // Set the starting weight to be the cached value.
                weight = cache.weight;

                // Set the weight cut multiple to be the difference between the cached value and the total weight cut
                // multiple that should be applied.
                weightCutMultiple -= cache.weightCutMultiple;
            }
        }

        // If too many iterations remain after cache lookup, require the cache to be populated first.
        // This prevents gas exhaustion for short-duration rulesets with large cycle counts.
        if (weightCutMultiple > _WEIGHT_CUT_MULTIPLE_CACHE_LOOKUP_THRESHOLD) {
            revert JBRulesets_WeightCacheRequired({projectId: projectId});
        }

        // Cache the cut factor and max percent to avoid recomputing each iteration.
        uint256 cutFactor = JBConstants.MAX_WEIGHT_CUT_PERCENT - baseRulesetWeightCutPercent;
        uint256 maxPercent = JBConstants.MAX_WEIGHT_CUT_PERCENT;

        for (uint256 i; i < weightCutMultiple;) {
            // Base the new weight on the specified ruleset's weight.
            weight = mulDiv({x: weight, y: cutFactor, denominator: maxPercent});

            // The calculation doesn't need to continue if the weight is 0.
            if (weight == 0) break;
            unchecked {
                ++i;
            }
        }
    }

    //*********************************************************************//
    // ---------------------- internal transactions ---------------------- //
    //*********************************************************************//

    /// @notice Updates the latest ruleset for this project if it exists. If there is no ruleset, initializes one.
    /// @param projectId The ID of the project to update the latest ruleset for.
    /// @param rulesetId The timestamp of when the ruleset was queued.
    /// @param weight The weight to store in the queued ruleset.
    /// @param mustStartAtOrAfter The earliest timestamp the ruleset can start at.
    function _configureIntrinsicPropertiesFor(
        uint256 projectId,
        uint256 rulesetId,
        uint256 weight,
        uint256 mustStartAtOrAfter
    )
        internal
    {
        // Keep a reference to the project's latest ruleset's ID.
        uint256 latestId = latestRulesetIdOf[projectId];

        // If the project doesn't have a ruleset yet, initialize one.
        if (latestId == 0) {
            // Use an empty ruleset as the base.
            return _initializeRulesetFor({
                projectId: projectId,
                baseRuleset: _getStructFor({projectId: 0, rulesetId: 0, withMetadata: false}),
                rulesetId: rulesetId,
                mustStartAtOrAfter: mustStartAtOrAfter,
                weight: weight
            });
        }

        // Get a reference to the latest ruleset's struct, with metadata because `_approvalStatusOf` forwards the
        // struct to external approval hooks.
        JBRuleset memory baseRuleset = _getStructFor({projectId: projectId, rulesetId: latestId, withMetadata: true});

        // Get a reference to the approval status.
        JBApprovalStatus approvalStatus = _approvalStatusOf({projectId: projectId, ruleset: baseRuleset});

        // If the base ruleset has started but wasn't approved if an approval hook exists
        // OR it hasn't started but is currently approved
        // OR it hasn't started but it is likely to be approved and takes place before the proposed one,
        // set the struct to be the ruleset it's based on, which carries the latest approved ruleset.
        if (
            // forge-lint: disable-next-line(block-timestamp)
            (block.timestamp >= baseRuleset.start
                    && approvalStatus != JBApprovalStatus.Approved
                    && approvalStatus != JBApprovalStatus.Empty)
                // forge-lint: disable-next-line(block-timestamp)
                || (block.timestamp < baseRuleset.start
                    && mustStartAtOrAfter < baseRuleset.start + baseRuleset.duration
                    && approvalStatus != JBApprovalStatus.Approved)
                // forge-lint: disable-next-line(block-timestamp)
                || (block.timestamp < baseRuleset.start
                    && mustStartAtOrAfter >= baseRuleset.start + baseRuleset.duration
                    && approvalStatus != JBApprovalStatus.Approved
                    && approvalStatus != JBApprovalStatus.ApprovalExpected
                    && approvalStatus != JBApprovalStatus.Empty)
        ) {
            // Metadata not needed — the fallback ruleset is only used for intrinsic fields (start, basedOnId, etc.)
            // and not forwarded to any external approval hook.
            baseRuleset = _getStructFor({projectId: projectId, rulesetId: baseRuleset.basedOnId, withMetadata: false});
        }

        // Make sure the ruleset starts after the base ruleset.
        if (baseRuleset.start > mustStartAtOrAfter) mustStartAtOrAfter = baseRuleset.start;

        // The time when the duration of the base ruleset's approval hook has finished.
        // If the provided ruleset has no approval hook, return 0 (no constraint on start time).
        uint256 timestampAfterApprovalHook;
        if (baseRuleset.approvalHook != IJBRulesetApprovalHook(address(0))) {
            try baseRuleset.approvalHook.DURATION() returns (uint256 duration) {
                timestampAfterApprovalHook = rulesetId + duration;
            } catch {
                // If DURATION() reverts, treat as no approval hook constraint.
                timestampAfterApprovalHook = 0;
            }
        }

        _initializeRulesetFor({
            projectId: projectId,
            baseRuleset: baseRuleset,
            rulesetId: rulesetId,
            // Can only start after the approval hook.
            mustStartAtOrAfter: timestampAfterApprovalHook > mustStartAtOrAfter
                ? timestampAfterApprovalHook
                : mustStartAtOrAfter,
            weight: weight
        });
    }

    /// @notice Initializes a ruleset with the specified properties.
    /// @param projectId The ID of the project to initialize the ruleset for.
    /// @param baseRuleset The ruleset struct to base the newly initialized one on.
    /// @param rulesetId The `rulesetId` for the ruleset to initialize.
    /// @param mustStartAtOrAfter The earliest timestamp the ruleset can start at.
    /// @param weight The weight to give the newly initialized ruleset.
    function _initializeRulesetFor(
        uint256 projectId,
        JBRuleset memory baseRuleset,
        uint256 rulesetId,
        uint256 mustStartAtOrAfter,
        uint256 weight
    )
        internal
    {
        // If there is no base, initialize a first ruleset.
        if (baseRuleset.cycleNumber == 0) {
            // Set fresh intrinsic properties.
            _packAndStoreIntrinsicPropertiesOf({
                rulesetId: rulesetId,
                projectId: projectId,
                rulesetCycleNumber: 1,
                weight: weight,
                basedOnId: baseRuleset.id,
                start: mustStartAtOrAfter
            });
        } else {
            // Derive the correct next start time from the base.
            uint256 start = deriveStartFrom({
                baseRulesetStart: baseRuleset.start,
                baseRulesetDuration: baseRuleset.duration,
                mustStartAtOrAfter: mustStartAtOrAfter
            });

            // A weight of 1 is a special case that represents inheriting the cut weight of the previous
            // ruleset.
            weight = weight == 1
                ? deriveWeightFrom({
                    projectId: projectId,
                    baseRulesetStart: baseRuleset.start,
                    baseRulesetDuration: baseRuleset.duration,
                    baseRulesetWeight: baseRuleset.weight,
                    baseRulesetWeightCutPercent: baseRuleset.weightCutPercent,
                    baseRulesetCacheId: baseRuleset.id,
                    start: start
                })
                : weight;

            // Derive the correct ruleset cycle number.
            uint256 rulesetCycleNumber = deriveCycleNumberFrom({
                baseRulesetCycleNumber: baseRuleset.cycleNumber,
                baseRulesetStart: baseRuleset.start,
                baseRulesetDuration: baseRuleset.duration,
                start: start
            });

            // Update the intrinsic properties.
            _packAndStoreIntrinsicPropertiesOf({
                rulesetId: rulesetId,
                projectId: projectId,
                rulesetCycleNumber: rulesetCycleNumber,
                weight: weight,
                basedOnId: baseRuleset.id,
                start: start
            });
        }

        // Set the project's latest ruleset configuration.
        latestRulesetIdOf[projectId] = rulesetId;

        emit RulesetInitialized({
            rulesetId: rulesetId, projectId: projectId, basedOnId: baseRuleset.id, caller: msg.sender
        });
    }

    /// @notice Efficiently stores the provided intrinsic properties of a ruleset.
    /// @param rulesetId The `rulesetId` of the ruleset to pack and store for.
    /// @param projectId The ID of the project the ruleset belongs to.
    /// @param rulesetCycleNumber The cycle number of the ruleset.
    /// @param weight The weight of the ruleset.
    /// @param basedOnId The `rulesetId` of the ruleset this ruleset was based on.
    /// @param start The start time of this ruleset.
    function _packAndStoreIntrinsicPropertiesOf(
        uint256 rulesetId,
        uint256 projectId,
        uint256 rulesetCycleNumber,
        uint256 weight,
        uint256 basedOnId,
        uint256 start
    )
        internal
    {
        // `weight` in bits 0-111.
        uint256 packed = weight;

        // `basedOnId` in bits 112-159.
        packed |= basedOnId << 112;

        // `start` in bits 160-207.
        packed |= start << 160;

        // cycle number in bits 208-255.
        packed |= rulesetCycleNumber << 208;

        // Store the packed value.
        _packedIntrinsicPropertiesOf[projectId][rulesetId] = packed;
    }

    //*********************************************************************//
    // -------------------------- internal views ------------------------- //
    //*********************************************************************//

    /// @notice Clears any permanently sealed metadata flag bits from packed ruleset metadata.
    /// @param projectId The ID of the project whose sealed flags should be applied.
    /// @param metadata The raw packed ruleset metadata.
    /// @return The effective packed ruleset metadata with sealed flags cleared.
    function _applySealedMetadataMask(uint256 projectId, uint256 metadata) internal view returns (uint256) {
        if (metadata == 0) return 0;

        uint256 sealedMetadataMask = sealedFlagsOf[projectId] & JBSealedFlags.METADATA_FLAGS_MASK;
        return sealedMetadataMask != 0 ? metadata & ~sealedMetadataMask : metadata;
    }

    /// @notice The approval status of a given ruleset for a given project ID.
    /// @dev Callers must pass the raw stored `ruleset.metadata` so approval hooks inspect the exact queued ruleset.
    /// @param projectId The ID of the project the ruleset belongs to.
    /// @param ruleset The ruleset to get the approval status of.
    /// @return The approval status of the project.
    function _approvalStatusOf(uint256 projectId, JBRuleset memory ruleset) internal view returns (JBApprovalStatus) {
        // If there is no ruleset ID to check the approval hook of, the approval hook is empty.
        if (ruleset.basedOnId == 0) return JBApprovalStatus.Empty;

        // Read only the packed user properties to extract the approval hook address,
        // avoiding the cost of loading the full parent ruleset struct.
        uint256 packedUserProperties = _packedUserPropertiesOf[projectId][ruleset.basedOnId];
        // forge-lint: disable-next-line(unsafe-typecast)
        IJBRulesetApprovalHook approvalHook = IJBRulesetApprovalHook(address(uint160(packedUserProperties)));

        // If there is no approval hook, it's considered empty.
        if (approvalHook == IJBRulesetApprovalHook(address(0))) {
            return JBApprovalStatus.Empty;
        }

        // Return the approval hook's approval status.
        // Wrap in try/catch to prevent a reverting approval hook from permanently freezing the project.
        // Note: A malicious hook that consumes all gas (e.g. infinite loop) could still DoS via gas exhaustion.
        // This is accepted risk since the project owner chose their own approval hook.
        try approvalHook.approvalStatusOf({projectId: projectId, ruleset: ruleset}) returns (JBApprovalStatus status) {
            return status;
        } catch {
            return JBApprovalStatus.Failed;
        }
    }

    /// @notice The ID of the ruleset which has started and hasn't expired yet, whether or not it has been approved, for
    /// a given project. If approved, this is the active ruleset.
    /// @dev A value of 0 is returned if no ruleset was found.
    /// @dev Assumes the project has a latest ruleset.
    /// @param projectId The ID of the project to check for a currently approvable ruleset.
    /// @return The ID of a currently approvable ruleset if one exists, or 0 if one doesn't exist.
    function _currentlyApprovableRulesetIdOf(uint256 projectId) internal view returns (uint256) {
        // Get a reference to the project's latest ruleset.
        uint256 rulesetId = latestRulesetIdOf[projectId];

        // Get the struct for the latest ruleset (metadata not needed — only traversal fields are checked).
        JBRuleset memory ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: false});

        // Loop through all most recently queued rulesets until an approvable one is found, or we've proven one can't
        // exist.
        do {
            // If the latest ruleset is expired, return an empty ruleset.
            // A ruleset with a duration of 0 cannot expire.
            // forge-lint: disable-next-line(block-timestamp)
            if (ruleset.duration != 0 && block.timestamp >= ruleset.start + ruleset.duration) {
                return 0;
            }

            // Return the ruleset's `rulesetId` if it has started.
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp >= ruleset.start) {
                return ruleset.id;
            }

            ruleset = _getStructFor({projectId: projectId, rulesetId: ruleset.basedOnId, withMetadata: false});
        } while (ruleset.cycleNumber != 0);

        return 0;
    }

    /// @notice Reverts if queueing a ruleset or any of its metadata flags violates the project's one-way seals.
    /// @param projectId The ID of the project to check seals for.
    /// @param metadata The packed metadata of the ruleset being queued.
    function _enforceSealsForQueue(uint256 projectId, uint256 metadata) internal view {
        uint256 sealedFlags = sealedFlagsOf[projectId];

        // Block all new rulesets if queueing itself has been permanently sealed.
        if ((sealedFlags & JBSealedFlags.QUEUE_RULESETS) != 0) {
            revert JBRulesets_RulesetQueueSealed(projectId);
        }

        // Reject any metadata flags that have been permanently sealed off for this project.
        uint256 conflicting = metadata & (sealedFlags & JBSealedFlags.METADATA_FLAGS_MASK);
        if (conflicting != 0) {
            revert JBRulesets_SealedFlagEnabled({projectId: projectId, conflictingFlags: conflicting});
        }
    }

    /// @notice Unpack a ruleset's packed stored values into a struct with raw stored metadata.
    /// @dev When `withMetadata` is false, one cold SLOAD (~2,100 gas) is skipped — use this for linked-list traversal
    /// where only id, start, duration, basedOnId, etc. are needed. Does not apply `_applySealedMetadataMask` so
    /// internal approval hook checks receive the exact stored metadata; external read paths apply the seal mask before
    /// returning.
    /// @param projectId The ID of the project the ruleset belongs to.
    /// @param rulesetId The ID of the ruleset to get the struct for.
    /// @param withMetadata Whether to load the packed metadata from storage.
    /// @return ruleset The ruleset struct (`metadata` is 0 when `withMetadata` is false).
    function _getStructFor(
        uint256 projectId,
        uint256 rulesetId,
        bool withMetadata
    )
        internal
        view
        returns (JBRuleset memory ruleset)
    {
        // Return an empty ruleset if the specified `rulesetId` is 0.
        if (rulesetId == 0) return ruleset;

        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.id = uint48(rulesetId);

        uint256 packedIntrinsicProperties = _packedIntrinsicPropertiesOf[projectId][rulesetId];

        // `weight` in bits 0-111 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.weight = uint112(packedIntrinsicProperties);
        // `basedOnId` in bits 112-159 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.basedOnId = uint48(packedIntrinsicProperties >> 112);
        // `start` in bits 160-207 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.start = uint48(packedIntrinsicProperties >> 160);
        // `cycleNumber` in bits 208-255 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.cycleNumber = uint48(packedIntrinsicProperties >> 208);

        uint256 packedUserProperties = _packedUserPropertiesOf[projectId][rulesetId];

        // approval hook in bits 0-159 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.approvalHook = IJBRulesetApprovalHook(address(uint160(packedUserProperties)));
        // `duration` in bits 160-191 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.duration = uint32(packedUserProperties >> 160);
        // weight cut percent in bits 192-223 bits.
        // forge-lint: disable-next-line(unsafe-typecast)
        ruleset.weightCutPercent = uint32(packedUserProperties >> 192);

        // Load raw stored metadata only when needed — saves one cold SLOAD (~2,100 gas) for traversal-only paths.
        if (withMetadata) ruleset.metadata = _metadataOf[projectId][rulesetId];
    }

    /// @notice A simulated view of the ruleset that would be created if the provided one cycled over (if the project
    /// doesn't queue a new ruleset).
    /// @dev Returns an empty ruleset if a ruleset can't be simulated based on the provided one.
    /// @dev Assumes a simulated ruleset will never be based on a ruleset with a duration of 0.
    /// @param projectId The ID of the project of the ruleset.
    /// @param baseRuleset The ruleset that the simulated ruleset should be based on.
    /// @param allowMidRuleset A flag indicating if the simulated ruleset is allowed to already be mid ruleset.
    /// @return A simulated ruleset struct: the next ruleset by default. This will be overwritten if a new ruleset is
    /// queued for the project.
    function _simulateCycledRulesetBasedOn(
        uint256 projectId,
        JBRuleset memory baseRuleset,
        bool allowMidRuleset
    )
        internal
        view
        returns (JBRuleset memory)
    {
        // Get the distance from the current time to the start of the next possible ruleset.
        // If the simulated ruleset must not yet have started, the start time of the simulated ruleset must be in the
        // future.
        uint256 mustStartAtOrAfter = !allowMidRuleset
            ? block.timestamp + 1
            // forge-lint: disable-next-line(block-timestamp)
            : baseRuleset.duration >= block.timestamp ? 1 : block.timestamp - baseRuleset.duration + 1;

        // Calculate what the start time should be.
        uint256 start = deriveStartFrom({
            baseRulesetStart: baseRuleset.start,
            baseRulesetDuration: baseRuleset.duration,
            mustStartAtOrAfter: mustStartAtOrAfter
        });

        // Calculate what the cycle number should be.
        uint256 rulesetCycleNumber = deriveCycleNumberFrom({
            baseRulesetCycleNumber: baseRuleset.cycleNumber,
            baseRulesetStart: baseRuleset.start,
            baseRulesetDuration: baseRuleset.duration,
            start: start
        });

        return JBRuleset({
            // forge-lint: disable-next-line(unsafe-typecast)
            cycleNumber: uint48(rulesetCycleNumber),
            id: baseRuleset.id,
            basedOnId: baseRuleset.basedOnId,
            // forge-lint: disable-next-line(unsafe-typecast)
            start: uint48(start),
            duration: baseRuleset.duration,
            weight: uint112(
                deriveWeightFrom({
                    projectId: projectId,
                    baseRulesetStart: baseRuleset.start,
                    baseRulesetDuration: baseRuleset.duration,
                    baseRulesetWeight: baseRuleset.weight,
                    baseRulesetWeightCutPercent: baseRuleset.weightCutPercent,
                    baseRulesetCacheId: baseRuleset.id,
                    start: start
                })
            ),
            weightCutPercent: baseRuleset.weightCutPercent,
            approvalHook: baseRuleset.approvalHook,
            metadata: _applySealedMetadataMask({projectId: projectId, metadata: baseRuleset.metadata})
        });
    }

    /// @notice The ruleset up next for a project, if one exists, whether or not that ruleset has been approved.
    /// @dev A value of 0 is returned if no ruleset was found.
    /// @dev Assumes the project has a `latestRulesetIdOf` value.
    /// @param projectId The ID of the project to check for an upcoming approvable ruleset.
    /// @return rulesetId The `rulesetId` of the upcoming approvable ruleset if one exists, or 0 if one doesn't exist.
    function _upcomingApprovableRulesetIdOf(uint256 projectId) internal view returns (uint256 rulesetId) {
        // Get a reference to the ID of the project's latest ruleset.
        rulesetId = latestRulesetIdOf[projectId];

        // Get the struct for the latest ruleset (metadata not needed — only traversal fields are checked).
        JBRuleset memory ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: false});

        // There is no upcoming ruleset if the latest ruleset has already started.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp >= ruleset.start) return 0;

        // If this is the first ruleset, it is queued.
        if (ruleset.cycleNumber == 1) return rulesetId;

        // Get a reference to the ID of the ruleset the latest ruleset was based on.
        uint256 basedOnId = ruleset.basedOnId;

        // Get the necessary properties for the base ruleset.
        JBRuleset memory baseRuleset;

        // Find the base ruleset that is not still queued.
        while (true) {
            baseRuleset = _getStructFor({projectId: projectId, rulesetId: basedOnId, withMetadata: false});

            // If the base ruleset starts in the future,
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < baseRuleset.start) {
                // Set the `rulesetId` to the one found.
                rulesetId = baseRuleset.id;
                // Check the ruleset it was based on in the next iteration.
                basedOnId = baseRuleset.basedOnId;
            } else {
                // Break out of the loop when a base ruleset which has already started is found.
                break;
            }
        }

        // Get the ruleset struct for the ID found (metadata not needed — only `start` and `duration` are checked).
        ruleset = _getStructFor({projectId: projectId, rulesetId: rulesetId, withMetadata: false});

        // If the latest ruleset doesn't start until after another base ruleset return 0.
        // forge-lint: disable-next-line(block-timestamp)
        if (baseRuleset.duration != 0 && block.timestamp < ruleset.start - baseRuleset.duration) {
            return 0;
        }
    }
}
