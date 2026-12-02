// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {JBPermissionIds} from "@bananapus/permission-ids-v6/src/JBPermissionIds.sol";
import {ERC2771Context} from "@openzeppelin/contracts/metatx/ERC2771Context.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import {IJBPermissions} from "./interfaces/IJBPermissions.sol";
import {JBPermissionsData} from "./structs/JBPermissionsData.sol";
import {JBSignedPermissionsData} from "./structs/JBSignedPermissionsData.sol";

/// @notice The permission system for Juicebox. Any address can authorize another address (an "operator") to perform
/// specific actions on its behalf — like queuing rulesets, distributing payouts, or managing terminals.
/// @dev Each grant is stored in a single `uint256` slot packing permission bits `[0..175]`, a 32-bit revocation epoch
/// `[176..207]`, and a 48-bit expiration timestamp `[208..255]` (`0` = never expires). Project ID 0 is a wildcard that
/// grants an operator access across all projects — use with caution.
/// @dev The ROOT permission (ID 1) implicitly grants every other permission for the scoped project. Signed permission
/// grants via `grantPermissionsForBySig` support both EOA ECDSA signatures and ERC-1271 smart-account signatures
/// (including Safes, ERC-4337, EIP-7702, and post-quantum validators), never permit ROOT or wildcard project ID 0, and
/// bind the account's current revocation epoch so `revokeAllPermissionsFor` invalidates both active grants and pending
/// signatures in one transaction.
contract JBPermissions is ERC2771Context, EIP712, IJBPermissions {
    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when a delegated ROOT operator attempts to set an expiration later than its own ROOT grant.
    error JBPermissions_ExpiryExceedsDelegator(uint48 expiresAt, uint48 maxExpiresAt);

    /// @notice Thrown when setting or signing a non-empty grant whose expiration timestamp is already in the past.
    error JBPermissions_GrantExpired(uint48 expiresAt, uint256 currentTimestamp);

    /// @notice Thrown when an additive signed grant would either escalate a permission's lifetime beyond what was
    /// signed or shorten an existing active grant.
    error JBPermissions_GrantExpiryConflict(uint48 signedExpiresAt, uint48 existingExpiresAt);

    /// @notice Thrown when signature verification fails for the target account.
    error JBPermissions_InvalidSignature(address account);

    /// @notice Thrown when a signed grant specifies an empty set of permission IDs.
    error JBPermissions_NoPermissions();

    /// @notice Thrown when attempting to set the reserved permission ID 0.
    error JBPermissions_NoZeroPermission(address account, address operator, uint256 projectId);

    /// @notice Thrown when a signed grant attempts to reuse a consumed or invalidated nonce.
    error JBPermissions_NonceAlreadyUsed(address account, uint256 nonce);

    /// @notice Thrown when a permission ID exceeds `MAX_PERMISSION_ID` (175).
    error JBPermissions_PermissionIdOutOfBounds(uint256 permissionId);

    /// @notice Thrown when a signed grant attempts to grant the ROOT permission (ID 1).
    error JBPermissions_RootNotAllowed();

    /// @notice Thrown when a signed permission grant is submitted after its deadline.
    error JBPermissions_SignatureExpired(uint48 deadline, uint256 currentTimestamp);

    /// @notice Thrown when the caller is not the account and lacks authority to modify permissions on its behalf.
    error JBPermissions_Unauthorized(address account, address operator, uint256 projectId, uint256 permissionId);

    /// @notice Thrown when a signed grant targets the wildcard project ID 0.
    error JBPermissions_WildcardNotAllowed();

    /// @notice Thrown when a signed grant specifies the zero address as the operator.
    error JBPermissions_ZeroOperator();

    //*********************************************************************//
    // ------------------------- public constants ------------------------ //
    //*********************************************************************//

    /// @notice The EIP-712 typehash for `grantPermissionsForBySig`.
    bytes32 public constant override GRANT_PERMISSIONS_TYPEHASH = keccak256(
        "GrantPermissions(address account,address operator,uint64 projectId,uint8[] permissionIds,uint48 expiresAt,uint256 nonce,uint48 deadline,uint32 revocationEpoch)"
    );

    /// @notice The maximum valid permission ID (inclusive). Bits 0..175 store permission flags; bits 176..255 store
    /// revocation epoch and expiration metadata.
    uint256 public constant override MAX_PERMISSION_ID = 175;

    /// @notice Project ID 0 acts as a wildcard for permissions across all projects owned by the account.
    /// @dev Setting permissions for project ID 0 is powerful and should be done carefully.
    uint256 public constant override WILDCARD_PROJECT_ID = 0;

    //*********************************************************************//
    // ------------------------ private constants ------------------------ //
    //*********************************************************************//

    /// @notice Bitmask for extracting the 32-bit revocation epoch after shifting.
    uint256 private constant _EPOCH_MASK = type(uint32).max;

    /// @notice Bit offset of the 32-bit revocation epoch within the packed slot.
    uint256 private constant _EPOCH_OFFSET = 176;

    /// @notice Bit offset of the 48-bit expiration timestamp within the packed slot.
    uint256 private constant _EXPIRES_AT_OFFSET = 208;

    /// @notice Bitmask for extracting the 176-bit permission bitmap `[0..175]`.
    uint256 private constant _PERMISSIONS_MASK = (uint256(1) << 176) - 1;

    //*********************************************************************//
    // --------------------- public stored properties -------------------- //
    //*********************************************************************//

    /// @notice Unordered single-use nonce bitmap per account for `grantPermissionsForBySig`.
    /// @custom:param account The signing account.
    /// @custom:param wordPos The word position (`nonce >> 8`).
    mapping(address account => mapping(uint256 wordPos => uint256)) public override nonceBitmapOf;

    /// @notice The current revocation epoch for an account and project. Incrementing this invalidates all active
    /// grants and pending signatures scoped to that `(account, projectId)` pair.
    /// @custom:param account The account whose grants are versioned.
    /// @custom:param projectId The project ID scope (0 for wildcard grants).
    mapping(address account => mapping(uint256 projectId => uint32)) public override revocationEpochOf;

    //*********************************************************************//
    // -------------------- internal stored properties ------------------- //
    //*********************************************************************//

    /// @notice Raw packed grant slots: `[0..175]` permission bits, `[176..207]` uint32 epoch, `[208..255]` uint48
    /// expiresAt.
    mapping(address operator => mapping(address account => mapping(uint256 projectId => uint256))) internal
        _permissionsOf;

    //*********************************************************************//
    // ---------------------------- constructor -------------------------- //
    //*********************************************************************//

    /// @param trustedForwarder The trusted forwarder for the ERC2771Context.
    constructor(address trustedForwarder) ERC2771Context(trustedForwarder) EIP712("JBPermissions", "1") {}

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Additively grants non-ROOT, non-wildcard permissions to an operator using an account's EIP-712 or
    /// ERC-1271 signature.
    /// @dev Supports EOA ECDSA signatures (when `account.code.length == 0`) and ERC-1271 contract signatures (when
    /// `account.code.length > 0`) via `SignatureChecker.isValidSignatureNowCalldata`. Reverts if merging with an
    /// existing active grant would silently escalate any permission's lifetime or shorten an existing active grant.
    /// @param account The account signing the permission grant.
    /// @param signedPermissions The operator, project, permission IDs, expiration, nonce, and deadline.
    /// @param signature The EIP-712 ECDSA or ERC-1271 signature produced by `account`.
    function grantPermissionsForBySig(
        address account,
        JBSignedPermissionsData calldata signedPermissions,
        bytes calldata signature
    )
        external
        override
    {
        // Reject zero account or zero operator.
        if (account == address(0)) revert JBPermissions_InvalidSignature(account);
        if (signedPermissions.operator == address(0)) revert JBPermissions_ZeroOperator();

        // Enforce signature deadline and grant expiration.
        if (block.timestamp > signedPermissions.deadline) {
            revert JBPermissions_SignatureExpired({
                deadline: signedPermissions.deadline, currentTimestamp: block.timestamp
            });
        }
        if (signedPermissions.expiresAt != 0 && block.timestamp > signedPermissions.expiresAt) {
            revert JBPermissions_GrantExpired({
                expiresAt: signedPermissions.expiresAt, currentTimestamp: block.timestamp
            });
        }

        // Signed grants cannot target wildcard project ID 0.
        if (signedPermissions.projectId == WILDCARD_PROJECT_ID) revert JBPermissions_WildcardNotAllowed();

        // Pack the requested permission IDs and validate bounds and restrictions.
        uint256 newBits = _packedPermissions(signedPermissions.permissionIds);
        if (newBits == 0) revert JBPermissions_NoPermissions();
        if (_includesPermission({permissions: newBits, permissionId: 0})) {
            revert JBPermissions_NoZeroPermission({
                account: account, operator: signedPermissions.operator, projectId: signedPermissions.projectId
            });
        }
        if (_includesPermission({permissions: newBits, permissionId: JBPermissionIds.ROOT})) {
            revert JBPermissions_RootNotAllowed();
        }

        // Reject already-used nonces before making an external signature-check call.
        if (_isNonceUsed({account: account, nonce: signedPermissions.nonce})) {
            revert JBPermissions_NonceAlreadyUsed({account: account, nonce: signedPermissions.nonce});
        }

        // Cache the current revocation epoch for the account and project.
        uint32 currentEpoch = revocationEpochOf[account][signedPermissions.projectId];

        // Verify the EIP-712 / ERC-1271 signature over the grant parameters and current revocation epoch.
        if (!SignatureChecker.isValidSignatureNowCalldata({
                signer: account,
                hash: _grantDigest({
                    account: account, signedPermissions: signedPermissions, revocationEpoch: currentEpoch
                }),
                signature: signature
            })) {
            revert JBPermissions_InvalidSignature(account);
        }

        // Consume the single-use nonce.
        nonceBitmapOf[account][signedPermissions.nonce >> 8] |= 1 << (signedPermissions.nonce & 255);

        // Additively merge into any active grant under fail-closed expiry semantics.
        (uint256 mergedBits, uint48 mergedExpiresAt) = _mergeSignedGrant({
            raw: _permissionsOf[signedPermissions.operator][account][signedPermissions.projectId],
            newBits: newBits,
            currentEpoch: currentEpoch,
            signedExpiresAt: signedPermissions.expiresAt
        });

        // Store the packed grant.
        _permissionsOf[signedPermissions.operator][account][signedPermissions.projectId] =
            _packSlot({permissions: mergedBits, epoch: currentEpoch, expiresAt: mergedExpiresAt});

        emit OperatorPermissionsGrantedBySig({
            operator: signedPermissions.operator,
            account: account,
            projectId: signedPermissions.projectId,
            permissionIds: signedPermissions.permissionIds,
            packed: mergedBits,
            expiresAt: mergedExpiresAt,
            nonce: signedPermissions.nonce,
            caller: _msgSender()
        });
    }

    /// @notice Invalidates one or more unordered signed-permission nonces for the caller.
    /// @param wordPos The bitmap word position (`nonce >> 8`).
    /// @param mask The bitmask of nonces to mark as used within the word.
    function invalidateNonces(uint256 wordPos, uint256 mask) external override {
        address account = _msgSender();
        nonceBitmapOf[account][wordPos] |= mask;

        emit NoncesInvalidated({account: account, wordPos: wordPos, mask: mask, caller: account});
    }

    /// @notice Increments an account's revocation epoch for a project, immediately invalidating every active grant
    /// and every unspent signed grant for that account and project.
    /// @dev Only the account itself can call this function. Pass `projectId = 0` to revoke wildcard grants.
    /// @param account The account revoking its permissions.
    /// @param projectId The project ID to revoke permissions for.
    function revokeAllPermissionsFor(address account, uint256 projectId) external override {
        address msgSender = _msgSender();

        // Only the account itself may bump its revocation epoch.
        if (msgSender != account) {
            revert JBPermissions_Unauthorized({
                account: account, operator: msgSender, projectId: projectId, permissionId: JBPermissionIds.ROOT
            });
        }

        // Checked increment prevents uint32 wraparound from resurrecting historical grants.
        uint32 newEpoch = ++revocationEpochOf[account][projectId];

        emit AllPermissionsRevoked({
            account: account, projectId: projectId, revocationEpoch: newEpoch, caller: msgSender
        });
    }

    /// @notice Grant or revoke non-expiring permissions for an operator on a specific project.
    /// @dev Only the account itself can set permissions without restriction. A ROOT operator on a specific project can
    /// set non-ROOT permissions for that same project on the account's behalf, but cannot grant ROOT, set wildcard
    /// (project ID 0) permissions, or exceed its own ROOT grant's expiration.
    /// @param account The account to configure operator permissions for.
    /// @param permissionsData The operator address, project scope, and permission IDs to set.
    function setPermissionsFor(address account, JBPermissionsData calldata permissionsData) external override {
        _setPermissionsFor({account: account, permissionsData: permissionsData, expiresAt: 0});
    }

    /// @notice Grant or revoke permissions with an optional expiration timestamp for an operator on a specific project.
    /// @dev Only the account itself can set permissions without restriction. A ROOT operator on a specific project can
    /// set non-ROOT permissions for that same project on the account's behalf, subject to its own ROOT expiration
    /// ceiling.
    /// @param account The account to configure operator permissions for.
    /// @param permissionsData The operator address, project scope, and permission IDs to set.
    /// @param expiresAt The timestamp after which the grant expires, or 0 for no expiration.
    function setPermissionsFor(
        address account,
        JBPermissionsData calldata permissionsData,
        uint48 expiresAt
    )
        external
        override
    {
        _setPermissionsFor({account: account, permissionsData: permissionsData, expiresAt: expiresAt});
    }

    //*********************************************************************//
    // ------------------------- external views -------------------------- //
    //*********************************************************************//

    /// @notice Returns the EIP-712 domain separator for this contract and chain.
    function DOMAIN_SEPARATOR() external view override returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @notice Check whether an operator has *all* of the specified active permissions for an account and project.
    /// @param operator The address to check permissions for.
    /// @param account The account that granted (or didn't grant) the permissions.
    /// @param projectId The project ID to check within. Pass 0 to check the wildcard scope directly.
    /// @param permissionIds The permission IDs that must all be present.
    /// @param includeRoot If `true`, returns `true` immediately when the operator has the ROOT permission.
    /// @param includeWildcardProjectId If `true`, also checks wildcard (project 0) permissions as a fallback.
    /// @return Whether the operator holds every requested permission.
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
        override
        returns (bool)
    {
        // Cache active project and wildcard bitmaps once to avoid redundant storage reads.
        uint256 operatorAccountProjectPermissions =
            _activePermissionsOf({operator: operator, account: account, projectId: projectId});
        uint256 operatorAccountWildcardProjectPermissions = includeWildcardProjectId
            ? _activePermissionsOf({operator: operator, account: account, projectId: WILDCARD_PROJECT_ID})
            : 0;

        // If the ROOT permission is set and should be included, return true.
        if (
            includeRoot
                && (_includesPermission({
                        permissions: operatorAccountProjectPermissions, permissionId: JBPermissionIds.ROOT
                    })
                    || _includesPermission({
                        permissions: operatorAccountWildcardProjectPermissions, permissionId: JBPermissionIds.ROOT
                    }))
        ) {
            return true;
        }

        // Returns true for empty permission arrays by design (vacuous truth). An empty set of
        // required permissions is trivially satisfied. Callers should validate non-empty permission arrays if needed.
        for (uint256 i; i < permissionIds.length;) {
            // Set the permission being iterated on.
            uint256 permissionId = permissionIds[i];

            // Indexes above MAX_PERMISSION_ID don't exist.
            if (permissionId > MAX_PERMISSION_ID) revert JBPermissions_PermissionIdOutOfBounds(permissionId);

            // Check each permissionId.
            if (
                !_includesPermission({permissions: operatorAccountProjectPermissions, permissionId: permissionId})
                    && !_includesPermission({
                        permissions: operatorAccountWildcardProjectPermissions, permissionId: permissionId
                    })
            ) {
                return false;
            }
            unchecked {
                ++i;
            }
        }
        return true;
    }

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
        override
        returns (uint256 permissions, uint48 expiresAt, uint32 epoch, bool isActive)
    {
        uint256 raw = _permissionsOf[operator][account][projectId];
        permissions = raw & _PERMISSIONS_MASK;
        epoch = uint32((raw >> _EPOCH_OFFSET) & _EPOCH_MASK);
        expiresAt = uint48(raw >> _EXPIRES_AT_OFFSET);
        isActive = permissions != 0 && epoch == revocationEpochOf[account][projectId]
            && (expiresAt == 0 || block.timestamp <= expiresAt);
    }

    /// @notice Returns the active packed permission bitmap that an account has granted to an operator for a specific
    /// project.
    /// @dev Each bit in the returned `uint256` corresponds to a permission ID (1..175). Returns 0 if the stored grant
    /// has expired or belongs to a previous revocation epoch.
    /// @param operator The address of the operator.
    /// @param account The address of the account operated on behalf of.
    /// @param projectId The project ID the permissions are scoped to. An ID of 0 grants permissions across all
    /// projects.
    /// @return The active packed permission bitmap.
    function permissionsOf(
        address operator,
        address account,
        uint256 projectId
    )
        external
        view
        override
        returns (uint256)
    {
        return _activePermissionsOf({operator: operator, account: account, projectId: projectId});
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice Check whether an operator has a single active permission for an account and project.
    /// @param operator The address to check.
    /// @param account The account that granted (or didn't grant) the permission.
    /// @param projectId The project ID to check within. Pass 0 to check the wildcard scope directly.
    /// @param permissionId The specific permission ID to look for (0..175).
    /// @param includeRoot If `true`, returns `true` immediately when the operator has the ROOT permission.
    /// @param includeWildcardProjectId If `true`, also checks wildcard (project 0) permissions as a fallback.
    /// @return Whether the operator holds the requested permission.
    function hasPermission(
        address operator,
        address account,
        uint256 projectId,
        uint256 permissionId,
        bool includeRoot,
        bool includeWildcardProjectId
    )
        public
        view
        override
        returns (bool)
    {
        // Indexes above MAX_PERMISSION_ID don't exist.
        if (permissionId > MAX_PERMISSION_ID) revert JBPermissions_PermissionIdOutOfBounds(permissionId);

        // Cache both active permission slots upfront to avoid redundant storage reads.
        uint256 projectPermissions = _activePermissionsOf({operator: operator, account: account, projectId: projectId});
        uint256 wildcardPermissions = includeWildcardProjectId
            ? _activePermissionsOf({operator: operator, account: account, projectId: WILDCARD_PROJECT_ID})
            : 0;

        // If the ROOT permission is set and should be included, return true.
        if (
            includeRoot
                && (_includesPermission({permissions: projectPermissions, permissionId: JBPermissionIds.ROOT})
                    || _includesPermission({permissions: wildcardPermissions, permissionId: JBPermissionIds.ROOT}))
        ) {
            return true;
        }

        // Otherwise return the t/f flag of the specified id.
        return _includesPermission({permissions: projectPermissions, permissionId: permissionId})
            || _includesPermission({permissions: wildcardPermissions, permissionId: permissionId});
    }

    //*********************************************************************//
    // --------------------- internal transactions ----------------------- //
    //*********************************************************************//

    /// @notice Internal implementation of `setPermissionsFor` supporting optional expiration timestamps and delegated
    /// ROOT expiration ceilings.
    /// @param account The account to configure operator permissions for.
    /// @param permissionsData The operator address, project scope, and permission IDs to set.
    /// @param expiresAt The timestamp after which the grant expires, or 0 for no expiration.
    function _setPermissionsFor(
        address account,
        JBPermissionsData calldata permissionsData,
        uint48 expiresAt
    )
        internal
    {
        // Pack the permission IDs into a uint256 bitmap (validating bounds).
        uint256 packed = _packedPermissions(permissionsData.permissionIds);

        // Make sure the 0 permission is not set.
        if (_includesPermission({permissions: packed, permissionId: 0})) {
            revert JBPermissions_NoZeroPermission({
                account: account, operator: permissionsData.operator, projectId: permissionsData.projectId
            });
        }

        // Cache the sender.
        address msgSender = _msgSender();

        // Enforce permissions. ROOT operators are allowed to set permissions so long as they are not setting another
        // ROOT permission, not setting permissions for a wildcard project ID, and not exceeding their own ROOT expiry.
        if (msgSender != account) {
            if (
                _includesPermission({permissions: packed, permissionId: JBPermissionIds.ROOT})
                    || permissionsData.projectId == WILDCARD_PROJECT_ID
            ) {
                revert JBPermissions_Unauthorized({
                    account: account,
                    operator: msgSender,
                    projectId: permissionsData.projectId,
                    permissionId: JBPermissionIds.ROOT
                });
            }

            (bool hasRoot, uint48 maxExpiresAt) =
                _activeRootGrantOf({operator: msgSender, account: account, projectId: permissionsData.projectId});

            if (!hasRoot) {
                revert JBPermissions_Unauthorized({
                    account: account,
                    operator: msgSender,
                    projectId: permissionsData.projectId,
                    permissionId: JBPermissionIds.ROOT
                });
            }

            // A time-bounded ROOT operator cannot delegate non-expiring permissions or permissions lasting longer than
            // its own active ROOT grant. Clearing permissions (`packed == 0`) is always allowed.
            if (packed != 0 && maxExpiresAt != 0 && (expiresAt == 0 || expiresAt > maxExpiresAt)) {
                revert JBPermissions_ExpiryExceedsDelegator({expiresAt: expiresAt, maxExpiresAt: maxExpiresAt});
            }
        }

        uint48 effectiveExpiresAt;
        if (packed == 0) {
            // Clear the storage slot when revoking all permissions.
            _permissionsOf[permissionsData.operator][account][permissionsData.projectId] = 0;
        } else {
            // Reject already-expired non-empty grants.
            if (expiresAt != 0 && block.timestamp > expiresAt) {
                revert JBPermissions_GrantExpired({expiresAt: expiresAt, currentTimestamp: block.timestamp});
            }

            uint32 epoch = revocationEpochOf[account][permissionsData.projectId];
            _permissionsOf[permissionsData.operator][account][permissionsData.projectId] =
                _packSlot({permissions: packed, epoch: epoch, expiresAt: expiresAt});
            effectiveExpiresAt = expiresAt;
        }

        emit OperatorPermissionsSet({
            operator: permissionsData.operator,
            account: account,
            projectId: permissionsData.projectId,
            permissionIds: permissionsData.permissionIds,
            packed: packed,
            expiresAt: effectiveExpiresAt,
            caller: msgSender
        });
    }

    //*********************************************************************//
    // -------------------------- internal views ------------------------- //
    //*********************************************************************//

    /// @notice Returns the active permission bitmap for `(operator, account, projectId)`, or 0 if expired or stale.
    /// @param operator The address of the operator.
    /// @param account The address of the account.
    /// @param projectId The project ID scope.
    /// @return The active permission bitmap bits `[0..175]`.
    function _activePermissionsOf(address operator, address account, uint256 projectId)
        internal
        view
        returns (uint256)
    {
        uint256 raw = _permissionsOf[operator][account][projectId];
        if (raw == 0) return 0;

        uint32 epoch = uint32((raw >> _EPOCH_OFFSET) & _EPOCH_MASK);
        if (epoch != revocationEpochOf[account][projectId]) return 0;

        uint48 expiresAt = uint48(raw >> _EXPIRES_AT_OFFSET);
        if (expiresAt != 0 && block.timestamp > expiresAt) return 0;

        return raw & _PERMISSIONS_MASK;
    }

    /// @notice Resolves whether an operator holds an active ROOT grant for `(account, projectId)` (either directly or
    /// via wildcard project ID 0) and the maximum expiration ceiling across those active ROOT grants (`0` = unlimited).
    /// @param operator The operator to check.
    /// @param account The account the operator acts on behalf of.
    /// @param projectId The project ID scope.
    /// @return hasRoot Whether the operator holds an active ROOT grant.
    /// @return maxExpiresAt The maximum expiration across active ROOT grants (`0` if any active ROOT grant is
    /// non-expiring).
    function _activeRootGrantOf(
        address operator,
        address account,
        uint256 projectId
    )
        internal
        view
        returns (bool hasRoot, uint48 maxExpiresAt)
    {
        uint256 projectRaw = _permissionsOf[operator][account][projectId];
        if (projectRaw != 0) {
            uint32 projectEpoch = uint32((projectRaw >> _EPOCH_OFFSET) & _EPOCH_MASK);
            uint48 projectExpiresAt = uint48(projectRaw >> _EXPIRES_AT_OFFSET);
            if (
                projectEpoch == revocationEpochOf[account][projectId]
                    && (projectExpiresAt == 0 || block.timestamp <= projectExpiresAt)
                    && _includesPermission({
                        permissions: projectRaw & _PERMISSIONS_MASK, permissionId: JBPermissionIds.ROOT
                    })
            ) {
                hasRoot = true;
                maxExpiresAt = projectExpiresAt;
            }
        }

        // If the project-level ROOT grant is already non-expiring, no higher ceiling is possible.
        if (hasRoot && maxExpiresAt == 0) return (true, 0);

        uint256 wildcardRaw = _permissionsOf[operator][account][WILDCARD_PROJECT_ID];
        if (wildcardRaw != 0) {
            uint32 wildcardEpoch = uint32((wildcardRaw >> _EPOCH_OFFSET) & _EPOCH_MASK);
            uint48 wildcardExpiresAt = uint48(wildcardRaw >> _EXPIRES_AT_OFFSET);
            if (
                wildcardEpoch == revocationEpochOf[account][WILDCARD_PROJECT_ID]
                    && (wildcardExpiresAt == 0 || block.timestamp <= wildcardExpiresAt)
                    && _includesPermission({
                        permissions: wildcardRaw & _PERMISSIONS_MASK, permissionId: JBPermissionIds.ROOT
                    })
            ) {
                if (!hasRoot) {
                    hasRoot = true;
                    maxExpiresAt = wildcardExpiresAt;
                } else if (wildcardExpiresAt == 0 || wildcardExpiresAt > maxExpiresAt) {
                    maxExpiresAt = wildcardExpiresAt;
                }
            }
        }
    }

    /// @notice Computes the EIP-712 digest for `grantPermissionsForBySig`, binding the account, grant parameters, and
    /// current revocation epoch.
    /// @param account The signing account.
    /// @param signedPermissions The signed permission grant parameters.
    /// @param revocationEpoch The current revocation epoch for `(account, signedPermissions.projectId)`.
    /// @return The EIP-712 typed-data digest.
    function _grantDigest(
        address account,
        JBSignedPermissionsData calldata signedPermissions,
        uint32 revocationEpoch
    )
        internal
        view
        returns (bytes32)
    {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    GRANT_PERMISSIONS_TYPEHASH,
                    account,
                    signedPermissions.operator,
                    signedPermissions.projectId,
                    _hashPermissionIds(signedPermissions.permissionIds),
                    signedPermissions.expiresAt,
                    signedPermissions.nonce,
                    signedPermissions.deadline,
                    revocationEpoch
                )
            )
        );
    }

    /// @notice Computes the EIP-712 array hash for a `uint8[]` list of permission IDs by hashing their concatenated
    /// 32-byte ABI-encoded words.
    /// @param permissionIds The permission IDs to hash.
    /// @return result The EIP-712 compliant keccak256 hash of `permissionIds`.
    function _hashPermissionIds(uint8[] calldata permissionIds) internal pure returns (bytes32 result) {
        uint256 length = permissionIds.length;
        uint256[] memory encoded = new uint256[](length);
        for (uint256 i; i < length;) {
            encoded[i] = permissionIds[i];
            unchecked {
                ++i;
            }
        }

        // Hash the contiguous 32-byte words of `encoded` (skipping the 32-byte length prefix).
        assembly ("memory-safe") {
            result := keccak256(add(encoded, 0x20), shl(5, length))
        }
    }

    /// @notice Checks if a permission is included in a packed permissions bitmap.
    /// @param permissions The packed permissions to check.
    /// @param permissionId The ID of the permission to check for.
    /// @return A flag indicating whether the permission is included.
    function _includesPermission(uint256 permissions, uint256 permissionId) internal pure returns (bool) {
        return ((permissions >> permissionId) & 1) == 1;
    }

    /// @notice Checks whether an unordered signed-permission nonce has already been consumed or invalidated.
    /// @param account The signing account.
    /// @param nonce The nonce to check.
    /// @return Whether the nonce bit is already set.
    function _isNonceUsed(address account, uint256 nonce) internal view returns (bool) {
        return (nonceBitmapOf[account][nonce >> 8] & (1 << (nonce & 255))) != 0;
    }

    /// @notice Merges an additive signed permission grant into any existing slot under fail-closed expiry semantics.
    /// @param raw The raw stored slot value.
    /// @param newBits The newly signed permission bits.
    /// @param currentEpoch The active revocation epoch for `(account, projectId)`.
    /// @param signedExpiresAt The expiration timestamp specified in the signed grant.
    /// @return mergedBits The resulting active permission bitmap.
    /// @return mergedExpiresAt The resulting expiration timestamp.
    function _mergeSignedGrant(
        uint256 raw,
        uint256 newBits,
        uint32 currentEpoch,
        uint48 signedExpiresAt
    )
        internal
        view
        returns (uint256 mergedBits, uint48 mergedExpiresAt)
    {
        uint256 existingBits = raw & _PERMISSIONS_MASK;
        uint32 existingEpoch = uint32((raw >> _EPOCH_OFFSET) & _EPOCH_MASK);
        uint48 existingExpiresAt = uint48(raw >> _EXPIRES_AT_OFFSET);
        bool isExistingActive = existingBits != 0 && existingEpoch == currentEpoch
            && (existingExpiresAt == 0 || block.timestamp <= existingExpiresAt);

        if (!isExistingActive) return (newBits, signedExpiresAt);

        mergedBits = existingBits | newBits;

        if (signedExpiresAt == existingExpiresAt) {
            mergedExpiresAt = existingExpiresAt;
        } else if (signedExpiresAt != 0 && (existingExpiresAt == 0 || signedExpiresAt < existingExpiresAt)) {
            // Signed expiry is shorter than the active grant: allow only if no new permission bits are added
            // (so new bits cannot silently escalate to the longer expiry and existing bits are not shortened).
            if ((newBits & ~existingBits) != 0) {
                revert JBPermissions_GrantExpiryConflict({
                    signedExpiresAt: signedExpiresAt, existingExpiresAt: existingExpiresAt
                });
            }
            mergedExpiresAt = existingExpiresAt;
        } else {
            // Signed expiry is longer than the active grant: allow only if every existing bit is covered by this
            // signature (so unmentioned existing bits cannot be silently extended).
            if ((existingBits & ~newBits) != 0) {
                revert JBPermissions_GrantExpiryConflict({
                    signedExpiresAt: signedExpiresAt, existingExpiresAt: existingExpiresAt
                });
            }
            mergedExpiresAt = signedExpiresAt;
        }
    }

    /// @notice Packs permission bits `[0..175]`, revocation epoch `[176..207]`, and expiration `[208..255]` into one
    /// storage slot.
    /// @param permissions The masked permission bitmap `[0..175]`.
    /// @param epoch The active revocation epoch.
    /// @param expiresAt The expiration timestamp (`0` if non-expiring).
    /// @return The packed `uint256` storage word.
    function _packSlot(uint256 permissions, uint32 epoch, uint48 expiresAt) internal pure returns (uint256) {
        return permissions | (uint256(epoch) << _EPOCH_OFFSET) | (uint256(expiresAt) << _EXPIRES_AT_OFFSET);
    }

    /// @notice Converts an array of permission IDs to a packed `uint256` bitmap.
    /// @param permissionIds The IDs of the permissions to pack.
    /// @return packed The packed value.
    function _packedPermissions(uint8[] calldata permissionIds) internal pure returns (uint256 packed) {
        for (uint256 i; i < permissionIds.length;) {
            // Set the permission being iterated on.
            uint256 permissionId = permissionIds[i];

            // Indexes above MAX_PERMISSION_ID are reserved for epoch and expiration metadata.
            if (permissionId > MAX_PERMISSION_ID) revert JBPermissions_PermissionIdOutOfBounds(permissionId);

            // Turn on the bit at the ID.
            // forge-lint: disable-next-line(incorrect-shift)
            packed |= 1 << permissionId;
            unchecked {
                ++i;
            }
        }
    }
}
