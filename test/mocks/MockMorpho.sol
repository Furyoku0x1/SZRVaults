// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IMorpho, IMorphoVault } from "../../src/interfaces/IMorpho.sol";
import { IChainlinkAggregator } from "../../src/oracles/ChainlinkOracle.sol";

contract MockChainlinkAggregator is IChainlinkAggregator {
    uint8 public decimals;
    int256 public answer;
    uint256 public updatedAt;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        answer = answer_;
        updatedAt = block.timestamp;
    }

    function setAnswer(int256 nextAnswer, uint256 nextUpdatedAt) external {
        answer = nextAnswer;
        updatedAt = nextUpdatedAt;
    }

    function latestRoundData()
        external
        view
        returns (uint80, int256, uint256, uint256, uint80)
    {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

/// @notice Minimal ERC-4626 Morpho Vault V2 / Borro lending vault mock with deposit cap and yield.
contract MockMorphoVault is ERC20, IMorphoVault {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    address public immutable asset;
    string internal vaultName;
    string internal vaultSymbol;
    uint256 public cap = type(uint256).max;
    uint256 public liquidLimit = type(uint256).max;
    bool public reportZeroMaxRedeem;
    bytes public lastDepositCalldata;

    constructor(address asset_, string memory name_, string memory symbol_) {
        asset = asset_;
        vaultName = name_;
        vaultSymbol = symbol_;
    }

    function name() public view override returns (string memory) {
        return vaultName;
    }

    function symbol() public view override returns (string memory) {
        return vaultSymbol;
    }

    function setCap(uint256 cap_) external {
        cap = cap_;
    }

    function setLiquidLimit(uint256 limit_) external {
        liquidLimit = limit_;
    }

    function setReportZeroMaxRedeem(bool flag) external {
        reportZeroMaxRedeem = flag;
    }

    function maxRedeem(address owner) external view returns (uint256) {
        if (reportZeroMaxRedeem) return 0;
        uint256 bal = balanceOf(owner);
        if (liquidLimit == type(uint256).max) return bal;
        uint256 capShares = previewDeposit(liquidLimit);
        return capShares < bal ? capShares : bal;
    }

    function totalAssets() public view returns (uint256) {
        return asset.balanceOf(address(this));
    }

    function maxDeposit(address) external view returns (uint256) {
        uint256 cur = totalAssets();
        return cap > cur ? cap - cur : 0;
    }

    function previewDeposit(uint256 assets) public view returns (uint256) {
        return assets.fullMulDiv(totalSupply() + 1e6, totalAssets() + 1);
    }

    function previewWithdraw(uint256 assets) public view returns (uint256) {
        return assets.fullMulDivUp(totalSupply() + 1e6, totalAssets() + 1);
    }

    function previewRedeem(uint256 shares) public view returns (uint256) {
        return shares.fullMulDiv(totalAssets() + 1, totalSupply() + 1e6);
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        return previewRedeem(shares);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        lastDepositCalldata = msg.data;
        if (totalAssets() + assets > cap) revert("cap");
        shares = previewDeposit(assets);
        asset.safeTransferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares)
    {
        shares = previewWithdraw(assets);
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        asset.safeTransfer(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner)
        external
        returns (uint256 assets)
    {
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        assets = previewRedeem(shares);
        if (assets > liquidLimit) revert("illiquid");
        if (liquidLimit != type(uint256).max) liquidLimit -= assets;
        _burn(owner, shares);
        asset.safeTransfer(receiver, assets);
    }
}

/// @notice Faithful Morpho Blue mock implementing `SharesMathLib` virtual shares (`1e6` / `1`),
/// `supply`, `supplyCollateral`, `borrow`, `repay` (assets or shares), `withdrawCollateral`, and
/// `setAuthorization`.
contract MockMorpho is IMorpho {
    using FixedPointMathLib for uint256;
    using SafeTransferLib for address;

    struct MarketState {
        uint128 totalSupplyAssets;
        uint128 totalSupplyShares;
        uint128 totalBorrowAssets;
        uint128 totalBorrowShares;
        uint128 lastUpdate;
        uint128 fee;
    }

    struct PositionState {
        uint256 supplyShares;
        uint128 borrowShares;
        uint128 collateral;
    }

    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    mapping(bytes32 id => MarketState) internal markets;
    mapping(bytes32 id => mapping(address user => PositionState)) internal posMap;
    mapping(address authorizer => mapping(address authorized => bool)) public isAuthorized;
    bytes public lastRepayCalldata;

    error Unauthorized();
    error InvalidInput();

    function accrueInterest(MarketParams memory) external { }

    function addInterest(bytes32 id, uint128 interest) external {
        markets[id].totalBorrowAssets += interest;
        markets[id].totalSupplyAssets += interest;
    }

    function setAuthorization(address authorized, bool newIsAuthorized) external {
        isAuthorized[msg.sender][authorized] = newIsAuthorized;
    }

    function supply(
        MarketParams memory mp,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory
    ) external returns (uint256 assetsSupplied, uint256 sharesSupplied) {
        if (shares != 0) revert InvalidInput();
        bytes32 id = keccak256(abi.encode(mp));
        MarketState storage m = markets[id];
        sharesSupplied = assets.fullMulDiv(
            uint256(m.totalSupplyShares) + VIRTUAL_SHARES,
            uint256(m.totalSupplyAssets) + VIRTUAL_ASSETS
        );
        assetsSupplied = assets;
        m.totalSupplyAssets += uint128(assets);
        m.totalSupplyShares += uint128(sharesSupplied);
        posMap[id][onBehalf].supplyShares += sharesSupplied;
        mp.loanToken.safeTransferFrom(msg.sender, address(this), assets);
    }

    function supplyCollateral(
        MarketParams memory mp,
        uint256 assets,
        address onBehalf,
        bytes memory
    ) external {
        bytes32 id = keccak256(abi.encode(mp));
        posMap[id][onBehalf].collateral += uint128(assets);
        mp.collateralToken.safeTransferFrom(msg.sender, address(this), assets);
    }

    function borrow(
        MarketParams memory mp,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external returns (uint256 assetsBorrowed, uint256 sharesBorrowed) {
        if (msg.sender != onBehalf) {
            if (!isAuthorized[onBehalf][msg.sender]) revert Unauthorized();
        }
        if (shares != 0) revert InvalidInput();
        bytes32 id = keccak256(abi.encode(mp));
        MarketState storage m = markets[id];
        sharesBorrowed = assets.fullMulDivUp(
            uint256(m.totalBorrowShares) + VIRTUAL_SHARES,
            uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS
        );
        assetsBorrowed = assets;
        m.totalBorrowAssets += uint128(assets);
        m.totalBorrowShares += uint128(sharesBorrowed);
        posMap[id][onBehalf].borrowShares += uint128(sharesBorrowed);
        mp.loanToken.safeTransfer(receiver, assets);
    }

    function repay(
        MarketParams memory mp,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory
    ) external returns (uint256 assetsRepaid, uint256 sharesRepaid) {
        lastRepayCalldata = msg.data;
        bytes32 id = keccak256(abi.encode(mp));
        MarketState storage m = markets[id];
        if (assets > 0) {
            sharesRepaid = assets.fullMulDiv(
                uint256(m.totalBorrowShares) + VIRTUAL_SHARES,
                uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS
            );
            assetsRepaid = assets;
        } else {
            assetsRepaid = shares.fullMulDivUp(
                uint256(m.totalBorrowAssets) + VIRTUAL_ASSETS,
                uint256(m.totalBorrowShares) + VIRTUAL_SHARES
            );
            sharesRepaid = shares;
        }
        posMap[id][onBehalf].borrowShares -= uint128(sharesRepaid);
        m.totalBorrowShares -= uint128(sharesRepaid);
        uint256 curBorrow = uint256(m.totalBorrowAssets);
        m.totalBorrowAssets = assetsRepaid >= curBorrow ? 0 : uint128(curBorrow - assetsRepaid);
        mp.loanToken.safeTransferFrom(msg.sender, address(this), assetsRepaid);
    }

    function withdrawCollateral(
        MarketParams memory mp,
        uint256 assets,
        address onBehalf,
        address receiver
    ) external {
        if (msg.sender != onBehalf) {
            if (!isAuthorized[onBehalf][msg.sender]) revert Unauthorized();
        }
        bytes32 id = keccak256(abi.encode(mp));
        posMap[id][onBehalf].collateral -= uint128(assets);
        mp.collateralToken.safeTransfer(receiver, assets);
    }

    function position(bytes32 id, address user)
        external
        view
        returns (uint256 supplyShares, uint128 borrowShares, uint128 collateral)
    {
        PositionState storage p = posMap[id][user];
        return (p.supplyShares, p.borrowShares, p.collateral);
    }

    function market(bytes32 id)
        external
        view
        returns (
            uint128 totalSupplyAssets,
            uint128 totalSupplyShares,
            uint128 totalBorrowAssets,
            uint128 totalBorrowShares,
            uint128 lastUpdate,
            uint128 fee
        )
    {
        MarketState storage m = markets[id];
        return (
            m.totalSupplyAssets,
            m.totalSupplyShares,
            m.totalBorrowAssets,
            m.totalBorrowShares,
            m.lastUpdate,
            m.fee
        );
    }
}
