use anyhow::{Context, Result, bail};
use iroh::{RelayConfig, RelayMap, RelayMode, RelayUrl, endpoint::Builder};

use crate::state::RelayConfigFile;

#[derive(Debug, Clone, Default)]
pub(crate) struct ResolvedRelayConfig {
    pub(crate) url: Option<RelayUrl>,
    pub(crate) token: Option<String>,
}

pub(crate) fn load_relay_config(file: &RelayConfigFile) -> Result<ResolvedRelayConfig> {
    let env_url = std::env::var("MEOW_RELAY_URL").ok();
    let env_token = std::env::var("MEOW_RELAY_TOKEN").ok();
    resolve_relay_config(file, env_url.as_deref(), env_token.as_deref())
}

pub(crate) fn resolve_relay_config(
    file: &RelayConfigFile,
    env_url: Option<&str>,
    env_token: Option<&str>,
) -> Result<ResolvedRelayConfig> {
    let file_url = match file.url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => Some(parse_relay_url(raw)?),
        None => None,
    };

    let (url, url_changed_by_env) = match env_url {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                (None, file_url.is_some())
            } else {
                let parsed = parse_relay_url(trimmed)?;
                let changed = file_url
                    .as_ref()
                    .map(|existing| format_relay_url(existing) != format_relay_url(&parsed))
                    .unwrap_or(false);
                (Some(parsed), changed)
            }
        }
        None => (file_url, false),
    };

    let token = match env_token {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                None
            } else {
                Some(parse_relay_token(trimmed)?)
            }
        }
        None if url_changed_by_env => None,
        None => match file
            .token
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(raw) => Some(parse_relay_token(raw)?),
            None => None,
        },
    };

    if token.is_some() && url.is_none() {
        bail!("relay token requires a relay URL (set MEOW_RELAY_URL or relay.url in config.json)");
    }

    Ok(ResolvedRelayConfig { url, token })
}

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

pub(crate) fn parse_relay_token(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("relay token cannot be empty");
    }
    if !trimmed.is_ascii() {
        bail!("relay token must contain only printable ASCII characters");
    }
    if trimmed
        .bytes()
        .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
    {
        bail!("relay token must not contain whitespace or control characters");
    }
    Ok(trimmed.to_string())
}

pub(crate) fn format_relay_url(url: &RelayUrl) -> String {
    url.as_str().trim_end_matches('/').to_string()
}

pub(crate) fn build_relay_map(relay_url: &RelayUrl, relay_token: Option<&str>) -> RelayMap {
    let mut config = RelayConfig::from(relay_url.clone());
    if let Some(token) = relay_token {
        config = config.with_auth_token(token);
    }
    RelayMap::from(config)
}

pub(crate) fn apply_relay_mode(
    builder: Builder,
    relay_url: Option<&RelayUrl>,
    relay_token: Option<&str>,
) -> Builder {
    match relay_url {
        Some(url) => builder.relay_mode(RelayMode::Custom(build_relay_map(url, relay_token))),
        None => builder,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use iroh::{Endpoint, endpoint::presets};

    #[test]
    fn parses_valid_relay_tokens_and_trims_whitespace() {
        assert_eq!(parse_relay_token("abc-123_XYZ.=").unwrap(), "abc-123_XYZ.=");
        assert_eq!(parse_relay_token("  secret-tok  \n").unwrap(), "secret-tok");
    }

    #[test]
    fn rejects_invalid_relay_tokens_without_leaking_value() {
        for invalid in [
            "",
            "   ",
            "tok with space",
            "tok\twith\ttab",
            "tok\r\nEvil: header",
            "tok\x00nul",
            "tok\x7fdel",
            "non-ascii-é",
        ] {
            let err = parse_relay_token(invalid).expect_err("invalid token should fail");
            let msg = err.to_string();
            assert!(!msg.contains("Evil"), "error leaked token: {msg}");
            assert!(!msg.contains("non-ascii-é"), "error leaked token: {msg}");
            assert!(!msg.contains("tok with space"), "error leaked token: {msg}");
        }
    }

    #[test]
    fn resolves_relay_config_with_env_precedence_and_mismatch_guard() {
        let file = RelayConfigFile {
            url: Some("https://relay-a.example.com".to_string()),
            token: Some("file-tok".to_string()),
        };

        // File values used when env is unset
        let from_file = resolve_relay_config(&file, None, None).expect("resolve from file");
        assert_eq!(
            from_file.url.as_ref().map(format_relay_url).as_deref(),
            Some("https://relay-a.example.com")
        );
        assert_eq!(from_file.token.as_deref(), Some("file-tok"));

        // Env URL matching file URL keeps file token
        let same_env = resolve_relay_config(&file, Some("https://relay-a.example.com/"), None)
            .expect("resolve same env url");
        assert_eq!(same_env.token.as_deref(), Some("file-tok"));

        // Env URL overriding to a different origin does NOT leak file token
        let overridden = resolve_relay_config(&file, Some("https://relay-b.example.com"), None)
            .expect("resolve overridden url");
        assert_eq!(
            overridden.url.as_ref().map(format_relay_url).as_deref(),
            Some("https://relay-b.example.com")
        );
        assert_eq!(overridden.token, None);

        // Env URL + env token overrides both
        let both_env = resolve_relay_config(
            &file,
            Some("https://relay-b.example.com"),
            Some("  env-tok  "),
        )
        .expect("resolve both env");
        assert_eq!(both_env.token.as_deref(), Some("env-tok"));

        // Empty env URL clears URL and drops file token
        let cleared_url = resolve_relay_config(&file, Some("  "), None).expect("clear url");
        assert!(cleared_url.url.is_none());
        assert!(cleared_url.token.is_none());

        // Empty env token clears file token while keeping URL
        let cleared_tok = resolve_relay_config(&file, None, Some("")).expect("clear token");
        assert!(cleared_tok.url.is_some());
        assert!(cleared_tok.token.is_none());

        // Token without URL fails
        let token_only = RelayConfigFile {
            url: None,
            token: Some("secret-tok".to_string()),
        };
        assert!(resolve_relay_config(&token_only, None, None).is_err());
        assert!(resolve_relay_config(&RelayConfigFile::default(), None, Some("env-tok")).is_err());

        // Invalid token in config/env fails without leaking token value
        let err = resolve_relay_config(&file, None, Some("bad token value"))
            .expect_err("invalid env token fails");
        assert!(!err.to_string().contains("bad token value"));
    }

    #[test]
    fn build_relay_map_attaches_optional_auth_token() {
        let url = parse_relay_url("https://relay.example.com").expect("valid url");

        let without_token = build_relay_map(&url, None);
        let cfg = without_token
            .get(&url)
            .expect("relay entry present without token");
        assert_eq!(cfg.auth_token, None);

        let with_token = build_relay_map(&url, Some("secret-tok"));
        let cfg = with_token
            .get(&url)
            .expect("relay entry present with token");
        assert_eq!(cfg.auth_token.as_deref(), Some("secret-tok"));
    }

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

        let server = apply_relay_mode(
            Endpoint::builder(presets::N0),
            Some(&custom_relay),
            Some("test-token"),
        )
        .alpns(vec![alpn.to_vec()])
        .bind()
        .await
        .expect("bind server with custom relay");
        let client = apply_relay_mode(
            Endpoint::builder(presets::N0),
            Some(&custom_relay),
            Some("test-token"),
        )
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
