use tracing_subscriber::EnvFilter;
use uniconsole_server::{app, config::Config};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // 没有 .env 是正常的（生产环境由 systemd 注入）；有却读不全必须报错，
    // 否则出错那一行之后的设置会被悄悄忽略
    if let Err(e) = dotenvy::dotenv()
        && !e.not_found()
    {
        anyhow::bail!(
            "读取 .env 失败：{e}。值里有空格时要加引号，如 MAIL_FROM=\"UniConsole <a@b.com>\""
        );
    }
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "uniconsole_server=info,tower_http=info".into()),
        )
        .init();

    app::run(Config::from_env()?).await
}
