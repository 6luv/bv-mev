// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// A 풀에서 유니스왑 v2 플래시 스왑으로 토큰을 빌리고 
/// → 콜백(uniswapV2Call) 안에서 B 풀 거쳐 다시 A 풀로 스왑 
/// → A 풀에 원금 + 수수료를 상환
/// → 남은 토큰을 owner로 보내는 컨트랙트

///  인터페이스 정의
interface IUniswapV2Factory {
    function getPair(address tokenA, address tokenB) external view returns (address pair);
}

interface IUniswapV2Pair {
    function token0() external view returns (address);
    function token1() external view returns (address);

    function getReserves() external view returns (
        uint112 reserve0,
        uint112 reserve1,
        uint32 blockTimestampLast
    );

    function swap(
        uint amount0Out,
        uint amount1Out,
        address to,
        bytes calldata data
    ) external;
}

// Uniswap V2 플래시 스왑 콜백 인터페이스
interface IUniswapV2Callee {
    function uniswapV2Call(
        address sender,
        uint amount0,
        uint amount1,
        bytes calldata data
    ) external;
}

///  Router 없이 직접 사용
library UniV2Math {
    // UniswapV2Library.getAmountOut 과 동일한 공식
    function getAmountOut(
        uint amountIn,
        uint reserveIn,
        uint reserveOut
    ) internal pure returns (uint amountOut) {
        require(amountIn > 0, "INSUFFICIENT_INPUT_AMOUNT");
        require(reserveIn > 0 && reserveOut > 0, "INSUFFICIENT_LIQUIDITY");

        uint amountInWithFee = amountIn * 997; // 0.3% fee
        uint numerator = amountInWithFee * reserveOut;
        uint denominator = reserveIn * 1000 + amountInWithFee;
        amountOut = numerator / denominator;
    }
}

/// ─────────────────────────────────────
///  FlashSwap + 2풀 아비트라지 컨트랙트
///  - Factory + Pair 사용
///  - Router 사용 X
/// ─────────────────────────────────────

