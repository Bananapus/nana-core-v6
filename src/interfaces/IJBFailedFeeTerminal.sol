// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice A terminal that holds failed fee payments separately from refundable held fees and allows permissionless
/// retries.
/// @dev Declared as a separate interface from `IJBFeeTerminal` so `type(IJBFeeTerminal).interfaceId` (`0xbc8625a6`)
/// remains unchanged for existing downstream consumers.
interface IJBFailedFeeTerminal {
    /// @notice A fee payment to the fee project failed and was held separately from refundable held fees.
    /// @param projectId The ID of the project the fee was for.
    /// @param token The token the fee is denominated in.
    /// @param beneficiary The address that will receive fee project tokens when the fee is processed.
    /// @param amount The net fee amount held.
    /// @param caller The address that triggered the failed fee payment.
    event HoldFailedFee(
        uint256 indexed projectId, address indexed token, address indexed beneficiary, uint256 amount, address caller
    );

    /// @notice A previously failed fee was retried and paid to the fee project.
    /// @param projectId The ID of the project the fee was for.
    /// @param token The token the fee is denominated in.
    /// @param beneficiary The address that received fee project tokens from the fee payment.
    /// @param amount The net fee amount processed.
    /// @param caller The address that retried the fee payment.
    event ProcessFailedFee(
        uint256 indexed projectId, address indexed token, address indexed beneficiary, uint256 amount, address caller
    );

    /// @notice Returns the cumulative net fee amount that failed processing and awaits retry via `processFailedFeeOf`.
    /// @param projectId The ID of the project the failed fee belongs to.
    /// @param token The token the failed fee is denominated in.
    /// @param beneficiary The address that will receive fee project tokens when the fee is processed.
    /// @return The net fee amount held for retry.
    function failedFeeOf(uint256 projectId, address token, address beneficiary) external view returns (uint256);

    /// @notice Retries a failed fee payment for a project, token, and beneficiary. Reverts if none is held or if the
    /// fee payment still fails.
    /// @param projectId The ID of the project the failed fee belongs to.
    /// @param token The token the failed fee is denominated in.
    /// @param beneficiary The address that will receive fee project tokens when the fee is processed.
    function processFailedFeeOf(uint256 projectId, address token, address beneficiary) external;
}
