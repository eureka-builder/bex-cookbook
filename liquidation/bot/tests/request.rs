//! Pinned reference vectors for the wire: the request shape, the replacement uuid scheme, the
//! signature. If any of these change, the builder stops understanding us, so they fail loud.
use alloy::primitives::{address, keccak256, Address, B256, U256};
use alloy::signers::local::PrivateKeySigner;
use bex_liquidation::config::BotConfig;
use bex_liquidation::request::*;
use bex_liquidation::watchset::WatchSet;

const USDC: Address = address!("A0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48");
const POOL: Address = address!("88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640");
const USER: Address = address!("98Cb1557bEabdf403D4ff7A44677769a6a0A5eB0");

const CFG: &str = r#"
endpoints = ["http://localhost:1"]
rpc_http = "http://localhost:2"
executor = "0x2222222222222222222222222222222222222222"
signer_key_env = "BEX_TEST_SIGNER"
builder_share_bps = 5000
min_profit_wei = "2000000000000000"
"#;

const WS: &str = r#"
pool = "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640"
debt_asset = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
zero_for_one = true
debt_decimals = 6
bonus_bps = 500
conversion_bps = 150
execute_gas = "1800000"
users = ["0x98Cb1557bEabdf403D4ff7A44677769a6a0A5eB0"]
"#;

fn cfg() -> BotConfig {
    toml::from_str(CFG).unwrap()
}

fn ws() -> WatchSet {
    toml::from_str(WS).unwrap()
}

#[test]
fn test_watchset_loads_and_shards() {
    let w = ws();
    assert_eq!(w.users, vec![USER]);
    assert_eq!(w.pool, POOL);
    assert_eq!(w.debt_asset, USDC);
    assert!(w.zero_for_one);
    let s = bex_liquidation::watchset::shards(&w.users, 1);
    assert_eq!(s.len(), 1);
    assert_eq!(s[0], vec![USER]);
}

#[test]
fn test_tag_is_signer_left_padded() {
    let signer = address!("00000000000000000000000000000000000000aa");
    let t = tag(signer);
    let mut expect = [0u8; 32];
    expect[12..].copy_from_slice(signer.as_slice());
    assert_eq!(t, B256::from(expect));
}

#[test]
fn test_replacement_uuid_deterministic_and_shard_separated() {
    let signer = address!("00000000000000000000000000000000000000aa");
    let a = replacement_uuid(signer, "liq-0");
    let a2 = replacement_uuid(signer, "liq-0");
    let b = replacement_uuid(signer, "liq-1");
    assert_eq!(
        a, a2,
        "same signer same shard: same uuid, so blocks replace rather than pile up"
    );
    assert_ne!(a, b, "different shards must not replace each other");
    // uuid v5: version nibble 5, variant bits 10xx
    let bytes = a.as_bytes();
    assert_eq!(bytes[6] >> 4, 5);
    assert_eq!(bytes[8] >> 6, 0b10);
}

#[test]
fn test_request_json_shape() {
    let signer = address!("00000000000000000000000000000000000000aa");
    let req = build_request(
        &cfg(),
        &ws(),
        0,
        &[USER],
        101,
        signer,
        Some(vec![0x60, 0x60].into()),
    );
    let v = serde_json::to_value(&req).unwrap();

    assert_eq!(v["targetBlock"], 101);
    assert_eq!(v["replacementSeqNumber"], 101);
    assert!(v["replacementUuid"].as_str().unwrap().len() == 36);
    // seq = target block: the next head's request replaces this one instead of stacking
    assert_eq!(v["replacementSeqNumber"], v["targetBlock"]);

    let compute = &v["bex"]["compute"];
    assert!(compute["calldata"].as_str().unwrap().starts_with("0x"));
    assert_eq!(compute["code"], "0x6060");
    // code mode: a fresh target per block, so nobody can kill the lane with 1 wei
    let to = compute["to"].as_str().unwrap();
    assert_eq!(to, format!("{:#x}", code_target(signer, "liq-0", 101)));

    let execute = &v["bex"]["execute"];
    assert_eq!(execute["to"], "0x2222222222222222222222222222222222222222");
    assert_eq!(execute["appendComputeResult"], true);
    assert_eq!(execute["prefixArgs"], "0x");
    assert_eq!(execute["selector"].as_str().unwrap().len(), 10);
    // the selector really is execute((address,address,bool,uint256,uint160,(address,uint256)[],uint256,uint256,address,bytes32))
    let sig_text: &[u8] = b"execute((address,address,bool,uint256,uint160,(address,uint256)[],uint256,uint256,address,bytes32))";
    let expect_sel = &keccak256(sig_text)[..4];
    assert_eq!(
        execute["selector"].as_str().unwrap(),
        format!("0x{}", alloy::hex::encode(expect_sel))
    );
}

#[test]
fn test_code_target_moves_with_the_block() {
    let signer = address!("00000000000000000000000000000000000000aa");
    assert_ne!(
        code_target(signer, "liq-0", 101),
        code_target(signer, "liq-0", 102)
    );
    assert_eq!(
        code_target(signer, "liq-0", 101),
        code_target(signer, "liq-0", 101)
    );
}

#[test]
fn test_solve_calldata_encodes_watchset() {
    let cd = solve_calldata(
        &ws(),
        &[USER],
        U256::from(2_000_000_000_000_000u64),
        5000,
        address!("00000000000000000000000000000000000000aa"),
        B256::ZERO,
    );
    // solve selector first, then the tuple head: users offset, pool, debt asset, zeroForOne
    assert!(cd.len() > 4 + 32 * 10);
    let sig_text: &[u8] = b"solve((address[],address,address,bool,uint256,uint256,uint256,uint160,uint256,uint256,uint256,uint16,address,bytes32))";
    let sel = &keccak256(sig_text)[..4];
    assert_eq!(&cd[..4], sel);
    // the tuple is dynamic, so word0 after the selector is the outer offset (0x20); then the
    // tuple head: word1 is the users-array offset, word2 is the pool, left-padded
    let outer = u64::from_be_bytes(cd[4 + 24..4 + 32].try_into().unwrap());
    assert_eq!(outer, 0x20);
    let word = &cd[4 + 64..4 + 96];
    assert_eq!(&word[12..], POOL.as_slice());
}

#[test]
fn test_signature_is_eip191_over_keccak_hex() {
    // a fixed key signs a fixed body: the vector never moves
    let key: PrivateKeySigner =
        "0x0000000000000000000000000000000000000000000000000000000000000001"
            .parse()
            .unwrap();
    let body = br#"{"jsonrpc":"2.0","id":1,"method":"bex_simulate","params":[]}"#;
    let sig = flashbots_signature(&key, body);
    let (addr, s) = sig.split_once(':').unwrap();
    assert_eq!(addr, "0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf");
    assert!(
        s.starts_with("0x") && s.len() == 132,
        "65-byte signature, hex"
    );
    // determinism: same input, same signature
    assert_eq!(sig, flashbots_signature(&key, body));
}

#[test]
fn test_min_profit_flows_into_calldata() {
    let cd = solve_calldata(&ws(), &[USER], U256::from(42u64), 5000, USER, B256::ZERO);
    let needle = U256::from(42u64).to_be_bytes::<32>();
    assert!(
        cd.windows(32).any(|w| w == needle),
        "the operator floor must reach the solver verbatim"
    );
}
