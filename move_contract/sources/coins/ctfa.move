module liquidity::ctfa;

use sui::coin::{Self, TreasuryCap, Coin};

/// 代币 A 的类型定义。
/// 这是一个 "witness" 类型，用于确保 `init` 函数只被调用一次。
public struct CTFA has drop {}

/// 用于铸造 CTFA 代币的权限对象。
public struct MintCTFA<phantom CTFA> has key, store {
    id: UID,
    cap: TreasuryCap<CTFA>
}

/// 模块初始化函数，创建 CTFA 代币。
fun init(witness: CTFA, ctx: &mut TxContext) {
    let (treasury, metadata) = coin::create_currency(
        witness,
        6, // 小数位数
        b"CTFA",
        b"CTFA",
        b"CTFA Coin",
        option::none(),
        ctx,
    );
    let mint = MintCTFA<CTFA> {
        id: object::new(ctx),
        cap: treasury
    };
    // 将铸币权限对象共享，以便其他合约可以使用
    transfer::share_object(mint);
    // 冻结代币元数据，使其不可更改
    transfer::public_freeze_object(metadata);
}

/// 获取 CTFA 代币的总供应量。
public fun get_total_supply(mint: &MintCTFA<CTFA>): u64 {
    mint.cap.total_supply()
}

/// (包内可见) 为流动性池铸造初始代币。
/// 这个函数只在 `challenge::create_challenge` 中被调用。
public(package) fun mint_for_pool<CTFA>(mut mint: MintCTFA<CTFA>, ctx: &mut TxContext): Coin<CTFA> {
    // 铸造 10,000,000 个 CTFA 代币
    let coin_CTFA = mint.cap.mint(10000000, ctx);
    let MintCTFA<CTFA> {
        id: idb,
        cap: treasury
    } = mint;
    // 销毁 MintCTFA 对象并冻结 TreasuryCap，确保代币只被铸造一次。
    object::delete(idb);
    transfer::public_freeze_object(treasury);
    coin_CTFA
}

/// (仅测试) 在测试环境中共享铸币权限。
#[test_only]
public fun share_for_testing(witness: CTFA, ctx: &mut TxContext) {
    init(witness, ctx);
}