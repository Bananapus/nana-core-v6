// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {IJBTokenUriResolver} from "./IJBTokenUriResolver.sol";

/// @notice Mints ERC-721s that represent project ownership and transfers.
interface IJBProjects is IERC721 {
    /// @notice A new project was created.
    /// @param projectId The ID of the newly created project.
    /// @param owner The address that owns the project.
    /// @param caller The address that created the project.
    event Create(uint256 indexed projectId, address indexed owner, address caller);

    /// @notice The native-token fee required to create a project was set.
    /// @param fee The required creation fee.
    /// @param receiver The address that receives the fee.
    /// @param caller The address that set the fee.
    event SetCreationFee(uint256 fee, address payable receiver, address caller);

    /// @notice A project's token URI resolver override was set or cleared.
    /// @param projectId The ID of the project whose resolver was set.
    /// @param resolver The new project-specific token URI resolver, or the zero address if cleared.
    /// @param caller The address that set the resolver.
    event SetProjectTokenUriResolver(uint256 indexed projectId, IJBTokenUriResolver indexed resolver, address caller);

    /// @notice The token URI resolver was set.
    /// @param resolver The new token URI resolver.
    /// @param caller The address that set the resolver.
    event SetTokenUriResolver(IJBTokenUriResolver indexed resolver, address caller);

    /// @notice Returns the maximum native-token fee the owner can require to create a project.
    function MAX_CREATION_FEE() external view returns (uint256);

    /// @notice Returns the native-token fee required to create a project.
    function creationFee() external view returns (uint256);

    /// @notice Returns the address that receives project creation fees.
    function creationFeeReceiver() external view returns (address payable);

    /// @notice Returns the total number of projects that have been created.
    function count() external view returns (uint256);

    /// @notice Returns the token URI resolver.
    function tokenUriResolver() external view returns (IJBTokenUriResolver);

    /// @notice Returns the optional per-project token URI resolver override for a project.
    /// @param projectId The ID of the project to get the token URI resolver of.
    function tokenUriResolverOf(uint256 projectId) external view returns (IJBTokenUriResolver);

    /// @notice Creates a new project and mints the project's ERC-721 to the specified owner.
    /// @param owner The address that will own the new project's ERC-721.
    /// @return projectId The ID of the newly created project.
    function createFor(address owner) external payable returns (uint256 projectId);

    /// @notice Sets the native-token fee required to create a project and the address that receives it.
    /// @param fee The required creation fee. Set to 0 to disable creation fees. Must be `<= MAX_CREATION_FEE`.
    /// @param receiver The address that receives creation fees. Must be non-zero when `fee` is non-zero.
    function setCreationFee(uint256 fee, address payable receiver) external;

    /// @notice Sets the token URI resolver used to retrieve project token URIs.
    /// @param resolver The new token URI resolver.
    function setTokenUriResolver(IJBTokenUriResolver resolver) external;

    /// @notice Sets a project-specific token URI resolver override.
    /// @param projectId The ID of the project to set the token URI resolver for.
    /// @param resolver The new project-specific token URI resolver, or the zero address to fall back to the global
    /// resolver.
    function setTokenUriResolverOf(uint256 projectId, IJBTokenUriResolver resolver) external;
}
