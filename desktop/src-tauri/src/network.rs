use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket};
use std::sync::Arc;
use tracing::{debug, info, warn};

use crate::server::ratelimit::RateLimiter;
use crate::state::AppState;

pub const UDP_DISCOVERY_PORT: u16 = 47822;
pub const UDP_DISCOVERY_MAGIC: &str = "CLIPSYNC_DISCOVER_V1";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct NetworkEndpoint {
    pub host: String,
    pub interface: String,
    pub kind: String, // "lan", "vpn", "custom", "virtual", "ipv6"
    pub label: String,
    pub priority: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct UdpDiscoveryResponse {
    id: String,
    name: String,
    port: u16,
    fp_prefix: String,
    hosts: Vec<String>,
    v: u32,
}

fn is_cgnat_vpn(v4: &Ipv4Addr) -> bool {
    let o = v4.octets();
    // RFC 6598 100.64.0.0/10 — used by Tailscale, Headscale, NetBird, ZeroTier, mesh VPNs
    o[0] == 100 && (o[1] & 0xc0) == 64
}

fn classify_interface(name: &str, ip: IpAddr) -> (&'static str, &'static str, u8) {
    let lower = name.to_lowercase();

    let is_vpn_name = lower.contains("tailscale")
        || lower.contains("wireguard")
        || lower.starts_with("wg")
        || lower.contains("zerotier")
        || lower.contains("headscale")
        || lower.contains("netbird")
        || lower.contains("tun")
        || lower.contains("tap")
        || lower.contains("vpn")
        || lower.contains("proton")
        || lower.contains("mullvad")
        || lower.contains("nord")
        || lower.contains("utun");

    let is_virtual_name = lower.contains("vethernet")
        || lower.contains("wsl")
        || lower.contains("docker")
        || lower.contains("hyper-v")
        || lower.contains("vmware")
        || lower.contains("virtualbox")
        || lower.contains("vbox")
        || lower.contains("podman");

    match ip {
        IpAddr::V4(v4) => {
            if is_cgnat_vpn(&v4) {
                return ("vpn", "Mesh VPN / Tailscale", 20);
            }
            if is_vpn_name {
                return ("vpn", "VPN", 25);
            }
            if is_virtual_name {
                return ("virtual", "Virtual Adapter", 80);
            }
            if v4.is_private() {
                // Prioritize physical Wi-Fi/Ethernet adapters
                if lower.contains("wi-fi")
                    || lower.contains("wifi")
                    || lower.contains("wlan")
                    || lower.contains("wireless")
                {
                    return ("lan", "Wi-Fi LAN", 10);
                }
                if lower.contains("ethernet") || lower.starts_with("eth") || lower.starts_with("en") {
                    return ("lan", "Ethernet LAN", 12);
                }
                return ("lan", "Local Network", 15);
            }
            if v4.is_link_local() {
                return ("virtual", "Link-Local", 90);
            }
            ("virtual", "Other IPv4", 95)
        }
        IpAddr::V6(v6) => {
            let seg0 = v6.segments()[0];
            if (seg0 & 0xfe00) == 0xfc00 {
                // Unique Local IPv6 (Tailscale fd7a:..., ZeroTier, WireGuard, home IPv6)
                if is_vpn_name {
                    return ("vpn", "VPN IPv6", 35);
                }
                return ("ipv6", "Local IPv6", 45);
            }
            ("virtual", "IPv6", 98)
        }
    }
}

/// Enumerates all usable LAN, VPN/Tailscale, IPv6 ULA, and optional custom host endpoints,
/// sorted from most preferred to least preferred.
pub fn list_network_endpoints(custom_host: Option<&str>) -> Vec<NetworkEndpoint> {
    let mut endpoints = Vec::new();
    let mut seen = HashSet::new();

    if let Some(custom) = custom_host {
        let trimmed = custom.trim();
        if !trimmed.is_empty() && seen.insert(trimmed.to_lowercase()) {
            endpoints.push(NetworkEndpoint {
                host: trimmed.to_string(),
                interface: "custom".to_string(),
                kind: "custom".to_string(),
                label: "Custom Host / DNS".to_string(),
                priority: 5,
            });
        }
    }

    // Best-effort primary route IP from UDP socket trick (works offline without sending packets)
    let routed_ip = UdpSocket::bind("0.0.0.0:0")
        .ok()
        .and_then(|s| s.connect("192.0.2.1:80").ok().and_then(|_| s.local_addr().ok()))
        .map(|a| a.ip())
        .filter(|ip| !ip.is_loopback() && !ip.is_unspecified());

    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            let ip = iface.ip();
            if ip.is_unspecified() || ip.is_multicast() {
                continue;
            }
            // Skip IPv6 link-local (requires scope id) and non-private public IPv6
            if let IpAddr::V6(v6) = ip {
                if (v6.segments()[0] & 0xfe00) != 0xfc00 {
                    continue;
                }
            }
            // Skip non-private, non-CGNAT IPv4 unless on a VPN interface
            if let IpAddr::V4(v4) = ip {
                let lower = iface.name.to_lowercase();
                let vpn_like = is_cgnat_vpn(&v4)
                    || lower.contains("tailscale")
                    || lower.contains("wg")
                    || lower.contains("wireguard")
                    || lower.contains("zerotier")
                    || lower.contains("tun")
                    || lower.contains("tap")
                    || lower.contains("vpn");
                if !v4.is_private() && !v4.is_link_local() && !vpn_like {
                    continue;
                }
                // Skip 169.254.x.x link-local noise when real interfaces exist
                if v4.is_link_local() {
                    continue;
                }
            }

            let host_str = ip.to_string();
            if !seen.insert(host_str.clone()) {
                continue;
            }

            let (kind, label, mut priority) = classify_interface(&iface.name, ip);
            if Some(ip) == routed_ip && kind == "lan" {
                priority = priority.saturating_sub(2);
            }

            endpoints.push(NetworkEndpoint {
                host: host_str,
                interface: iface.name,
                kind: kind.to_string(),
                label: label.to_string(),
                priority,
            });
        }
    }

    // Fallback to routed IP if interface enumeration yielded nothing
    if endpoints.iter().all(|e| e.kind == "custom") {
        if let Some(ip) = routed_ip {
            let host_str = ip.to_string();
            if seen.insert(host_str.clone()) {
                endpoints.push(NetworkEndpoint {
                    host: host_str,
                    interface: "default".to_string(),
                    kind: "lan".to_string(),
                    label: "Local Network".to_string(),
                    priority: 15,
                });
            }
        }
    }

    endpoints.sort_by(|a, b| a.priority.cmp(&b.priority).then_with(|| a.host.cmp(&b.host)));
    endpoints
}

