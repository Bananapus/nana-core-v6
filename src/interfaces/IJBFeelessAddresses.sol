// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IJBFeelessHook} from "./IJBFeelessHook.sol";

/// @notice Tracks addresses that are exempt from fees, both globally and on a per-project basis.
/// @dev `projectId = 0` is the wildcard — an address feeless for project 0 is feeless for ALL projects.
interface IJBFeelessAddresses {
    /// @notice A new non-zero feeless hook was proposed and is waiting for its activation delay to elapse.
    /// @param hook The proposed feeless hook.
    /// @param activateAt The earliest timestamp at which `acceptFeelessHook` can activate the hook.
    /// @param caller The address that proposed the hook.
    event ProposeFeelessHook(IJBFeelessHook indexed hook, uint48 activateAt, address caller);

    /// @notice An address's feeless status was set for a project (or globally if projectId is 0).
    /// @param projectId The project the feeless status applies to. 0 means all projects.
    /// @param addr The address whose feeless status was set.
    /// @param isFeeless Whether the address is feeless.
    /// @param caller The address that set the feeless status.
    event SetFeelessAddress(uint256 indexed projectId, address indexed addr, bool indexed isFeeless, address caller);

    /// @notice The optional owner-set hook that can grant feeless status. Set to the zero address to disable.
    /// @param hook The new feeless hook. The zero address disables hook consultation.
    /// @param caller The address that set the hook.
    event SetFeelessHook(IJBFeelessHook indexed hook, address caller);

    /// @notice The minimum delay between proposing a non-zero feeless hook and activating it.
    function FEELESS_HOOK_DELAY() external view returns (uint256);

    /// @notice The optional hook consulted (in addition to the static mappings) when computing feeless status.
    /// @dev `address(0)` means no hook is set.
    function feelessHook() external view returns (IJBFeelessHook);

    /// @notice Returns whether the specified address is feeless for a specific project, providing the outer caller
    /// of the fee-bearing operation so hooks can scope grants by who initiated the action.
    /// @dev Static admin-set mappings are op-agnostic and always apply. The hook (if set) receives `caller` and may
    /// use it to scope its grant (e.g. an ecosystem router can be feeless only when it itself is the caller).
    /// @param addr The address to check.
    /// @param projectId The ID of the project to check.
    /// @param caller The outer caller (typically the terminal's `_msgSender()`). Pass `address(0)` for lookups
    /// without caller context.
    /// @return A flag indicating whether the address is feeless.
    function isFeelessFor(address addr, uint256 projectId, address caller) external view returns (bool);

    /// @notice The feeless hook currently queued for activation after `pendingFeelessHookActivateAt`.
    /// @dev `address(0)` means no proposal is pending.
    function pendingFeelessHook() external view returns (IJBFeelessHook);

    /// @notice The earliest timestamp at which `pendingFeelessHook` may be activated via `acceptFeelessHook`.
    function pendingFeelessHookActivateAt() external view returns (uint48);

    /// @notice Activates the pending feeless hook once `pendingFeelessHookActivateAt` has elapsed.
    function acceptFeelessHook() external;

    /// @notice Proposes a new non-zero feeless hook for activation after `FEELESS_HOOK_DELAY`, or immediately disables
    /// the active hook and clears any pending proposal when `address(0)` is passed.
    /// @param hook The new hook to queue, or `address(0)` to immediately disable hook consultation and clear any
    /// pending proposal.
    function proposeFeelessHook(IJBFeelessHook hook) external;

    /// @notice Sets whether an address is feeless for a specific project.
    /// @param projectId The ID of the project. 0 means all projects.
    /// @param addr The address to set the feeless status of.
    /// @param flag A flag indicating whether the address should be feeless for the project.
    function setFeelessAddressFor(uint256 projectId, address addr, bool flag) external;
}
