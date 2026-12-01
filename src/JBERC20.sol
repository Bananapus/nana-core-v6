// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC1271} from "@openzeppelin/contracts/interfaces/IERC1271.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit, Nonces} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {ERC20Votes} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Votes.sol";
import {Nonces} from "@openzeppelin/contracts/utils/Nonces.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Checkpoints} from "@openzeppelin/contracts/utils/structs/Checkpoints.sol";

import {JBPermissionIds} from "@bananapus/permission-ids-v6/src/JBPermissionIds.sol";
import {JBPermissioned} from "./abstract/JBPermissioned.sol";
import {IJBActiveVotes} from "./interfaces/IJBActiveVotes.sol";
import {IJBPermissions} from "./interfaces/IJBPermissions.sol";
import {IJBProjects} from "./interfaces/IJBProjects.sol";
import {IJBToken} from "./interfaces/IJBToken.sol";
import {IJBTokens} from "./interfaces/IJBTokens.sol";

/// @notice The ERC-20 token implementation used by Juicebox projects. Includes ERC20Votes (governance delegation) and
/// ERC20Permit (gasless approvals). Deployed as a minimal clone via `JBController.deployERC20For` — once deployed,
/// holders can claim their internal credits into this transferable token.
/// @dev Only `JBTokens` can mint and burn. The project owner (via `SET_TOKEN_METADATA` permission) can rename the
/// token. Supports ERC-1271 signature validation for smart-contract wallets.
contract JBERC20 is ERC20Votes, ERC20Permit, JBPermissioned, IERC1271, IJBActiveVotes, IJBToken {
    using Checkpoints for Checkpoints.Trace208;

    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when initializing a token that already has a name set, or when the provided name is empty.
    error JBERC20_AlreadyInitialized(uint256 currentNameLength, uint256 newNameLength);

    /// @notice Thrown when an account with deployed code (smart account or EIP-7702 delegated EOA) attempts to use
    /// ECDSA-only `delegateBySig`.
    error JBERC20_CodeAccountCannotUseECDSADelegation(address account);

    /// @notice Thrown when an account with deployed code (smart account or EIP-7702 delegated EOA) attempts to use
    /// ECDSA-only `permit`.
    error JBERC20_CodeAccountCannotUseECDSAPermit(address account);

    /// @notice Thrown when the caller is not the JBTokens contract that owns this token.
    error JBERC20_Unauthorized(address caller, address tokens);

    //*********************************************************************//
    // ------------------------- private constants ----------------------- //
    //*********************************************************************//

    /// @notice EIP-712 typehash matching OpenZeppelin `Votes.DELEGATION_TYPEHASH`.
    bytes32 private constant _DELEGATION_TYPEHASH =
        keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)");

    //*********************************************************************//
    // --------------- public immutable stored properties ---------------- //
    //*********************************************************************//

    /// @notice The projects contract used to resolve project ownership.
    IJBProjects public immutable PROJECTS;

    //*********************************************************************//
    // --------------------- public stored properties -------------------- //
    //*********************************************************************//

    /// @notice The JBTokens contract that owns this token.
    /// @dev Set via `initialize` because JBERC20 is deployed before JBTokens (circular dependency).
    IJBTokens public tokens;

    //*********************************************************************//
    // -------------------- private stored properties -------------------- //
    //*********************************************************************//

    /// @notice The total voting units currently delegated to nonzero delegates.
    Checkpoints.Trace208 private _activeSupplyCheckpoints;

    /// @notice The token's name.
    string private _name;

    /// @notice The token's symbol.
    string private _symbol;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @dev Set `_name` on the implementation contract to prevent it from being initialized directly.
    /// Clones start with empty `_name`, so `initialize(...)` works only on clones.
    /// @param permissions The permissions contract.
    /// @param projects The projects contract.
    constructor(
        IJBPermissions permissions,
        IJBProjects projects
    )
        ERC20("invalid", "invalid")
        ERC20Permit("JBToken")
        JBPermissioned(permissions)
    {
        _name = "invalid";
        PROJECTS = projects;
    }

    //*********************************************************************//
    // --------------------------- modifiers ---------------------------- //
    //*********************************************************************//

    /// @notice Only the JBTokens contract can call this function.
    // forge-lint: disable-next-line(unwrapped-modifier-logic)
    modifier onlyTokens() {
        if (msg.sender != address(tokens)) revert JBERC20_Unauthorized({caller: msg.sender, tokens: address(tokens)});
        _;
    }

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Burn some outstanding tokens.
    /// @dev Can only be called by the JBTokens contract.
    /// @param account The address to burn tokens from.
    /// @param amount The amount of tokens to burn, as a fixed point number with 18 decimals.
    function burn(address account, uint256 amount) external override onlyTokens {
        return _burn({account: account, value: amount});
    }

    /// @notice Mints more of this token.
    /// @dev Can only be called by the JBTokens contract.
    /// @param account The address to mint the new tokens to.
    /// @param amount The amount of tokens to mint, as a fixed point number with 18 decimals.
    function mint(address account, uint256 amount) external override onlyTokens {
        return _mint({account: account, value: amount});
    }

    /// @notice Sets the token's name and symbol.
    /// @dev Can only be called by the JBTokens contract.
    /// @param name_ The new name.
    /// @param symbol_ The new symbol.
    function setMetadata(string memory name_, string memory symbol_) external override onlyTokens {
        _name = name_;
        _symbol = symbol_;
    }

    //*********************************************************************//
    // ----------------------- external views ---------------------------- //
    //*********************************************************************//

    /// @notice This token can only be added to a project when its created by the `JBTokens` contract.
    function canBeAddedTo(uint256) external pure override returns (bool) {
        return false;
    }

    /// @notice Validates a signature on behalf of this token contract (ERC-1271).
    /// @dev Allows the project owner (via ECDSA for plain EOAs or ERC-1271 for smart accounts and EIP-7702 delegated
    /// EOAs) or a plain-EOA operator with `SIGN_FOR_ERC20` permission to sign messages on behalf of this token.
    /// Useful for Etherscan contract verification and other off-chain signature flows.
    /// @param hash The hash of the data to sign.
    /// @param signature The signature to validate.
    /// @return magicValue `0x1626ba7e` if the signature is valid, `0xffffffff` otherwise.
    function isValidSignature(bytes32 hash, bytes memory signature) external view override returns (bytes4 magicValue) {
        // Get the project ID this token belongs to.
        uint256 projectId = tokens.projectIdOf(IJBToken(address(this)));

        // Get the project owner (the NFT holder).
        address projectOwner = PROJECTS.ownerOf(projectId);

        // First validate directly against the project owner using SignatureChecker (supports EOAs, Safes, AA wallets,
        // and EIP-7702 post-quantum smart accounts without falling back to `ecrecover` when `projectOwner` has code).
        if (SignatureChecker.isValidSignatureNow({signer: projectOwner, hash: hash, signature: signature})) {
            return IERC1271.isValidSignature.selector;
        }

        // Otherwise recover a plain-EOA operator holding `SIGN_FOR_ERC20` permission. Accounts with code (including
        // EIP-7702 PQ-migrated EOAs) are rejected on the raw `ecrecover` path.
        (address signer, ECDSA.RecoverError error,) = ECDSA.tryRecover({hash: hash, signature: signature});
        if (error != ECDSA.RecoverError.NoError || signer.code.length != 0) return 0xffffffff;

        if (_hasPermissionFrom({
                operator: signer,
                account: projectOwner,
                projectId: projectId,
                permissionId: JBPermissionIds.SIGN_FOR_ERC20
            })) return IERC1271.isValidSignature.selector;

        return 0xffffffff;
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice The balance of the given address.
    /// @param account The account to get the balance of.
    /// @return The number of tokens owned by the `account`, as a fixed point number with 18 decimals.
    function balanceOf(address account) public view override(ERC20, IJBToken) returns (uint256) {
        return super.balanceOf(account);
    }

    /// @notice The number of decimals used for this token's fixed point accounting.
    /// @return The number of decimals.
    function decimals() public view override(ERC20, IJBToken) returns (uint8) {
        return super.decimals();
    }

    /// @notice The total delegated voting units at a past block.
    /// @param blockNumber The past block number to look up.
    /// @return activeVotes The total voting units delegated to nonzero delegates at `blockNumber`.
    function getPastTotalActiveVotes(uint256 blockNumber) public view override returns (uint256 activeVotes) {
        activeVotes = _activeSupplyCheckpoints.upperLookupRecent(_validateTimepoint(blockNumber));
    }

    /// @notice The current total delegated voting units.
    /// @return activeVotes The current total voting units delegated to nonzero delegates.
    function getTotalActiveVotes() public view override returns (uint256 activeVotes) {
        activeVotes = _activeSupplyCheckpoints.latest();
    }

    /// @notice The token's name, set during initialization.
    function name() public view virtual override returns (string memory) {
        return _name;
    }

    /// @notice The current nonce for a given account, used for permit signatures.
    function nonces(address owner) public view virtual override(ERC20Permit, Nonces) returns (uint256) {
        return super.nonces(owner);
    }

    /// @notice The token's ticker symbol, set during initialization.
    function symbol() public view virtual override returns (string memory) {
        return _symbol;
    }

    /// @notice The total supply of this ERC20 i.e. the total number of tokens in existence.
    /// @return The total supply of this ERC20, as a fixed point number.
    function totalSupply() public view override(ERC20, IJBToken) returns (uint256) {
        return super.totalSupply();
    }

    //*********************************************************************//
    // ----------------------- public transactions ----------------------- //
    //*********************************************************************//

    /// @notice Delegates votes from a plain-EOA signer to `delegatee` via EIP-712 ECDSA signature.
    /// @dev Rejects signers with deployed code (`signer.code.length != 0`) so EIP-7702 post-quantum migrated EOAs
    /// cannot have their voting delegation forged through `ecrecover`. Smart accounts call `delegate()` directly.
    /// @param delegatee The address to delegate voting power to.
    /// @param nonce The signer's current delegation nonce.
    /// @param expiry The timestamp after which the signature is invalid.
    /// @param v The recovery ID of the ECDSA signature.
    /// @param r The `r` component of the ECDSA signature.
    /// @param s The `s` component of the ECDSA signature.
    function delegateBySig(
        address delegatee,
        uint256 nonce,
        uint256 expiry,
        uint8 v,
        bytes32 r,
        bytes32 s
    )
        public
        virtual
        override
    {
        if (block.timestamp > expiry) revert VotesExpiredSignature(expiry);

        address signer = ECDSA.recover({
            hash: _hashTypedDataV4(keccak256(abi.encode(_DELEGATION_TYPEHASH, delegatee, nonce, expiry))),
            v: v,
            r: r,
            s: s
        });
        if (signer.code.length != 0) revert JBERC20_CodeAccountCannotUseECDSADelegation({account: signer});

        _useCheckedNonce({owner: signer, nonce: nonce});
        _delegate({account: signer, delegatee: delegatee});
    }

    /// @notice Approves `spender` via an ERC-2612 ECDSA signature from a plain EOA.
    /// @dev Rejects owners with deployed code (`owner.code.length != 0`) so EIP-7702 post-quantum migrated EOAs cannot
    /// have tokens drained through `ecrecover`. Smart accounts use `Permit2` (ERC-1271) or direct `approve()`.
    /// @param owner The token owner granting approval.
    /// @param spender The address being approved to spend tokens.
    /// @param value The allowance amount to grant.
    /// @param deadline The timestamp after which the permit signature is invalid.
    /// @param v The recovery ID of the ECDSA signature.
    /// @param r The `r` component of the ECDSA signature.
    /// @param s The `s` component of the ECDSA signature.
    function permit(
        address owner,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    )
        public
        virtual
        override
    {
        if (owner.code.length != 0) revert JBERC20_CodeAccountCannotUseECDSAPermit({account: owner});
        super.permit({owner: owner, spender: spender, value: value, deadline: deadline, v: v, r: r, s: s});
    }

    /// @notice Initialize a new project token with the given name, symbol, and owner.
    /// @param name_ The token's name.
    /// @param symbol_ The token's symbol.
    /// @param tokensAddress The JBTokens contract that manages this token.
    function initialize(string memory name_, string memory symbol_, address tokensAddress) public override {
        // Prevent re-initialization by reverting if a name is already set or if the provided name is empty.
        if (bytes(_name).length != 0 || bytes(name_).length == 0) {
            revert JBERC20_AlreadyInitialized({
                currentNameLength: bytes(_name).length, newNameLength: bytes(name_).length
            });
        }

        _name = name_;
        _symbol = symbol_;
        tokens = IJBTokens(tokensAddress);
    }

    //*********************************************************************//
    // ---------------------- internal transactions ---------------------- //
    //*********************************************************************//

    /// @notice Track active-vote-total changes when an account changes its delegate.
    /// @dev Delegating to a nonzero address makes all of `account`'s voting units active. Clearing delegation removes
    /// all of `account`'s voting units from the active total. Redelegating between two nonzero delegates only moves
    /// votes inside OZ `Votes`, so the active total does not change.
    /// @param account The account whose delegation is changing.
    /// @param delegatee The new delegate. Use `address(0)` to clear delegation.
    function _delegate(address account, address delegatee) internal virtual override {
        // Read the current delegate before OZ mutates the delegate mapping.
        address oldDelegate = delegates(account);

        // Read the account's current voting units so any active-total delta matches the units OZ moves.
        uint256 votingUnits = _getVotingUnits(account);

        // Let OZ update the delegate mapping and the per-delegate vote checkpoints.
        super._delegate({account: account, delegatee: delegatee});

        // If the account had no delegate and now has one, its voting units just became active.
        if (oldDelegate == address(0) && delegatee != address(0)) {
            // Add the account's voting units to the checkpointed active total.
            _updateActiveVotes({amount: votingUnits, increase: true});
        } else if (oldDelegate != address(0) && delegatee == address(0)) {
            // If the account had a delegate and now has none, its voting units just became inactive.
            _updateActiveVotes({amount: votingUnits, increase: false});
        }
    }

    /// @notice Track active-vote-total changes when voting units move between accounts.
    /// @dev Moving voting units between two accounts with the same delegation status does not change the active total.
    /// Moving voting units out of a delegated account and into an undelegated account decreases the active total, while
    /// moving voting units out of an undelegated account and into a delegated account increases it.
    /// @param from The account whose voting units are leaving. `address(0)` means the units are being minted.
    /// @param to The account whose voting units are arriving. `address(0)` means the units are being burned.
    /// @param amount The voting units moving between `from` and `to`.
    function _transferVotingUnits(address from, address to, uint256 amount) internal virtual override {
        // The active total decreases if units leave an account that already has a nonzero delegate.
        bool decreaseActiveVotes = from != address(0) && delegates(from) != address(0);

        // The active total increases if units arrive at an account that already has a nonzero delegate.
        bool increaseActiveVotes = to != address(0) && delegates(to) != address(0);

        // Let OZ update total voting-unit supply and per-delegate checkpoints first.
        super._transferVotingUnits({from: from, to: to, amount: amount});

        // If both sides are delegated or both sides are undelegated, the active total is unchanged.
        if (decreaseActiveVotes == increaseActiveVotes) return;

        // Otherwise apply the one-sided active-total delta implied by the receiver's delegated status.
        _updateActiveVotes({amount: amount, increase: increaseActiveVotes});
    }

    /// @notice Required override.
    function _update(address from, address to, uint256 value) internal virtual override(ERC20, ERC20Votes) {
        super._update({from: from, to: to, value: value});
    }

    /// @notice Update the checkpointed total of delegated voting units.
    /// @dev Writes at most one active-total checkpoint at the current OZ clock. A zero amount is ignored so zero-value
    /// delegation or transfer hooks do not create empty checkpoints.
    /// @param amount The amount of voting units to add or remove.
    /// @param increase Whether to add `amount`; if false, `amount` is removed.
    function _updateActiveVotes(uint256 amount, bool increase) internal {
        // Ignore zero-unit updates because they do not change the active total.
        if (amount == 0) return;

        // Calculate the next active total by adding or subtracting from the latest checkpointed value.
        uint256 updated =
            increase ? _activeSupplyCheckpoints.latest() + amount : _activeSupplyCheckpoints.latest() - amount;

        // Write the new active total at the current ERC-6372 clock using the same uint208 width as OZ `Votes`.
        _activeSupplyCheckpoints.push({key: clock(), value: SafeCast.toUint208(updated)});
    }
}