/// Returns ordered list of deduplicated candidate hosts suitable for pairing & `/info`.
/// Includes LAN, VPN/Tailscale, and optional custom hostname, omitting noisy link-local/virtual unless nothing else exists.
pub fn candidate_hosts(custom_host: Option<&str>) -> Vec<String> {
    let endpoints = list_network_endpoints(custom_host);
    let preferred: Vec<String> = endpoints
        .iter()
        .filter(|e| e.kind != "virtual")
        .take(6)
        .map(|e| e.host.clone())
        .collect();

    if !preferred.is_empty() {
        preferred
    } else if !endpoints.is_empty() {
        endpoints.into_iter().take(4).map(|e| e.host).collect()
    } else {
        vec!["127.0.0.1".to_string()]
    }
}

/// Returns the best primary IPv4 address for backwards-compatible single-IP fields.
pub fn get_primary_lan_ip() -> String {
    let endpoints = list_network_endpoints(None);
    // Prefer IPv4 LAN first, then IPv4 VPN, then any IPv4
    if let Some(ep) = endpoints
        .iter()
        .find(|e| e.kind == "lan" && e.host.parse::<Ipv4Addr>().is_ok())
    {
        return ep.host.clone();
    }
    if let Some(ep) = endpoints
        .iter()
        .find(|e| e.kind == "vpn" && e.host.parse::<Ipv4Addr>().is_ok())
    {
        return ep.host.clone();
    }
    if let Some(ep) = endpoints
        .iter()
        .find(|e| e.host.parse::<Ipv4Addr>().is_ok())
    {
        return ep.host.clone();
    }
    "127.0.0.1".to_string()
}

