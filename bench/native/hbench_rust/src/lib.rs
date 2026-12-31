//! Rustler baseline for the workloads in `native/hbench/work.blood`.
//! Both resources use `ResourceArc`. Only the counter uses a mutex here.
use rustler::{Binary, NifStruct, OwnedBinary, Resource, ResourceArc};
use std::collections::HashMap;
use std::sync::Mutex;

#[derive(NifStruct, Clone, Copy)]
#[module = "HBench.Point"]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[rustler::nif]
fn add(a: i64, b: i64) -> i64 {
    a + b
}

#[rustler::nif]
fn sum(xs: Vec<f64>) -> f64 {
    let mut t = 0.0;
    for x in xs {
        t += x;
    }
    t
}

#[rustler::nif]
fn xor(b: Binary<'_>) -> u8 {
    b.iter().fold(0u8, |a, x| a ^ x)
}

#[rustler::nif]
fn scale(ps: Vec<Point>, k: f64) -> Vec<Point> {
    ps.iter()
        .map(|p| Point {
            x: p.x * k,
            y: p.y * k,
        })
        .collect()
}

#[rustler::nif]
fn words(text: String) -> Vec<String> {
    text.split(' ').map(String::from).collect()
}

#[rustler::nif]
fn upcase(text: Binary<'_>) -> OwnedBinary {
    let mut out = OwnedBinary::new(text.len()).expect("1 MB is allocatable");
    for (o, b) in out.as_mut_slice().iter_mut().zip(text.iter()) {
        *o = b.to_ascii_uppercase();
    }
    out
}

#[rustler::nif]
fn join(parts: Vec<String>) -> String {
    parts.join(",")
}

fn frequencies_impl(words: Vec<String>) -> HashMap<String, u64> {
    let mut m = HashMap::with_capacity(words.len());
    for w in words {
        *m.entry(w).or_insert(0) += 1;
    }
    m
}

#[rustler::nif]
fn frequencies(words: Vec<String>) -> HashMap<String, u64> {
    frequencies_impl(words)
}

#[rustler::nif]
fn collatz(limit: u64) -> u64 {
    let mut best = 0;
    for n in 1..=limit {
        let mut x = n;
        let mut steps = 0;
        while x != 1 {
            x = if x % 2 == 0 { x / 2 } else { 3 * x + 1 };
            steps += 1;
        }
        if steps > best {
            best = steps;
        }
    }
    best
}

pub struct Table(HashMap<String, u64>);

impl Resource for Table {}

#[rustler::nif]
fn table_new(words: Vec<String>) -> ResourceArc<Table> {
    ResourceArc::new(Table(frequencies_impl(words)))
}

#[rustler::nif]
fn table_lookup(table: ResourceArc<Table>, word: String) -> u64 {
    table.0.get(&word).copied().unwrap_or(0)
}

pub struct Counter(Mutex<i64>);

impl Resource for Counter {}

#[rustler::nif]
fn counter_new(initial: i64) -> ResourceArc<Counter> {
    ResourceArc::new(Counter(Mutex::new(initial)))
}

#[rustler::nif]
fn counter_bump(counter: ResourceArc<Counter>, by: i64) -> i64 {
    let mut value = counter.0.lock().unwrap();
    *value += by;
    *value
}

fn load(env: rustler::Env<'_>, _term: rustler::Term<'_>) -> bool {
    env.register::<Table>().is_ok() && env.register::<Counter>().is_ok()
}

rustler::init!("Elixir.HBenchRust", load = load);
