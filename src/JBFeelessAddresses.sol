// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {IJBFeelessAddresses} from "./interfaces/IJBFeelessAddresses.sol";
import {IJBFeelessHook} from "./interfaces/IJBFeelessHook.sol";

/// @notice A registry of addresses exempt from the protocol's 2.5% fee. Feeless addresses don't incur fees on
/// payouts they receive, surplus allowance they use, or cash outs where they are the beneficiary.
/// @dev All feeless status is managed by the contract owner (typically the protocol multisig).
/// @dev `projectId = 0` is the wildcard — an address feeless for project 0 is feeless for ALL projects.
contract JBFeelessAddresses is Ownable, IJBFeelessAddresses, IERC165 {
    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when attempting to accept a pending feeless hook before its activation delay has elapsed.
    error JBFeelessAddresses_FeelessHookDelayNotElapsed(uint48 activateAt, uint256 currentTimestamp);

    /// @notice Thrown when the provided feeless hook does not support the `IJBFeelessHook` interface.
    error JBFeelessAddresses_InvalidFeelessHook(IJBFeelessHook hook);

    /// @notice Thrown when attempting to accept a pending feeless hook when none has been proposed.
    error JBFeelessAddresses_NoPendingFeelessHook();

    //*********************************************************************//
    // ------------------------- public constants ------------------------ //
    //*********************************************************************//

    /// @notice The minimum delay between proposing a non-zero feeless hook and activating it.
    uint256 public constant override FEELESS_HOOK_DELAY = 7 days;

    //*********************************************************************//
    // --------------------- public stored properties -------------------- //
    //*********************************************************************//

    /// @notice Optional hook consulted (in addition to the static mappings) when computing feeless status.
    /// @dev OR'd with the mappings — the hook can only widen the feeless set, never shrink it. `address(0)` disables
    /// hook consultation.
    IJBFeelessHook public override feelessHook;

    /// @notice The feeless hook currently queued for activation after `pendingFeelessHookActivateAt`.
    /// @dev `address(0)` means no proposal is pending.
    IJBFeelessHook public override pendingFeelessHook;

    /// @notice The earliest timestamp at which `pendingFeelessHook` may be activated via `acceptFeelessHook`.
    uint48 public override pendingFeelessHookActivateAt;

    //*********************************************************************//
    // -------------------- internal stored properties ------------------- //
    //*********************************************************************//

    /// @notice Raw feeless status per project per address.
    /// @dev `projectId = 0` stores the global (all-project) feeless status.
    /// @custom:param projectId The ID of the project. A `projectId` of 0 is the global (all-project) key.
    /// @custom:param addr The address whose feeless status is being stored.
    mapping(uint256 projectId => mapping(address addr => bool)) internal _isFeelessFor;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param owner This contract's owner.
    constructor(address owner) Ownable(owner) {}

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Activates the pending feeless hook once its activation delay has elapsed.
    /// @dev Can only be called by this contract's owner (typically the protocol multisig). Reverts if no hook is
    /// pending or if `block.timestamp < pendingFeelessHookActivateAt`.
    function acceptFeelessHook() external virtual override onlyOwner {
        // Require a pending proposal before activating.
        IJBFeelessHook hook = pendingFeelessHook;
        if (address(hook) == address(0)) revert JBFeelessAddresses_NoPendingFeelessHook();

        // Enforce the 7-day waiting period so projects and users can observe a new hook before it takes effect.
        uint48 activateAt = pendingFeelessHookActivateAt;
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < activateAt) {
            revert JBFeelessAddresses_FeelessHookDelayNotElapsed({
                activateAt: activateAt, currentTimestamp: block.timestamp
            });
        }

        // Activate the hook and clear the pending proposal.
        feelessHook = hook;
        delete pendingFeelessHook;
        delete pendingFeelessHookActivateAt;

        emit SetFeelessHook({hook: hook, caller: _msgSender()});
    }

    /// @notice Proposes a new non-zero feeless hook for activation after `FEELESS_HOOK_DELAY`, or immediately disables
    /// the active hook and clears any pending proposal when `address(0)` is passed.
    /// @dev Can only be called by this contract's owner (typically the protocol multisig). Passing `address(0)` takes
    /// effect immediately without waiting for `FEELESS_HOOK_DELAY` so a misbehaving hook can be disabled right away.
    /// Non-zero hooks must report ERC-165 support for `IJBFeelessHook` or this call reverts.
    /// @param hook The new hook to queue, or `address(0)` to immediately disable hook consultation and clear any
    /// pending proposal.
    function proposeFeelessHook(IJBFeelessHook hook) external virtual override onlyOwner {
        // Clearing to `address(0)` takes effect immediately so an emergency disable of a buggy hook is never delayed.
        if (address(hook) == address(0)) {
            delete pendingFeelessHook;
            delete pendingFeelessHookActivateAt;
            feelessHook = IJBFeelessHook(address(0));

            emit SetFeelessHook({hook: hook, caller: _msgSender()});
            return;
        }

        // Verify the proposed hook implements `IJBFeelessHook` before starting the activation delay.
        if (!hook.supportsInterface(type(IJBFeelessHook).interfaceId)) {
            revert JBFeelessAddresses_InvalidFeelessHook(hook);
        }

        // Queue the hook for activation after `FEELESS_HOOK_DELAY`. Casting to `uint48` is safe for millions of years.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint48 activateAt = uint48(block.timestamp + FEELESS_HOOK_DELAY);
        pendingFeelessHook = hook;
        pendingFeelessHookActivateAt = activateAt;

        emit ProposeFeelessHook({hook: hook, activateAt: activateAt, caller: _msgSender()});
    }

    /// @notice Add or remove an address from a project's fee-exempt list.
    /// @dev Can only be called by this contract's owner (typically the protocol multisig).
    /// @dev Use `projectId = 0` to set the global (all-project) feeless status.
    /// @param projectId The ID of the project. 0 means all projects.
    /// @param addr The address to set as feeless or not feeless for the project.
    /// @param flag Whether the address should be feeless for the project (`true`) or not (`false`).
    function setFeelessAddressFor(uint256 projectId, address addr, bool flag) external virtual override onlyOwner {
        _isFeelessFor[projectId][addr] = flag;

        emit SetFeelessAddress({projectId: projectId, addr: addr, isFeeless: flag, caller: _msgSender()});
    }

    //*********************************************************************//
    // ------------------------- external views -------------------------- //
    //*********************************************************************//

    /// @notice Returns whether the specified address is feeless for a specific project, providing the outer caller
    /// of the fee-bearing operation so hooks can scope grants by who initiated the action.
    /// @dev The static admin-set mappings are caller-agnostic and always apply. The hook (if set) receives `caller`
    /// (typically the terminal's `_msgSender()`) and may use it to narrow its grant — e.g. grant an ecosystem
    /// router feeless cash-outs only when the router itself is the caller, not when it appears as a split recipient
    /// of someone else's payout. Hook is invoked via try/catch — a reverting hook is treated as `false`.
    /// @param addr The address to check.
    /// @param projectId The ID of the project to check.
    /// @param caller The outer caller (typically the terminal's `_msgSender()`). Pass `address(0)` for lookups
    /// without caller context.
    /// @return A flag indicating whether the address is feeless.
    function isFeelessFor(address addr, uint256 projectId, address caller) external view override returns (bool) {
        // Static grants are administrative and do not depend on who triggered the fee-bearing operation.
        if (_isFeelessFor[0][addr] || _isFeelessFor[projectId][addr]) return true;

        IJBFeelessHook hook = feelessHook;
        if (address(hook) == address(0)) return false;

        // Hook grants are optional and caller-aware; a reverting hook is treated as "not feeless".
        try hook.isFeeless({projectId: projectId, addr: addr, caller: caller}) returns (bool result) {
            return result;
        } catch {
            return false;
        }
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice Indicates whether this contract adheres to the specified interface.
    /// @dev See {IERC165-supportsInterface}.
    /// @param interfaceId The ID of the interface to check for adherence to.
    /// @return A flag indicating if the provided interface ID is supported.
    function supportsInterface(bytes4 interfaceId) public view virtual override returns (bool) {
        return interfaceId == type(IJBFeelessAddresses).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}
