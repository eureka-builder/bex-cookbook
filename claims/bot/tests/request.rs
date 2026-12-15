//! Pinned reference vectors for the wire: the request shape, the replacement uuid scheme, the
//! signature. If any of these change, the builder stops understanding us, so they fail loud.
use alloy::primitives::{address, keccak256, Address, B256, U256};
use alloy::signers::local::PrivateKeySigner;
use bex_claims::config::BotConfig;
use bex_claims::request::*;
use bex_claims::watchset::{SplitEntry, WatchSet};

const SPLIT: Address = address!("f8843981e7846945960f53243ca2fd42a579f719");

const CFG: &str = r#"
endpoints = ["http://localhost:1"]
rpc_http = "http://localhost:2"
executor = "0x2222222222222222222222222222222222222222"
signer_key_env = "BEX_TEST_SIGNER"
builder_share_bps = 5000
min_profit_wei = "2000000000000000"
"#;

const WS: &str = r#"
execute_gas = "250000"
wei_per_gas = "1000000000"
splits = [
  { split = "0xf8843981e7846945960f53243ca2fd42a579f719", accounts = ["0x138c3d30a724de380739aad9ec94e59e613a9008", "0x442c01498ed8205bfd9aab6b8cc5c810ed070c8f"], percent_allocations = [50000, 950000], distributor_fee = 1000 },
]
"#;

fn cfg() -> BotConfig {
    toml::from_str(CFG).unwrap()
}

fn ws() -> WatchSet {
    toml::from_str(WS).unwrap()
}

fn shard() -> Vec<SplitEntry> {
    ws().splits.clone()
}

#[test]
fn test_watchset_loads_and_shards() {
    let w = ws();
    assert_eq!(w.splits.len(), 1);
    assert_eq!(w.splits[0].split, SPLIT);
    assert_eq!(w.splits[0].accounts.len(), 2);
    assert_eq!(w.splits[0].percent_allocations, vec![50_000, 950_000]);
    assert_eq!(w.splits[0].distributor_fee, 1000);
    let s = bex_claims::watchset::shards(&w.splits, 32);
    assert_eq!(s.len(), 1);
    assert_eq!(s[0].len(), 1);
}

#[test]
fn test_watchset_rejects_mismatched_arrays() {
    let bad = WS.replace(
        "percent_allocations = [50000, 950000]",
        "percent_allocations = [50000]",
    );
    assert!(toml::from_str::<WatchSet>(&bad).is_ok()); // parses
    assert!(bex_claims::watchset::load_watchset(std::path::Path::new("/nonexistent")).is_err());
    // the length check lives in load_watchset; exercise it via a temp file
    let dir = std::env::temp_dir();
    let p = dir.join("claims-bad-watchset.toml");
    std::fs::write(&p, &bad).unwrap();
    let err = bex_claims::watchset::load_watchset(&p).unwrap_err();
    assert!(err.to_string().contains("differ in length"));
    let _ = std::fs::remove_file(&p);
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
    let a = replacement_uuid(signer, "claim-0");
    let a2 = replacement_uuid(signer, "claim-0");
    let b = replacement_uuid(signer, "claim-1");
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
    let w = ws();
    let req = build_request(
        &cfg(),
        &w,
        0,
        &shard(),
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
    assert_eq!(to, format!("{:#x}", code_target(signer, "claim-0", 101)));

    let execute = &v["bex"]["execute"];
    assert_eq!(execute["to"], "0x2222222222222222222222222222222222222222");
    assert_eq!(execute["appendComputeResult"], true);
    assert_eq!(execute["prefixArgs"], "0x");
    assert_eq!(execute["selector"].as_str().unwrap().len(), 10);
    // the selector really is execute((address,address[],uint32[],uint32,uint256,uint256,address,bytes32))
    let sig_text: &[u8] =
        b"execute((address,address[],uint32[],uint32,uint256,uint256,address,bytes32))";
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
        code_target(signer, "claim-0", 101),
        code_target(signer, "claim-0", 102)
    );
    assert_eq!(
        code_target(signer, "claim-0", 101),
        code_target(signer, "claim-0", 101)
    );
}

#[test]
fn test_solve_calldata_encodes_watchset() {
    let w = ws();
    let cd = solve_calldata(
        &w,
        &shard(),
        U256::from(2_000_000_000_000_000u64),
        5000,
        address!("00000000000000000000000000000000000000aa"),
        B256::ZERO,
    );
    // solve selector first, then the tuple head
    let sig_text: &[u8] =
        b"solve(((address,address[],uint32[],uint32)[],uint256,uint256,uint256,uint256,address,bytes32))";
    let sel = &keccak256(sig_text)[..4];
    assert_eq!(&cd[..4], sel);
    // the tuple is dynamic, so word0 after the selector is the outer offset (0x20)
    let outer = u64::from_be_bytes(cd[4 + 24..4 + 32].try_into().unwrap());
    assert_eq!(outer, 0x20);
    // deep in the tail: the split address must appear verbatim in the encoded entry
    let needle = SPLIT.as_slice();
    assert!(
        cd.windows(20).any(|w| w == needle),
        "the watch-set split must reach the solver verbatim"
    );
}

#[test]
fn test_gas_model_flows_into_calldata() {
    // wei_per_gas = 1 gwei and execute_gas = 250000 are watch-set constants; both must
    // reach the solver's cost floor verbatim
    let w = ws();
    let cd = solve_calldata(&w, &shard(), U256::ZERO, 5000, SPLIT, B256::ZERO);
    for want in [U256::from(1_000_000_000u64), U256::from(250_000u64)] {
        let needle = want.to_be_bytes::<32>();
        assert!(
            cd.windows(32).any(|w| w == needle),
            "gas model value {want} must reach the solver verbatim"
        );
    }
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
    let w = ws();
    let cd = solve_calldata(&w, &shard(), U256::from(42u64), 5000, SPLIT, B256::ZERO);
    let needle = U256::from(42u64).to_be_bytes::<32>();
    assert!(
        cd.windows(32).any(|w| w == needle),
        "the operator floor must reach the solver verbatim"
    );
}
