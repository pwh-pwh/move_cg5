module liquidity::ctfb;

use sui::coin::{Self, TreasuryCap, Coin};

/// 代币 B 的类型定义。
public struct CTFB has drop {}

/// 用于铸造 CTFB 代币的权限对象。
public struct MintCTFB<phantom CTFB> has key, store {
    id: UID,
    cap: TreasuryCap<CTFB>
}

/// 模块初始化函数，创建 CTFB 代币。
fun init(witness: CTFB, ctx: &mut TxContext) {
    let (treasury, metadata) = coin::create_currency(
        witness,
        6, // 小数位数
        b"CTFB",
        b"CTFB",
        b"CTFB Coin",
        option::none(),
        ctx,
    );
    let mint = MintCTFB<CTFB> {
        id: object::new(ctx),
        cap: treasury
    };
    transfer::share_object(mint);
    transfer::public_freeze_object(metadata);
}

/// 获取 CTFB 代币的总供应量。
public fun get_total_supply(mint: &MintCTFB<CTFB>): u64 {
    mint.cap.total_supply()
}

/// (包内可见) 为流动性池和空投铸造初始代币。
public(package) fun mint_for_pool<CTFB>(mut mint: MintCTFB<CTFB>, ctx: &mut TxContext): Coin<CTFB> {
    // 铸造 20,000,000 个 CTFB 代币。
    // 其中 10,000,000 用于初始流动性，10,000,000 用于空投。
    let coin_CTFB = mint.cap.mint(20000000, ctx);
    let MintCTFB<CTFB> {
        id: idb,
        cap: treasury
    } = mint;
    // 销毁 MintCTFB 对象并冻结 TreasuryCap，确保代币只被铸造一次。
    object::delete(idb);
    transfer::public_freeze_object(treasury);
    coin_CTFB
}

/// (仅测试) 在测试环境中共享铸币权限。
#[test_only]
public fun share_for_testing(witness: CTFB, ctx: &mut TxContext) {
    init(witness, ctx);
}