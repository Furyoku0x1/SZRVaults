// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Public interface of `IndexYieldVault`.
interface IIndexYieldVault {
    function asset() external view returns (address);
    function indexPool() external view returns (address);
    function strategy() external view returns (address);
    function outputToken() external view returns (address);
    function curator() external view returns (address);

    function principalShares() external view returns (uint256);
    function pendingYieldShares() external view returns (uint256);
    function lastGrowthIndex() external view returns (uint256);
    function harvestableYieldShares() external view returns (uint256);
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

    function accrue() external returns (uint256 accrued);
    function harvest(uint256 maxShares, bytes calldata strategyData)
        external
        returns (uint256 sharesHarvested, uint256 outputReceived, uint256 keeperPaid);

    function harvest(bytes calldata strategyData)
        external
        returns (uint256 sharesHarvested, uint256 outputReceived, uint256 keeperPaid);
    function syncRewards() external returns (uint256 booked);
    function claim() external returns (uint256 paid);
    function claimTo(address recipient) external returns (uint256 paid);
    function claimFee() external returns (uint256 paid);
}
