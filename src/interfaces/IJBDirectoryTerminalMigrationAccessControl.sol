// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Provides the directory with an access control check for migrating or removing a project's terminals.
interface IJBDirectoryTerminalMigrationAccessControl {
    /// @notice Returns whether a project's terminals can currently be migrated or removed.
    /// @param projectId The ID of the project to check.
    /// @return A flag indicating whether terminal migration is allowed.
    function terminalMigrationAllowed(uint256 projectId) external view returns (bool);
}
