// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {JBPermissionsData} from "./../structs/JBPermissionsData.sol";
import {JBSignedPermissionsData} from "./../structs/JBSignedPermissionsData.sol";

/// @notice Interface for the protocol's permission system. Allows any address to authorize operators to perform
/// specific actions on its behalf, scoped to individual projects or globally (wildcard project ID 0), with optional
/// expiration timestamps, per-project revocation epochs, and EIP-712 / ERC-1271 signed permission grants.
interface IJBPermissions {
    /// @notice All permissions for an account on a project (and any pending signed grants for that project) were
    /// invalidated by incrementing the revocation epoch.
    /// @param account The account whose permissions were revoked.
    /// @param projectId The project ID whose revocation epoch was incremented (0 revokes wildcard grants).
    /// @param revocationEpoch The new revocation epoch.
    /// @param caller The address that triggered the revocation.
    event AllPermissionsRevoked(
        address indexed account, uint256 indexed projectId, uint32 revocationEpoch, address caller
    );

    /// @notice Unordered signed-permission nonces were invalidated by an account.
    /// @param account The account whose nonces were invalidated.
    /// @param wordPos The bitmap word position updated.
    /// @param mask The bitmask of invalidated nonces within the word.
    /// @param caller The address that invalidated the nonces.
    event NoncesInvalidated(address indexed account, uint256 indexed wordPos, uint256 mask, address caller);

    /// @notice Permissions were additively granted to an operator via an account's EIP-712 / ERC-1271 signature.
    /// @param operator The operator that received the permissions.
    /// @param account The account that signed the grant.
    /// @param projectId The project ID the permissions are scoped to.
    /// @param permissionIds The permission IDs signed in this grant.
    /// @param packed The resulting active packed permissions bitmap after the additive merge.
    /// @param expiresAt The resulting expiration timestamp of the grant (0 if non-expiring).
    /// @param nonce The single-use nonce consumed by this grant.
    /// @param caller The address that submitted the signed grant.
    event OperatorPermissionsGrantedBySig(
        address indexed operator,
        address indexed account,
        uint256 indexed projectId,
        uint8[] permissionIds,
        uint256 packed,
        uint48 expiresAt,
        uint256 nonce,
        address caller
    );

    /// @notice Permissions were set for an operator on behalf of an account.
    /// @param operator The operator whose permissions were set.
    /// @param account The account the permissions are for.
    /// @param projectId The project ID the permissions are scoped to.
    /// @param permissionIds The permission IDs that were set.
    /// @param packed The packed permissions bitmap.
    /// @param expiresAt The expiration timestamp of the grant (0 if non-expiring or cleared).
    /// @param caller The address that set the permissions.
    event OperatorPermissionsSet(
        address indexed operator,
        address indexed account,
        uint256 indexed projectId,
        uint8[] permissionIds,
        uint256 packed,
        uint48 expiresAt,
        address caller
    );

    /// @notice Returns the EIP-712 domain separator for this contract and chain.
    function DOMAIN_SEPARATOR() external view returns (bytes32);

    /// @notice The EIP-712 typehash for `grantPermissionsForBySig`.
    function GRANT_PERMISSIONS_TYPEHASH() external view returns (bytes32);

    /// @notice The maximum valid permission ID (inclusive).
    function MAX_PERMISSION_ID() external view returns (uint256);

    /// @notice The project ID considered a wildcard, granting permissions to all projects.
    function WILDCARD_PROJECT_ID() external view returns (uint256);

    /// @notice Checks if an operator has a specific active permission for an account and project.
    /// @param operator The operator to check.
    /// @param account The account the operator acts on behalf of.
    /// @param projectId The project ID the permission is scoped to. 0 represents all projects.
    /// @param permissionId The permission ID to check for.
    /// @param includeRoot Whether to return true if the operator has the ROOT permission.
    /// @param includeWildcardProjectId Whether to return true if the operator has the permission on project ID 0.
    /// @return A flag indicating whether the operator has the specified permission.
    function hasPermission(
        address operator,
        address account,
        uint256 projectId,
        uint256 permissionId,
        bool includeRoot,
        bool includeWildcardProjectId
    )
        external
        view
        returns (bool);

