#[path = "../tests/support/mod.rs"]
#[allow(dead_code)]
mod support;

#[tokio::main]
async fn main() {
    let relay = support::Relay::start().await;
    println!("{}", relay.url);
    std::future::pending::<()>().await;
}