contract FlashSwapArbV2 is IUniswapV2Callee {
    using UniV2Math for uint;

    address public owner;
    IUniswapV2Factory public factory;

    constructor(address _factory) {
        owner = msg.sender;
        factory = IUniswapV2Factory(_factory);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    /// @notice 플래시 스왑 시작 (봇이 호출하는 엔트리 포인트)
    /// @param tokenA       두 풀(A,B)의 공통 토큰 A
    /// @param tokenB       두 풀(A,B)의 공통 토큰 B
    /// @param tokenBorrow  A 풀에서 빌릴 토큰 (tokenA 또는 tokenB)
    /// @param amountBorrow 빌릴 양
    /// @param otherPair    B 풀 주소 (다른 유동성 풀)
    function startFlashSwap(
        address tokenA,
        address tokenB,
        address tokenBorrow,
        uint amountBorrow,
        address otherPair
    ) external onlyOwner {
        // 1. A 풀(pairBorrow) 찾기
        address pairBorrowAddr = factory.getPair(tokenA, tokenB);
        require(pairBorrowAddr != address(0), "pairBorrow not exist");

        IUniswapV2Pair pairBorrow = IUniswapV2Pair(pairBorrowAddr);

        // 2. tokenBorrow 가 A 풀에 있는지 확인
        address pairToken0 = pairBorrow.token0();
        address pairToken1 = pairBorrow.token1();
        require(
            tokenBorrow == pairToken0 || tokenBorrow == pairToken1,
            "tokenBorrow not in pairBorrow"
        );

        // 3. 어느 쪽을 out 으로 뺄지 결정
        uint amount0Out = tokenBorrow == pairToken0 ? amountBorrow : 0;
        uint amount1Out = tokenBorrow == pairToken1 ? amountBorrow : 0;

        // 4. 콜백에서 사용할 정보 encode
        bytes memory data = abi.encode(
            pairBorrowAddr,    // A 풀 주소
            otherPair,         // B 풀 주소
            tokenBorrow,       // 상환해야 하는 토큰
            amountBorrow,      // 빌린 양
            msg.sender         // profitReceiver (이익 받을 주소, 여기선 owner)
        );

        // 5. 플래시 스왑 시작
        //    → data.length > 0 이므로 pairBorrow 내부에서 uniswapV2Call 이 호출됨
        pairBorrow.swap(amount0Out, amount1Out, address(this), data);
    }

    /// @notice Uniswap V2 Pair 에서 호출하는 콜백
    /// @dev  플래시 스왑 실제 사용 로직은 전부 여기서 처리
    function uniswapV2Call(
        address sender,
        uint amount0,
        uint amount1,
        bytes calldata data
    ) external override {
        (
            address pairBorrowAddr,
            address otherPairAddr,
            address tokenBorrow,
            uint amountBorrow,
            address profitReceiver
        ) = abi.decode(data, (address, address, address, uint, address));

        // 1. caller 검증
        require(msg.sender == pairBorrowAddr, "caller is not pairBorrow");
        require(sender == address(this), "sender must be this contract");

        // 2. 빌린 금액 검증
        uint amountReceived = amount0 > 0 ? amount0 : amount1;
        require(amountReceived == amountBorrow, "amount mismatch");

        // 3. B 풀에서 tokenBorrow -> tokenOther 스왑
        (address tokenOther, uint amountOther) = _swapOnOtherPair(
            otherPairAddr,
            tokenBorrow,
            amountBorrow
        );

        // 4. A 풀에서 tokenOther -> tokenBorrow 스왑
        uint finalBorrowBalance = _swapBackOnBorrowPair(
            pairBorrowAddr,
            tokenBorrow,
            tokenOther,
            amountOther
        );

        // 5. 플래시 론 상환액 계산 (0.3% 수수료 예시)
        uint fee = (amountBorrow * 3) / 997 + 1;
        uint amountToRepay = amountBorrow + fee;

        // 6. 상환 가능 + 이익 존재 여부 확인
        require(
            finalBorrowBalance >= amountToRepay,
            "no profit or insufficient to repay"
        );

        // 7. A 풀(pairBorrow)에 상환
        IERC20(tokenBorrow).transfer(pairBorrowAddr, amountToRepay);

        // 8. 남은 tokenBorrow 는 이익
        uint profit = finalBorrowBalance - amountToRepay;
        if (profit > 0) {
            IERC20(tokenBorrow).transfer(profitReceiver, profit);
        }
    }

    /// @dev 1단계: B 풀(otherPair)에서 tokenBorrow -> tokenOther 스왑
    /// @return tokenOther  B 풀에서 받은 다른 토큰 주소
    /// @return amountOther 받은 양
    function _swapOnOtherPair(
        address otherPairAddr,
        address tokenBorrow,
        uint amountBorrow
    ) internal returns (address tokenOther, uint amountOther) {
        IUniswapV2Pair otherPair = IUniswapV2Pair(otherPairAddr);

        address otherToken0 = otherPair.token0();
        address otherToken1 = otherPair.token1();

        (uint112 r0, uint112 r1, ) = otherPair.getReserves();

        if (tokenBorrow == otherToken0) {
            tokenOther = otherToken1;

            uint amountOut = amountBorrow.getAmountOut(uint(r0), uint(r1));

            IERC20(tokenBorrow).transfer(otherPairAddr, amountBorrow);
            // token0 -> token1
            otherPair.swap(0, amountOut, address(this), new bytes(0));

            amountOther = amountOut;
        } else if (tokenBorrow == otherToken1) {
            tokenOther = otherToken0;

            uint amountOut = amountBorrow.getAmountOut(uint(r1), uint(r0));

            IERC20(tokenBorrow).transfer(otherPairAddr, amountBorrow);
            // token1 -> token0
            otherPair.swap(amountOut, 0, address(this), new bytes(0));

            amountOther = amountOut;
        } else {
            revert("tokenBorrow not in otherPair");
        }
    }

    /// @dev 2단계: A 풀(pairBorrowAddr)에서 tokenOther -> tokenBorrow 스왑
    /// @return finalBorrowBalance 마지막에 이 컨트랙트가 가진 tokenBorrow 잔고
    function _swapBackOnBorrowPair(
        address pairBorrowAddr,
        address tokenBorrow,
        address tokenOther,
        uint amountOther
    ) internal returns (uint finalBorrowBalance) {
        IUniswapV2Pair pairBorrow = IUniswapV2Pair(pairBorrowAddr);

        address borrowToken0 = pairBorrow.token0();
        address borrowToken1 = pairBorrow.token1();

        (uint112 r0a, uint112 r1a, ) = pairBorrow.getReserves();

        if (tokenOther == borrowToken0) {
            require(tokenBorrow == borrowToken1, "tokenBorrow mismatch 1");

            // tokenOther(token0) -> tokenBorrow(token1)
            uint amountOut2 = amountOther.getAmountOut(uint(r0a), uint(r1a));

            IERC20(tokenOther).transfer(pairBorrowAddr, amountOther);
            pairBorrow.swap(0, amountOut2, address(this), new bytes(0));
        } else if (tokenOther == borrowToken1) {
            require(tokenBorrow == borrowToken0, "tokenBorrow mismatch 2");

            // tokenOther(token1) -> tokenBorrow(token0)
            uint amountOut2 = amountOther.getAmountOut(uint(r1a), uint(r0a));

            IERC20(tokenOther).transfer(pairBorrowAddr, amountOther);
            pairBorrow.swap(amountOut2, 0, address(this), new bytes(0));
        } else {
            revert("tokenOther not in pairBorrow");
        }

        // 마지막 tokenBorrow 잔고
        finalBorrowBalance = IERC20(tokenBorrow).balanceOf(address(this));
    }

    /// @notice 테스트/복구용: 컨트랙트에 남은 토큰 회수
    function rescueToken(address token) external onlyOwner {
        uint bal = IERC20(token).balanceOf(address(this));
        IERC20(token).transfer(owner, bal);
    }
}