    /// @notice Checks if an operator has all of the specified active permissions for an account and project.
    /// @param operator The operator to check.
    /// @param account The account the operator acts on behalf of.
    /// @param projectId The project ID the permissions are scoped to. 0 represents all projects.
    /// @param permissionIds An array of permission IDs to check for.
    /// @param includeRoot Whether to return true if the operator has the ROOT permission.
    /// @param includeWildcardProjectId Whether to return true if the operator has the permissions on project ID 0.
    /// @return A flag indicating whether the operator has all of the specified permissions.
    function hasPermissions(
        address operator,
        address account,
        uint256 projectId,
        uint256[] calldata permissionIds,
        bool includeRoot,
        bool includeWildcardProjectId
    )
        external
        view
        returns (bool);

    /// @notice Returns the unordered nonce bitmap word for an account.
    /// @param account The account to check.
    /// @param wordPos The bitmap word position (`nonce >> 8`).
    /// @return The 256-bit nonce usage bitmap for the word.
    function nonceBitmapOf(address account, uint256 wordPos) external view returns (uint256);

    /// @notice Returns full stored grant metadata and active status for an operator, account, and project.
    /// @param operator The address of the operator.
    /// @param account The address of the account operated on behalf of.
    /// @param projectId The project ID the permissions are scoped to.
    /// @return permissions The stored permission bitmap bits (before checking epoch or expiration).
    /// @return expiresAt The stored expiration timestamp (0 if non-expiring).
    /// @return epoch The revocation epoch under which the grant was stored.
    /// @return isActive Whether the grant is currently non-empty, matches the active epoch, and has not expired.
    function permissionGrantOf(
        address operator,
        address account,
        uint256 projectId
    )
        external
        view
        returns (uint256 permissions, uint48 expiresAt, uint32 epoch, bool isActive);

    /// @notice Returns the active packed permissions bitmap that an operator has for an account and project.
    /// @dev Returns 0 if the stored grant has expired or belongs to a previous revocation epoch.
    /// @param operator The address of the operator.
    /// @param account The address of the account operated on behalf of.
    /// @param projectId The project ID the permissions are scoped to. 0 is a wildcard for all projects.
    /// @return The active packed permissions as a uint256 bitmap.
    function permissionsOf(address operator, address account, uint256 projectId) external view returns (uint256);

    /// @notice Returns the current revocation epoch for an account and project.
    /// @param account The account to check.
    /// @param projectId The project ID to check (0 for wildcard grants).
    /// @return The current revocation epoch.
    function revocationEpochOf(address account, uint256 projectId) external view returns (uint32);

    /// @notice Additively grants non-ROOT, non-wildcard permissions to an operator using an account's EIP-712 or
    /// ERC-1271 signature.
    /// @param account The account signing the permission grant.
    /// @param signedPermissions The operator, project, permission IDs, expiration, nonce, and deadline.
    /// @param signature An ECDSA signature (if `account` has no code) or ERC-1271 signature (if `account` has code).
    function grantPermissionsForBySig(
        address account,
        JBSignedPermissionsData calldata signedPermissions,
        bytes calldata signature
    )
        external;

    /// @notice Invalidates one or more unordered signed-permission nonces for the caller.
    /// @param wordPos The bitmap word position (`nonce >> 8`).
    /// @param mask The bitmask of nonces to mark as used within the word.
    function invalidateNonces(uint256 wordPos, uint256 mask) external;

    /// @notice Increments an account's revocation epoch for a project, immediately invalidating every active grant
    /// and every unspent signed grant for that account and project.
    /// @dev Only the account itself can call this function. Pass `projectId = 0` to revoke wildcard grants.
    /// @param account The account revoking its permissions.
    /// @param projectId The project ID to revoke permissions for.
    function revokeAllPermissionsFor(address account, uint256 projectId) external;

    /// @notice Sets non-expiring permissions for an operator on behalf of an account.
    /// @param account The account setting its operator's permissions.
    /// @param permissionsData The data specifying the permissions to grant to the operator.
    function setPermissionsFor(address account, JBPermissionsData calldata permissionsData) external;

    /// @notice Sets permissions with an optional expiration timestamp for an operator on behalf of an account.
    /// @param account The account setting its operator's permissions.
    /// @param permissionsData The data specifying the permissions to grant to the operator.
    /// @param expiresAt The timestamp after which the grant expires, or 0 for no expiration.
    function setPermissionsFor(address account, JBPermissionsData calldata permissionsData, uint48 expiresAt) external;
}
