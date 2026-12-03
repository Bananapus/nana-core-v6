// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IJBCashOutHook} from "./IJBCashOutHook.sol";
import {IJBTerminal} from "./IJBTerminal.sol";
import {JBAfterCashOutRecordedContext} from "../structs/JBAfterCashOutRecordedContext.sol";
import {JBCashOutHookSpecification} from "../structs/JBCashOutHookSpecification.sol";
import {JBCashOutSettlement} from "../structs/JBCashOutSettlement.sol";
import {JBRuleset} from "../structs/JBRuleset.sol";

/// @notice A terminal that can be cashed out from.
interface IJBCashOutTerminal is IJBTerminal {
    /// @notice A cash out was processed for a project.
    /// @param rulesetId The ID of the ruleset during the cash out.
    /// @param rulesetCycleNumber The cycle number of the ruleset during the cash out.
    /// @param projectId The ID of the project to cash out from.
    /// @param holder The address whose tokens were cashed out.
    /// @param beneficiary The address that received the reclaimed funds.
    /// @param cashOutCount The number of tokens cashed out.
    /// @param cashOutTaxRate The cash out tax rate applied, out of `JBConstants.MAX_CASH_OUT_TAX_RATE`.
    /// @param reclaimAmount The amount of funds reclaimed.
    /// @param metadata Extra metadata associated with the cash out.
    /// @param caller The address that called the cash out function.
    event CashOutTokens(
        uint256 indexed rulesetId,
        uint256 indexed rulesetCycleNumber,
        uint256 indexed projectId,
        address holder,
        address beneficiary,
        uint256 cashOutCount,
        uint256 cashOutTaxRate,
        uint256 reclaimAmount,
        bytes metadata,
        address caller
    );

    /// @notice A cash out hook was called after a cash out was recorded.
    /// @param hook The cash out hook that was called.
    /// @param context The context passed to the hook.
    /// @param specificationAmount The amount specified for the hook.
    /// @param fee The fee taken from the hook's amount.
    /// @param caller The address that called the cash out function.
    event HookAfterRecordCashOut(
        IJBCashOutHook indexed hook,
        JBAfterCashOutRecordedContext context,
        uint256 specificationAmount,
        uint256 fee,
        address caller
    );

    /// @notice Simulates cashing out project tokens from this terminal without modifying state.
    /// @dev Returns gross `reclaimAmount` before protocol fees. Use `previewCashOutSettlementFrom` for exact protocol
    /// fee (`feeAmount`) and net beneficiary delivery (`deliveredOutput`).
    /// @param holder The address cashing out tokens.
    /// @param projectId The ID of the project cashing out tokens.
    /// @param cashOutCount The number of project tokens to cash out.
    /// @param tokenToReclaim The token to reclaim from the project's surplus.
    /// @param beneficiary The address that would receive the reclaimed tokens.
    /// @param metadata Extra data to send to the data hook and cash out hooks.
    /// @return ruleset The project's current ruleset.
    /// @return reclaimAmount The gross amount of terminal tokens that would be reclaimed from the project's surplus
    /// before protocol fees.
    /// @return cashOutTaxRate The cash out tax rate that would be applied.
    /// @return hookSpecifications Any cash out hook specifications from the data hook.
    function previewCashOutFrom(
        address holder,
        uint256 projectId,
        uint256 cashOutCount,
        address tokenToReclaim,
        address payable beneficiary,
        bytes calldata metadata
    )
        external
        view
        returns (
            JBRuleset memory ruleset,
            uint256 reclaimAmount,
            uint256 cashOutTaxRate,
            JBCashOutHookSpecification[] memory hookSpecifications
        );

    /// @notice Simulates cashing out project tokens from this terminal without modifying state and returns the full
    /// settlement breakdown.
    /// @param holder The address cashing out tokens.
    /// @param projectId The ID of the project cashing out tokens.
    /// @param cashOutCount The number of project tokens to cash out.
    /// @param tokenToReclaim The token to reclaim from the project's surplus.
    /// @param beneficiary The address that would receive the reclaimed tokens.
    /// @param metadata Extra data to send to the data hook and cash out hooks.
    /// @return ruleset The project's current ruleset.
    /// @return settlement The full burn, pricing, gross reclaim, protocol fee, and net delivery breakdown.
    /// @return cashOutTaxRate The cash out tax rate that would be applied.
    /// @return hookSpecifications Any cash out hook specifications from the data hook.
    function previewCashOutSettlementFrom(
        address holder,
        uint256 projectId,
        uint256 cashOutCount,
        address tokenToReclaim,
        address payable beneficiary,
        bytes calldata metadata
    )
        external
        view
        returns (
            JBRuleset memory ruleset,
            JBCashOutSettlement memory settlement,
            uint256 cashOutTaxRate,
            JBCashOutHookSpecification[] memory hookSpecifications
        );

    /// @notice Burn a holder's project tokens to reclaim a proportional share of surplus in a terminal token.
    /// @param holder The address whose project tokens are being burned.
    /// @param projectId The ID of the project whose project tokens are being burned.
    /// @param cashOutCount The number of project tokens to burn.
    /// @param tokenToReclaim The terminal token to reclaim from the project's surplus.
    /// @param minTokensReclaimed The minimum number of terminal tokens that must be reclaimed.
    /// @param beneficiary The address to send the reclaimed terminal tokens to.
    /// @param metadata Extra data to send to the data hook and cash out hooks.
    /// @return reclaimAmount The number of terminal tokens reclaimed from the project's surplus.
    function cashOutTokensOf(
        address holder,
        uint256 projectId,
        uint256 cashOutCount,
        address tokenToReclaim,
        uint256 minTokensReclaimed,
        address payable beneficiary,
        bytes calldata metadata
    )
        external
        returns (uint256 reclaimAmount);
}
