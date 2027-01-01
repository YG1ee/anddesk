use hbb_common::{config::RELAY_PORT, log, timeout, tokio::net::lookup_host};
use std::net::{IpAddr, SocketAddr};

// An unknown name can keep the system resolver busy long before the ID server is tried.
const LOOKUP_TIMEOUT: u64 = 3_000;

/// Resolves `name` or `name:port`, only to an address inside a Tailscale range.
/// `None` means the input is to be treated as a peer ID.
pub(super) async fn resolve(peer: &str) -> Option<SocketAddr> {
    let (host, port) = split_host_port(peer)?;
    match timeout(LOOKUP_TIMEOUT, lookup_host((host, port))).await {
        Ok(Ok(addrs)) => pick(addrs),
        Ok(Err(e)) => {
            log::debug!("not a resolvable name: {}", e);
            None
        }
        Err(e) => {
            log::debug!("name lookup timed out: {}", e);
            None
        }
    }
}

fn split_host_port(peer: &str) -> Option<(&str, u16)> {
    let (host, port) = match peer.split_once(':') {
        Some((host, port)) => (host, port.parse().ok()?),
        None => (peer, (RELAY_PORT + 1) as u16),
    };
    // A letter is required: resolvers read a bare number such as a peer ID as an IPv4 address.
    let is_name = host.chars().any(|c| c.is_ascii_alphabetic())
        && host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.');
    is_name.then_some((host, port))
}

// IPv4 first: every version of the controlled side accepts it as a direct-access login name.
fn pick(addrs: impl Iterator<Item = SocketAddr>) -> Option<SocketAddr> {
    addrs
        .filter(|addr| is_tailscale_ip(addr.ip()))
        .min_by_key(|addr| addr.is_ipv6())
}

fn is_tailscale_ip(ip: IpAddr) -> bool {
    match ip {
        // 100.64.0.0/10
        IpAddr::V4(ip) => ip.octets()[0] == 100 && ip.octets()[1] & 0xc0 == 64,
        // fd7a:115c:a1e0::/48
        IpAddr::V6(ip) => ip.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_names_are_looked_up() {
        assert_eq!(split_host_port("my-host"), Some(("my-host", 21118)));
        assert_eq!(split_host_port("my-host:1234"), Some(("my-host", 1234)));
        assert_eq!(
            split_host_port("pc.tail1234.ts.net"),
            Some(("pc.tail1234.ts.net", 21118))
        );
        for id in ["123456789", "abc_def", "abc@server", "my-host:port", ""] {
            assert_eq!(split_host_port(id), None, "{id}");
        }
    }

    #[test]
    fn only_tailscale_addresses_are_used() {
        let addr = |s: &str| s.parse::<SocketAddr>().unwrap();
        let pick_from = |list: &[&str]| pick(list.iter().map(|s| addr(s)));
        assert_eq!(
            pick_from(&["[fd7a:115c:a1e0::1]:1", "192.168.0.2:1", "100.100.1.2:1"]),
            Some(addr("100.100.1.2:1"))
        );
        assert_eq!(
            pick_from(&["[fd7a:115c:a1e0::1]:1"]),
            Some(addr("[fd7a:115c:a1e0::1]:1"))
        );
        assert_eq!(
            pick_from(&["100.63.255.255:1", "100.128.0.1:1", "[fd7a:115c:a1e1::1]:1"]),
            None
        );
    }
}
