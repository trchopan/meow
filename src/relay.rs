use anyhow::{Context, Result, bail};
use iroh::{RelayMode, RelayUrl, endpoint::Builder};

pub(crate) fn parse_relay_url(raw: &str) -> Result<RelayUrl> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("relay URL cannot be empty");
    }

    let url: RelayUrl = trimmed
        .parse()
        .with_context(|| format!("invalid relay URL {trimmed:?}"))?;

    if !matches!(url.scheme(), "https" | "http") {
        bail!(
            "relay URL must use https:// or http:// scheme (got {:?})",
            url.scheme()
        );
    }
    if url.cannot_be_a_base() || url.host_str().is_none_or(|host| host.is_empty()) {
        bail!("relay URL must include a hostname");
    }
    if !url.username().is_empty() || url.password().is_some() {
        bail!("relay URL must not include credentials");
    }
    if url.query().is_some() || url.fragment().is_some() {
        bail!("relay URL must not include a query string or fragment");
    }
    if !matches!(url.path(), "" | "/") {
        bail!(
            "relay URL must not include a path (got {:?}); use the base relay origin such as https://relay.example.com",
            url.path()
        );
    }

    Ok(url)
}

pub(crate) fn format_relay_url(url: &RelayUrl) -> String {
    url.as_str().trim_end_matches('/').to_string()
}

pub(crate) fn apply_relay_mode(builder: Builder, relay_url: Option<&RelayUrl>) -> Builder {
    match relay_url {
        Some(url) => builder.relay_mode(RelayMode::custom([url.clone()])),
        None => builder,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use iroh::{Endpoint, endpoint::presets};

    #[test]
    fn parses_valid_https_and_http_relay_urls_preserving_hostname() {
        let https = parse_relay_url("https://relay.example.com").expect("valid https url");
        assert_eq!(https.host_str(), Some("relay.example.com"));
        assert_eq!(format_relay_url(&https), "https://relay.example.com");

        let with_port =
            parse_relay_url("  https://relay.example.com:8443/  ").expect("valid url with port");
        assert_eq!(with_port.port(), Some(8443));
        assert_eq!(
            format_relay_url(&with_port),
            "https://relay.example.com:8443"
        );

        let local_http = parse_relay_url("http://127.0.0.1:3340").expect("valid local http url");
        assert_eq!(format_relay_url(&local_http), "http://127.0.0.1:3340");

        let without_trailing_dot =
            parse_relay_url("https://aps1-1.relay.n0.iroh.link").expect("no trailing dot");
        assert_eq!(
            without_trailing_dot.host_str(),
            Some("aps1-1.relay.n0.iroh.link")
        );
        assert_eq!(
            format_relay_url(&without_trailing_dot),
            "https://aps1-1.relay.n0.iroh.link"
        );

        let with_trailing_dot =
            parse_relay_url("https://aps1-1.relay.n0.iroh.link.").expect("with trailing dot");
        assert_eq!(
            with_trailing_dot.host_str(),
            Some("aps1-1.relay.n0.iroh.link.")
        );
        assert_eq!(
            format_relay_url(&with_trailing_dot),
            "https://aps1-1.relay.n0.iroh.link."
        );
    }

    #[test]
    fn rejects_invalid_relay_urls() {
        for invalid in [
            "",
            "   ",
            "relay.example.com",
            "wss://relay.example.com",
            "ftp://relay.example.com",
            "https://",
            "https://user:pass@relay.example.com",
            "https://relay.example.com/relay",
            "https://relay.example.com?foo=bar",
            "https://relay.example.com#frag",
        ] {
            assert!(
                parse_relay_url(invalid).is_err(),
                "expected relay URL {invalid:?} to be rejected"
            );
        }
    }

    #[tokio::test]
    async fn custom_relay_endpoint_keeps_direct_p2p_connections_available() {
        let custom_relay = parse_relay_url("https://relay.example.invalid").expect("valid url");
        let alpn = b"meow/test-custom-relay/1";

        let server = apply_relay_mode(Endpoint::builder(presets::N0), Some(&custom_relay))
            .alpns(vec![alpn.to_vec()])
            .bind()
            .await
            .expect("bind server with custom relay");
        let client = apply_relay_mode(Endpoint::builder(presets::N0), Some(&custom_relay))
            .alpns(vec![alpn.to_vec()])
            .bind()
            .await
            .expect("bind client with custom relay");

        let server_addr = server.addr();
        assert!(
            server_addr.ip_addrs().next().is_some(),
            "custom relay endpoint should retain direct IP addresses"
        );

        let accept_task = tokio::spawn(async move {
            server
                .accept()
                .await
                .expect("accept incoming")
                .await
                .expect("complete handshake")
        });

        let client_conn = client
            .connect(server_addr, alpn)
            .await
            .expect("direct P2P connection should succeed even with custom relay");
        let server_conn = accept_task.await.expect("join accept task");

        client_conn.close(0u32.into(), b"done");
        server_conn.close(0u32.into(), b"done");
        client.close().await;
    }
}
