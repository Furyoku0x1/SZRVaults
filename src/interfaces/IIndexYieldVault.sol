// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IIndexPools } from "./IIndexPools.sol";

/// @notice Public interface of `IndexYieldVault`.
interface IIndexYieldVault {
    function asset() external view returns (address);
    function indexPool() external view returns (address);
    function pools() external view returns (IIndexPools);
    function poolId() external view returns (uint256);
    function strategy() external view returns (address);
    function outputToken() external view returns (address);
    function curator() external view returns (address);

    function principalShares() external view returns (uint256);
    function feeTokens() external view returns (address[] memory);
    function harvestable()
        external
        view
        returns (address[] memory tokens, uint256[] memory amounts);
    function totalAssets() external view returns (uint256);

    function earned(address holder) external view returns (uint256);
    function rewardRate() external view returns (uint256);
    function rewardOwed() external view returns (uint256);
    function feeOwed() external view returns (uint256);

    function seed(uint256 assets, address receiver) external returns (uint256 shares);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function mint(uint256 shares, address receiver) external returns (uint256 assets);
    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner)
        external
        returns (uint256 assets);
    function redeemAndClaim(uint256 shares, address receiver)
        external
        returns (uint256 assets, uint256 rewardPaid);

    function collectFees() external returns (bool allCollected);
    function harvest(uint256[] calldata maxAmounts, bytes calldata strategyData)
        external
        returns (uint256 outputReceived, uint256 keeperPaid);

    function harvest(bytes calldata strategyData)
        external
        returns (uint256 outputReceived, uint256 keeperPaid);
    function syncRewards() external returns (uint256 booked);
    function claim() external returns (uint256 paid);
    function claimTo(address recipient) external returns (uint256 paid);
    function claimFee() external returns (uint256 paid);
}
