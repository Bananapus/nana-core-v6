// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Minimal stable interface for reading a project's total token supply including pending reserved tokens.
/// @dev Advertised alongside `IJBController` via ERC-165 so long-lived consumers such as `JBSucker` remain
/// compatible across future `JBController` upgrades even when the full `IJBController` interface ID changes.
interface IJBTokenSupplyReader {
    /// @notice Get the total supply of tokens for a project, including any pending reserved tokens that have not
    /// yet been distributed.
    /// @param projectId The ID of the project to get the total token supply of.
    /// @return totalSupply The total token supply including pending reserved tokens.
    function totalTokenSupplyWithReservedTokensOf(uint256 projectId) external view returns (uint256 totalSupply);
}
