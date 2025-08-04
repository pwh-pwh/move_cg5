module liquidity::lp;

use liquidity::pool;

/// LP (流动性提供者) 代币的类型定义。
/// 这也是一个 "witness" 类型。
public struct LP has drop {}

/// 模块初始化函数。
/// 它调用 `pool` 模块中的 `create_lp_coin` 函数来创建 LP 代币的
/// `CreatePoolCap`，该凭证随后用于创建流动性池。
fun init(witness: LP, ctx: &mut TxContext) {
    pool::create_lp_coin<LP>(witness, 6, ctx);
}

/// (仅测试) 在测试环境中初始化 LP 代币。
#[test_only]
public fun share_for_testing(witness: LP, ctx: &mut TxContext) {
    init(witness, ctx);
}