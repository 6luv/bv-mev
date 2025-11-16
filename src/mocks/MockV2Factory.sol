// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "../FlashSwapArbV2.sol";
import "./MockV2Pair.sol";

contract MockV2Factory is IUniswapV2Factory {
    // tokenA → tokenB → pair 주소
    mapping(address => mapping(address => address)) public override getPair;

    function createPair(address tokenA, address tokenB)
        external
        returns (address pair)
    {
        require(tokenA != tokenB, "IDENTICAL_ADDRESSES");

        (address token0, address token1) =
            tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);

        require(getPair[token0][token1] == address(0), "PAIR_EXISTS");

        // 새로운 페어 생성
        MockV2Pair p = new MockV2Pair(token0, token1);
        pair = address(p);

        // 매핑 등록
        getPair[token0][token1] = pair;
        getPair[token1][token0] = pair;
    }
}