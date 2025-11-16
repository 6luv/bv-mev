// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// ─────────────────────────────────────
///  Uniswap V2 인터페이스들
/// ─────────────────────────────────────

interface IUniswapV2Factory {
    function getPair(
        address tokenA,
        address tokenB
    ) external view returns (address pair);
}

interface IUniswapV2Pair {
    function token0() external view returns (address);

    function token1() external view returns (address);

    function getReserves()
        external
        view
        returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);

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

/// ─────────────────────────────────────
///  Router 없이 직접 사용하기 위한 수학 라이브러리
///  - UniswapV2Library.getAmountOut 과 동일 공식
/// ─────────────────────────────────────
library UniV2Math {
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
///  FlashSwap + N풀 아비트라지 컨트랙트
///
///  - path:  [a, b, c, a]
///  - pools: [a-b 풀, b-c 풀, c-a 풀]
///  - 각 hop 마다 Uniswap 또는 Sushiswap 풀을 사용
/// ─────────────────────────────────────
contract FlashSwapArbV2 is IUniswapV2Callee {
    using UniV2Math for uint;

    address public owner;
    IUniswapV2Factory public uniFactory;
    IUniswapV2Factory public sushiFactory;

    event FlashSwapStarted(address indexed tokenBorrow, uint amount);
    event FlashSwapFinished(address indexed tokenBorrow, uint profit);
    event ProfitRescued(address indexed token, uint amount);

    constructor(address _uniFactory, address _sushiFactory) {
        owner = msg.sender;
        uniFactory = IUniswapV2Factory(_uniFactory);
        sushiFactory = IUniswapV2Factory(_sushiFactory);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    /// @notice 플래시 스왑 시작 (봇/테스트에서 호출하는 엔트리 포인트)
    /// @param path   토큰 경로 [a, b, c, a]
    /// @param pools  유동성 풀 경로 [a-b 풀, b-c 풀, c-a 풀] (길이 = path.length - 1)
    /// @param amountBorrow 플래시로 빌릴 첫 토큰(path[0]) 양
    function startFlashSwap(
        address[] calldata path,
        address[] calldata pools,
        uint amountBorrow
    ) external onlyOwner {
        require(path.length >= 2, "path too short");
        require(pools.length == path.length - 1, "pools length mismatch");

        address tokenBorrow = path[0];
        // a로 시작해서 a로 끝나는 경로만 허용 (a -> ... -> a)
        require(
            path[path.length - 1] == tokenBorrow,
            "path must start/end same token"
        );

        // 1. 각 hop이 실제 Uni 또는 Sushi에서 생성된 pair인지 검증
        for (uint i = 0; i < pools.length; i++) {
            address tokenIn = path[i];
            address tokenOut = path[i + 1];

            address uniPair = uniFactory.getPair(tokenIn, tokenOut);
            address sushiPair = sushiFactory.getPair(tokenIn, tokenOut);

            require(
                pools[i] == uniPair || pools[i] == sushiPair,
                "invalid pair for hop"
            );
        }

        // 2. 첫 풀을 플래시 스왑 제공 풀로 사용 (pairBorrow)
        address pairBorrowAddr = pools[0];
        require(pairBorrowAddr != address(0), "pairBorrow not exist");

        IUniswapV2Pair pairBorrow = IUniswapV2Pair(pairBorrowAddr);

        // 3. tokenBorrow 가 pairBorrow의 token0 또는 token1인지 확인
        address pairToken0 = pairBorrow.token0();
        address pairToken1 = pairBorrow.token1();
        require(
            tokenBorrow == pairToken0 || tokenBorrow == pairToken1,
            "tokenBorrow not in pairBorrow"
        );

        // 4. 어느 쪽을 out 으로 뺄지 결정
        uint amount0Out = tokenBorrow == pairToken0 ? amountBorrow : 0;
        uint amount1Out = tokenBorrow == pairToken1 ? amountBorrow : 0;

        // 5. 콜백에서 사용할 정보 encode
        //    - profitReceiver는 일단 owner로 고정 (테스트에서 balanceOf(owner) 확인하기 쉬움)
        bytes memory data = abi.encode(
            path,
            pools,
            amountBorrow,
            owner // profitReceiver
        );

        emit FlashSwapStarted(tokenBorrow, amountBorrow);

        // 6. 플래시 스왑 시작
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
            address[] memory path,
            address[] memory pools,
            uint amountBorrow,
            address profitReceiver
        ) = abi.decode(data, (address[], address[], uint, address));

        address pairBorrowAddr = pools[0];
        address tokenBorrow = path[0];

        // 1. caller 검증
        require(msg.sender == pairBorrowAddr, "caller is not pairBorrow");
        require(sender == address(this), "sender must be this contract");

        // 2. 빌린 금액 검증 (amount0/amount1 중 하나에만 값이 들어있어야 함)
        uint amountReceived = amount0 > 0 ? amount0 : amount1;
        require(amountReceived == amountBorrow, "amount mismatch");

        // 3. path/pools 를 따라 연속 스왑 수행
        uint currentAmount = amountBorrow;

        for (uint i = 0; i < pools.length; i++) {
            address tokenIn = path[i];
            address tokenOut = path[i + 1];
            currentAmount = _swapOnPair(
                pools[i],
                tokenIn,
                tokenOut,
                currentAmount
            );
        }

        // 마지막 토큰이 다시 tokenBorrow 여야 함
        require(path[path.length - 1] == tokenBorrow, "final token mismatch");

        uint finalBorrowBalance = IERC20(tokenBorrow).balanceOf(address(this));

        // 4. 플래시 론 상환액 계산 (0.3% 수수료 예시)
        uint fee = (amountBorrow * 3) / 997 + 1;
        uint amountToRepay = amountBorrow + fee;

        // 5. 상환 가능 여부 확인
        require(
            finalBorrowBalance >= amountToRepay,
            "no profit or insufficient to repay"
        );

        // 6. A 풀(pairBorrow)에 상환
        IERC20(tokenBorrow).transfer(pairBorrowAddr, amountToRepay);

        // 7. 남은 tokenBorrow는 이익
        uint profit = finalBorrowBalance - amountToRepay;
        if (profit > 0) {
            IERC20(tokenBorrow).transfer(profitReceiver, profit);
        }

        emit FlashSwapFinished(tokenBorrow, profit);
    }

    /// pairAddr 에서 tokenIn -> tokenOut 스왑
    /// path[i] → path[i+1] 로 amountIn 전량 스왑
    function _swapOnPair(
        address pairAddr,
        address tokenIn,
        address tokenOut,
        uint amountIn
    ) internal returns (uint amountOut) {
        IUniswapV2Pair pair = IUniswapV2Pair(pairAddr);

        address token0 = pair.token0();
        address token1 = pair.token1();

        (uint112 r0, uint112 r1, ) = pair.getReserves();

        if (tokenIn == token0 && tokenOut == token1) {
            // token0 -> token1
            amountOut = amountIn.getAmountOut(uint(r0), uint(r1));

            IERC20(tokenIn).transfer(pairAddr, amountIn);
            pair.swap(0, amountOut, address(this), new bytes(0));
        } else if (tokenIn == token1 && tokenOut == token0) {
            // token1 -> token0
            amountOut = amountIn.getAmountOut(uint(r1), uint(r0));

            IERC20(tokenIn).transfer(pairAddr, amountIn);
            pair.swap(amountOut, 0, address(this), new bytes(0));
        } else {
            revert("tokens not in pair");
        }
    }

    /// @notice 테스트/복구용: 컨트랙트에 남은 토큰 회수
    function rescueToken(address token) external onlyOwner {
        uint bal = IERC20(token).balanceOf(address(this));
        IERC20(token).transfer(owner, bal);
    }
}
