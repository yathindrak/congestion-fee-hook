// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.20;

/// @title ILSTOracle
/// @notice Interface for a Liquid Staking Token (LST) oracle.
///         Provides a single function to fetch the real-time peg ratio
///         of an LST to its underlying asset (e.g., wstETH to ETH).
interface ILSTOracle {
    /// @notice Returns the current peg ratio of the LST to its underlying asset.
    /// @return The peg ratio as a UQ112x112 fixed-point number.
    function getPegRatio() external view returns (uint224);
}
