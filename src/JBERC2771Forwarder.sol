// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC2771Forwarder} from "@openzeppelin/contracts/metatx/ERC2771Forwarder.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

/// @notice An ERC-2771 forwarder that validates smart accounts and EIP-7702 delegated EOAs through ERC-1271 instead of
/// falling back to raw `ecrecover`.
/// @dev OpenZeppelin's base `ERC2771Forwarder` unconditionally verifies signatures with `ECDSA.tryRecoverCalldata`.
/// That prevents smart accounts (Safe, ERC-4337, EIP-8141) from relaying calls and leaves EIP-7702 EOAs that migrate
/// to post-quantum smart accounts vulnerable to secp256k1 `ecrecover` forgery for as long as `ecrecover` remains live.
/// Delegating to `SignatureChecker.isValidSignatureNowCalldata` uses `ecrecover` only when `request.from.code.length
/// == 0` and routes every account with code strictly through `IERC1271.isValidSignature`.
contract JBERC2771Forwarder is ERC2771Forwarder {
    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param name The EIP-712 domain name for forward requests.
    constructor(string memory name) ERC2771Forwarder(name) {}

    //*********************************************************************//
    // -------------------------- internal views ------------------------- //
    //*********************************************************************//

    /// @notice Validates `request.signature` for `request.from` using ECDSA for plain EOAs and ERC-1271 for accounts
    /// with code (smart accounts, EIP-7702 delegated EOAs, and post-quantum accounts).
    /// @param request The forward request data to verify.
    /// @return isValid Whether the signature is valid for `request.from`.
    /// @return signer `request.from` when valid, or `address(0)` otherwise.
    function _recoverForwardRequestSigner(ForwardRequestData calldata request)
        internal
        view
        override
        returns (bool isValid, address signer)
    {
        bytes32 digest = _hashTypedDataV4(
            keccak256(
                abi.encode(
                    FORWARD_REQUEST_TYPEHASH,
                    request.from,
                    request.to,
                    request.value,
                    request.gas,
                    nonces(request.from),
                    request.deadline,
                    keccak256(request.data)
                )
            )
        );

        if (SignatureChecker.isValidSignatureNowCalldata({
                signer: request.from, hash: digest, signature: request.signature
            })) {
            return (true, request.from);
        }

        return (false, address(0));
    }
}
