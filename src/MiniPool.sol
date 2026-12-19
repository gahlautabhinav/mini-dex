// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MiniPool
/// @notice Constant-product (x·y = k) pool for one token pair, with a 0.30% swap fee and ERC20 LP shares.
/// @dev Written from scratch. The locked-minimum-liquidity idea is from the Uniswap v2 whitepaper (cited, not copied).
///      Accounting uses stored reserves, never `balanceOf`: tokens sent to the pool directly are ignored
///      (this blocks the donation step of the first-depositor share-inflation attack).
///      No admin, owner, pause or upgrade path. Fee-on-transfer and rebasing tokens are unsupported.
///      Rounding always favours the pool: outputs round down, required inputs round up.
contract MiniPool is ERC20, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint256 public constant MINIMUM_LIQUIDITY = 1000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    IERC20 public immutable token0;
    IERC20 public immutable token1;

    uint112 private reserve0;
    uint112 private reserve1;

    event Mint(address indexed sender, address indexed to, uint256 amount0, uint256 amount1, uint256 shares);
    event Burn(address indexed sender, address indexed to, uint256 amount0, uint256 amount1, uint256 shares);
    event Swap(address indexed sender, address indexed to, bool zeroForOne, uint256 amountIn, uint256 amountOut);

    error Expired();
    error BadDecimals();
    error IdenticalTokens();
    error InsufficientLiquidityMinted();
    error InsufficientLiquidity();
    error Slippage();
    error InsufficientOutput();
    error ZeroAmount();
    error Overflow();

    modifier ensure(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    constructor(IERC20 token0_, IERC20 token1_) ERC20("mini-dex LP", "MDLP") {
        if (address(token0_) == address(token1_)) revert IdenticalTokens();
        if (IERC20Metadata(address(token0_)).decimals() != 18 || IERC20Metadata(address(token1_)).decimals() != 18) {
            revert BadDecimals();
        }
        token0 = token0_;
        token1 = token1_;
    }

    function getReserves() external view returns (uint112, uint112) {
        return (reserve0, reserve1);
    }

    /// @notice Deposit both tokens for LP shares. After the first deposit the pool takes the
    ///         current ratio, rounding the paired amount up.
    function addLiquidity(
        uint256 amount0Desired,
        uint256 amount1Desired,
        uint256 amount0Min,
        uint256 amount1Min,
        address to,
        uint256 deadline
    ) external nonReentrant ensure(deadline) returns (uint256 amount0, uint256 amount1, uint256 shares) {
        if (amount0Desired == 0 || amount1Desired == 0) revert ZeroAmount();
        // Reserves are uint112, so larger amounts can never fit. Checking here also keeps every
        // product below (amount0 * amount1, amount * supply) far from uint256 overflow.
        if (amount0Desired > type(uint112).max || amount1Desired > type(uint112).max) revert Overflow();
        uint256 r0 = reserve0;
        uint256 r1 = reserve1;
        uint256 supply = totalSupply();

        if (supply == 0) {
            (amount0, amount1) = (amount0Desired, amount1Desired);
            uint256 root = Math.sqrt(amount0 * amount1);
            if (root <= MINIMUM_LIQUIDITY) revert InsufficientLiquidityMinted();
            shares = root - MINIMUM_LIQUIDITY;
            _mint(DEAD, MINIMUM_LIQUIDITY);
        } else {
            uint256 amount1Optimal = Math.mulDiv(amount0Desired, r1, r0, Math.Rounding.Ceil);
            if (amount1Optimal <= amount1Desired) {
                (amount0, amount1) = (amount0Desired, amount1Optimal);
            } else {
                // amount1Desired < ceil(a0·r1/r0) implies amount1Desired·r0/r1 < amount0Desired,
                // so the ceiling below is ≤ amount0Desired: no extra check needed.
                (amount0, amount1) = (Math.mulDiv(amount1Desired, r0, r1, Math.Rounding.Ceil), amount1Desired);
            }
            shares = Math.min(amount0 * supply / r0, amount1 * supply / r1);
            if (shares == 0) revert InsufficientLiquidityMinted();
        }
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();

        _setReserves(r0 + amount0, r1 + amount1);
        _mint(to, shares);
        token0.safeTransferFrom(msg.sender, address(this), amount0);
        token1.safeTransferFrom(msg.sender, address(this), amount1);
        emit Mint(msg.sender, to, amount0, amount1, shares);
    }

    /// @notice Burn LP shares for a pro-rata share of both reserves, rounded down.
    function removeLiquidity(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroAmount();
        uint256 r0 = reserve0;
        uint256 r1 = reserve1;
        uint256 supply = totalSupply();
        amount0 = shares * r0 / supply;
        amount1 = shares * r1 / supply;
        if (amount0 == 0 || amount1 == 0) revert InsufficientOutput();
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();

        _burn(msg.sender, shares);
        _setReserves(r0 - amount0, r1 - amount1);
        token0.safeTransfer(to, amount0);
        token1.safeTransfer(to, amount1);
        emit Burn(msg.sender, to, amount0, amount1, shares);
    }

    /// @notice Swap an exact input for at least `minAmountOut`. Pulls the input with transferFrom.
    /// @dev Reverts if the output rounds to zero, even when `minAmountOut` is zero.
    function swapExactIn(bool zeroForOne, uint256 amountIn, uint256 minAmountOut, address to, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert ZeroAmount();
        (uint256 rIn, uint256 rOut) = zeroForOne ? (uint256(reserve0), uint256(reserve1)) : (uint256(reserve1), uint256(reserve0));
        if (rIn + amountIn > type(uint112).max) revert Overflow();
        amountOut = getAmountOut(amountIn, rIn, rOut);
        if (amountOut == 0 || amountOut < minAmountOut) revert InsufficientOutput();

        (IERC20 tIn, IERC20 tOut) = zeroForOne ? (token0, token1) : (token1, token0);
        if (zeroForOne) _setReserves(rIn + amountIn, rOut - amountOut);
        else _setReserves(rOut - amountOut, rIn + amountIn);
        tIn.safeTransferFrom(msg.sender, address(this), amountIn);
        tOut.safeTransfer(to, amountOut);
        emit Swap(msg.sender, to, zeroForOne, amountIn, amountOut);
    }

    /// @notice Output for an exact input after the 0.30% fee, rounded down.
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();
        uint256 inWithFee = amountIn * 997;
        return inWithFee * reserveOut / (reserveIn * 1000 + inWithFee);
    }

    /// @notice Smallest input whose output is at least `amountOut`, rounded up.
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        if (amountOut == 0) revert ZeroAmount();
        if (reserveIn == 0 || amountOut >= reserveOut) revert InsufficientLiquidity();
        return Math.mulDiv(reserveIn * 1000, amountOut, (reserveOut - amountOut) * 997, Math.Rounding.Ceil);
    }

    function _setReserves(uint256 r0, uint256 r1) private {
        if (r0 > type(uint112).max || r1 > type(uint112).max) revert Overflow();
        // Both casts are safe: checked against type(uint112).max on the line above.
        // forge-lint: disable-next-line(unsafe-typecast)
        reserve0 = uint112(r0);
        // forge-lint: disable-next-line(unsafe-typecast)
        reserve1 = uint112(r1);
    }
}
