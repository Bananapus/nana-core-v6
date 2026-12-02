// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @custom:member operator The address to grant permissions to.
/// @custom:member projectId The ID of the project to scope the permissions to. Cannot be 0 (wildcard).
/// @custom:member permissionIds The IDs of the permissions to additively grant. Cannot include 0 or ROOT (1).
/// @custom:member expiresAt The timestamp after which the granted permissions expire. Pass 0 for no expiration.
/// @custom:member nonce An unordered single-use nonce for replay protection, tracked in a bitmap per account.
/// @custom:member deadline The timestamp after which the signature is no longer valid.
struct JBSignedPermissionsData {
    address operator;
    uint64 projectId;
    uint8[] permissionIds;
    uint48 expiresAt;
    uint256 nonce;
    uint48 deadline;
}