/// Spawns a lightweight UDP discovery responder on port 47822.
/// Works across LANs even when multicast mDNS is blocked by DNS settings, firewalls, or router quirks.
pub async fn run_udp_discovery_responder(state: Arc<AppState>) {
    let bind_addr = SocketAddr::from(([0, 0, 0, 0], UDP_DISCOVERY_PORT));
    let socket = match tokio::net::UdpSocket::bind(bind_addr).await {
        Ok(s) => s,
        Err(e) => {
            warn!("UDP discovery responder could not bind port {}: {}", UDP_DISCOVERY_PORT, e);
            return;
        }
    };
    let _ = socket.set_broadcast(true);
    info!("UDP discovery responder listening on {}", bind_addr);

    let mut buf = [0u8; 512];
    loop {
        let (len, peer) = match socket.recv_from(&mut buf).await {
            Ok(v) => v,
            Err(e) => {
                debug!("UDP discovery recv error: {}", e);
                tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                continue;
            }
        };

        if !RateLimiter::is_private_ip(&peer.ip()) {
            continue;
        }

        let payload = match std::str::from_utf8(&buf[..len]) {
            Ok(s) => s.trim(),
            Err(_) => continue,
        };

        if !payload.starts_with(UDP_DISCOVERY_MAGIC) {
            continue;
        }

        let (device_id, device_name, port, custom_host) = {
            let cfg = state.config.read().await;
            (
                cfg.server_device_id.clone(),
                cfg.device_name.clone(),
                cfg.port,
                cfg.custom_host.clone(),
            )
        };

        // Optional filter: "CLIPSYNC_DISCOVER_V1 <device_id>"
        if let Some(target_id) = payload.strip_prefix(UDP_DISCOVERY_MAGIC).map(str::trim) {
            if !target_id.is_empty() && target_id != device_id {
                continue;
            }
        }

        let fp_prefix = {
            let fp = state.cert_fingerprint.read().await;
            fp.chars().take(16).collect::<String>()
        };

        let hosts = candidate_hosts(custom_host.as_deref());
        let response = UdpDiscoveryResponse {
            id: device_id,
            name: device_name,
            port,
            fp_prefix,
            hosts,
            v: 1,
        };

        if let Ok(json) = serde_json::to_vec(&response) {
            let _ = socket.send_to(&json, peer).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_cgnat_vpn_detection() {
        assert!(is_cgnat_vpn(&Ipv4Addr::new(100, 64, 0, 1)));
        assert!(is_cgnat_vpn(&Ipv4Addr::new(100, 100, 100, 100)));
        assert!(is_cgnat_vpn(&Ipv4Addr::new(100, 127, 255, 254)));
        assert!(!is_cgnat_vpn(&Ipv4Addr::new(100, 63, 255, 255)));
        assert!(!is_cgnat_vpn(&Ipv4Addr::new(100, 128, 0, 1)));
    }

    #[test]
    fn test_custom_host_has_highest_priority() {
        let eps = list_network_endpoints(Some("my-pc.tailnet.ts.net"));
        assert!(!eps.is_empty());
        assert_eq!(eps[0].host, "my-pc.tailnet.ts.net");
        assert_eq!(eps[0].kind, "custom");
    }

    #[test]
    fn test_get_primary_lan_ip_returns_ipv4() {
        let ip = get_primary_lan_ip();
        assert!(ip.parse::<Ipv4Addr>().is_ok(), "Expected IPv4, got {ip}");
    }
}
