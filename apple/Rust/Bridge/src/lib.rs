//! JSON boundary for the Swift clients. Network requests run on worker queues.
#[cfg(target_os = "macos")]
mod consent;
mod discovery;
use freedesk_core::{
    api::{ApiClient, ApiError, PatchDeviceRequest, PublicNode, RegisterDeviceRequest, PLATFORM},
    connection::{
        cancel_lan_control, fetch_host_capabilities, poll_lan_control, prepare_lan_stream_fast,
        probe_remote_bandwidth_with_size, request_lan_control, select_fast_connect_tier,
        ConnectCandidates,
    },
    lan::{compute_pairing_tag, sanitize_lan_ips},
    mesh::derive_deterministic_ipv4,
    model::{RouteKind, StreamConnectResult},
    session::{ActiveTempPairing, PairingRole},
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum LocalRequest {
    Address {
        id: String,
    },
    UpdateEndpoint,
    LanTick {
        config: discovery::Config,
    },
    LanStop,
    LanIps,
    LanPeer {
        ip: std::net::Ipv4Addr,
    },
    #[cfg(target_os = "macos")]
    LanConsent {
        input: Value,
    },
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum Request {
    SendOtp {
        email: String,
    },
    Login {
        email: String,
        password: String,
        device_id: Option<String>,
    },
    Register {
        email: String,
        password: String,
    },
    Verify {
        email: String,
        code: String,
        device_id: Option<String>,
    },
    Refresh {
        token: String,
    },
    Logout {
        token: String,
        id: Option<String>,
    },
    LatestRelease,
    RegisterDevice {
        token: String,
        id: String,
        name: String,
        ip: String,
        allow: bool,
        evict_device_id: Option<String>,
    },
    Bootstrap {
        token: String,
    },
    Devices {
        token: String,
    },
    Reorder {
        token: String,
        device_ids: Vec<String>,
    },
    Heartbeat {
        token: String,
        id: String,
        ip: String,
    },
    Update {
        token: String,
        id: String,
        name: Option<String>,
        allow: Option<bool>,
    },
    Delete {
        token: String,
        id: String,
    },
    Create {
        name: String,
    },
    Join {
        code: String,
        name: String,
    },
    Status {
        code: String,
        token: String,
        ip: String,
    },
    Destroy {
        code: String,
        token: String,
    },
    PrepareLan {
        #[serde(flatten)]
        target: LanTarget,
        quality: String,
    },
    ProbeLan(LanTarget),
    LanRequest {
        ip: String,
        port: u16,
        name: String,
        device_id: Option<String>,
    },
    LanPoll {
        ip: String,
        port: u16,
        request_id: String,
    },
    LanCancel {
        ip: String,
        port: u16,
        request_id: String,
    },
    Prepare {
        port: u16,
        secret: String,
        quality: String,
        direct: bool,
    },
    Probe {
        port: u16,
        secret: String,
        direct: bool,
    },
}

#[derive(Deserialize)]
struct LanTarget {
    ips: Vec<String>,
    port: u16,
    secret: String,
    device_id: Option<String>,
    pairing_code: Option<String>,
}

fn peers(nodes: &[PublicNode]) -> Vec<&str> {
    nodes.iter().map(|n| n.uri.as_str()).collect()
}

fn pairing(session: ActiveTempPairing, nodes: &[PublicNode], host_ips: &[String]) -> Value {
    json!({
        "host_lan_ips": sanitize_lan_ips(host_ips), "pairing_code_tag": compute_pairing_tag(&session.code),
        "code": session.code, "role": session.role, "session_token": session.session_token,
        "cidr": session.role.ipv4_cidr(), "expires_at": session.expires_at,
        "host_ip": PairingRole::Host.ipv4_cidr().split('/').next(),
        "controller_ip": PairingRole::Controller.ipv4_cidr().split('/').next(),
        "peer_name": session.peer_name, "peers": peers(nodes),
        "mesh": {"network_name": session.mesh_network_name, "network_secret": session.mesh_network_secret}
    })
}

const MESH_FORWARD: &str = "127.0.0.1";

// Route type comes from EasyTier, not the loopback address of the TCP forward.
fn mesh_route(direct: bool) -> RouteKind {
    if direct {
        RouteKind::P2p
    } else {
        RouteKind::Relay
    }
}

async fn mesh_stream_port(port: u16, secret: &str) -> Result<u16, String> {
    if port == 0 || secret.trim().is_empty() {
        return Err("缺少目标设备信息".into());
    }
    let caps = fetch_host_capabilities(MESH_FORWARD, port, secret).await?;
    caps.check_available()?;
    if caps.stream_port == 0 {
        return Err("目标串流端口无效".into());
    }
    Ok(caps.stream_port)
}

async fn prepare(port: u16, secret: &str, quality: &str, direct: bool) -> Result<Value, String> {
    let started = std::time::Instant::now();
    let stream_port = mesh_stream_port(port, secret).await?;
    let rtt_ms = (started.elapsed().as_secs_f64() * 100_000.0).round() / 100.0;
    let route = mesh_route(direct);
    let tier = select_fast_connect_tier(quality, route);
    Ok(json!({"stream_port":stream_port, "tier":tier, "rtt_ms":rtt_ms, "route":route}))
}

async fn probe(ip: &str, port: u16, route: RouteKind) -> Result<Value, ApiError> {
    let bytes = if route == RouteKind::Relay {
        512 * 1024
    } else {
        2 * 1024 * 1024
    };
    let metrics = probe_remote_bandwidth_with_size(ip, port, bytes)
        .await
        .map_err(ApiError::InvalidResponse)?;
    Ok(json!({"route":route, "rtt_ms":metrics.rtt_ms, "throughput_mbps":metrics.throughput_mbps}))
}

impl LanTarget {
    async fn prepare(self, quality: &str) -> Result<Option<StreamConnectResult>, ApiError> {
        let device_id = self.device_id.filter(|id| !id.trim().is_empty());
        let pairing_code = self.pairing_code.filter(|code| !code.trim().is_empty());
        if self.port == 0
            || self.secret.trim().is_empty()
            || (device_id.is_none() && pairing_code.is_none())
        {
            return Err(ApiError::InvalidResponse("缺少局域网目标信息".into()));
        }
        let candidates = ConnectCandidates {
            lan_ips: sanitize_lan_ips(&self.ips)
                .into_iter()
                .filter(|ip| check_peer(ip, self.port).is_ok())
                .collect(),
            expected_device_id: device_id,
            expected_pairing_code: pairing_code,
            gateway_port: Some(self.port),
            virtual_ip: None,
        };
        prepare_lan_stream_fast(&candidates, "", &self.secret, quality, false)
            .await
            .map_err(ApiError::InvalidResponse)
    }
}

fn check_peer(ip: &str, port: u16) -> Result<(), ApiError> {
    if port != 0 && ip.parse().is_ok_and(discovery::is_local_peer) {
        Ok(())
    } else {
        Err(ApiError::InvalidResponse("目标不在本机物理局域网内".into()))
    }
}

async fn dispatch(req: Request) -> Result<Value, ApiError> {
    use Request::*;
    let api = ApiClient::default();
    Ok(match req {
        SendOtp { email } => json!(api.send_email_otp(&email).await?),
        Login {
            email,
            password,
            device_id,
        } => json!(api.login(&email, &password, device_id.as_deref()).await?),
        Register { email, password } => json!(api.register(&email, &password).await?),
        Verify {
            email,
            code,
            device_id,
        } => json!(
            api.verify_email_otp(&email, &code, device_id.as_deref())
                .await?
        ),
        Refresh { token } => json!(api.refresh(&token).await?),
        Logout { token, id } => {
            api.logout_device(&token, id.as_deref()).await?;
            json!(true)
        }
        LatestRelease => json!({
            "release": api.fetch_latest_release(PLATFORM, freedesk_core::api::ARCH).await?
        }),
        RegisterDevice {
            token,
            id,
            name,
            ip,
            allow,
            evict_device_id,
        } => {
            json!(
                api.register_device(
                    &token,
                    &RegisterDeviceRequest {
                        id: Some(id),
                        hostname: name.clone(),
                        device_name: name,
                        os: PLATFORM.into(),
                        machine_id: None,
                        virtual_ip: Some(ip),
                        lan_ips: discovery::local_ips(),
                        allow_remote: allow,
                        prefer_virtual_display: false,
                        device_pubkey: None,
                        evict_device_id,
                    }
                )
                .await?
            )
        }
        Bootstrap { token } => {
            let b = api.network_bootstrap(&token).await?;
            json!({"mesh": b.mesh, "peers": peers(&b.public_nodes)})
        }
        Devices { token } => json!(api.list_devices(&token).await?),
        Reorder { token, device_ids } => json!(api.reorder_devices(&token, &device_ids).await?),
        Heartbeat { token, id, ip } => {
            api.heartbeat_with_lan(&token, &id, Some(&ip), &discovery::local_ips())
                .await?;
            json!(true)
        }
        Update {
            token,
            id,
            name,
            allow,
        } => {
            json!(
                api.patch_device(
                    &token,
                    &id,
                    &PatchDeviceRequest {
                        device_name: name,
                        allow_remote: allow,
                        ..Default::default()
                    }
                )
                .await?
            )
        }
        Delete { token, id } => {
            api.delete_device(&token, &id).await?;
            json!(true)
        }
        Create { name } => {
            let p = api
                .create_temp_pairing_with_lan(&name, false, &discovery::local_ips())
                .await?;
            pairing(ActiveTempPairing::from(&p), &p.public_nodes, &[])
        }
        Join { code, name } => {
            let p = api.join_temp_pairing(&code, &name).await?;
            pairing(
                ActiveTempPairing::from(&p),
                &p.public_nodes,
                &p.host.host_lan_ips,
            )
        }
        Status { code, token, ip } => json!(
            api.get_temp_pairing_status_with_lan(&code, &token, Some(&ip), &discovery::local_ips())
                .await?
        ),
        Destroy { code, token } => json!(api.destroy_temp_pairing(&code, &token).await?),
        PrepareLan { target, quality } => match target.prepare(&quality).await? {
            None => json!({"reachable":false}),
            Some(plan) => json!({"reachable":true, "plan":{
                "target_ip":plan.target_ip, "stream_port":plan.stream_port, "tier":plan.tier,
                "route":plan.route, "rtt_ms":plan.measured_rtt_ms
            }}),
        },
        ProbeLan(target) => {
            let port = target.port;
            match target.prepare("auto").await? {
                None => json!({"reachable":false}),
                Some(plan) => {
                    let result = probe(&plan.target_ip, port, plan.route).await?;
                    json!({"reachable":true, "target_ip":plan.target_ip, "probe":result})
                }
            }
        }
        LanRequest {
            ip,
            port,
            name,
            device_id,
        } => {
            check_peer(&ip, port)?;
            json!(request_lan_control(&ip, port, &name, device_id.as_deref())
                .await
                .map_err(ApiError::InvalidResponse)?)
        }
        LanPoll {
            ip,
            port,
            request_id,
        } => {
            check_peer(&ip, port)?;
            json!(poll_lan_control(&ip, port, &request_id)
                .await
                .map_err(ApiError::InvalidResponse)?)
        }
        LanCancel {
            ip,
            port,
            request_id,
        } => {
            check_peer(&ip, port)?;
            cancel_lan_control(&ip, port, &request_id)
                .await
                .map_err(ApiError::InvalidResponse)?;
            json!(true)
        }
        Prepare {
            port,
            secret,
            quality,
            direct,
        } => prepare(port, &secret, &quality, direct)
            .await
            .map_err(ApiError::InvalidResponse)?,
        Probe {
            port,
            secret,
            direct,
        } => {
            mesh_stream_port(port, &secret)
                .await
                .map_err(ApiError::InvalidResponse)?;
            probe(MESH_FORWARD, port, mesh_route(direct)).await?
        }
    })
}

fn run(input: &[u8]) -> Value {
    // No Tokio runtime or HTTP client is needed for a discovery tick or local decision.
    if let Ok(local) = serde_json::from_slice::<LocalRequest>(input) {
        let value = match local {
            LocalRequest::Address { id } => json!(derive_deterministic_ipv4(&id)),
            LocalRequest::UpdateEndpoint => json!({
                "base_url": freedesk_core::DEFAULT_API_BASE_URL,
                "platform": PLATFORM,
                "arch": freedesk_core::api::ARCH
            }),
            LocalRequest::LanTick { config } => discovery::tick(config),
            LocalRequest::LanStop => {
                discovery::stop();
                json!(true)
            }
            LocalRequest::LanIps => json!(discovery::local_ips()),
            LocalRequest::LanPeer { ip } => json!(discovery::is_local_peer(ip)),
            #[cfg(target_os = "macos")]
            LocalRequest::LanConsent { input } => match consent::handle(input) {
                Ok(result) => result,
                Err(message) => return json!({"error":message}),
            },
        };
        return json!({"value":value});
    }
    let Ok(request) = serde_json::from_slice::<Request>(input) else {
        return json!({"error":"请求参数无效"});
    };
    let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    else {
        return json!({"error":"网络初始化失败"});
    };
    reply(runtime.block_on(dispatch(request)))
}

fn reply(result: Result<Value, ApiError>) -> Value {
    match result {
        Ok(value) => json!({"value":value}),
        Err(ApiError::Remote {
            status,
            code,
            message,
        }) => {
            json!({"error": message, "status": status, "code": code})
        }
        Err(ApiError::DeviceLimitReached {
            max_devices,
            message,
            devices,
        }) => json!({
            "error": message, "status": 409, "code": "DEVICE_LIMIT_REACHED",
            "limit": {"max_devices": max_devices, "devices": devices}
        }),
        Err(ApiError::InvalidResponse(message)) => json!({"error":message}),
        Err(ApiError::Transport(_)) => {
            json!({"code":"NETWORK_ERROR", "error":"无法连接 SteedDesk 服务，请检查网络后重试"})
        }
    }
}

/// # Safety
/// `request` must point to a NUL-terminated string valid for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn desk_call(request: *const c_char) -> *mut c_char {
    let response = std::panic::catch_unwind(|| run(unsafe { CStr::from_ptr(request) }.to_bytes()))
        .unwrap_or_else(|_| json!({"error":"核心服务异常"}));
    CString::new(response.to_string())
        .expect("JSON escapes NUL")
        .into_raw()
}

/// # Safety
/// `reply` must be a pointer returned by desk_call and must be freed exactly once.
#[no_mangle]
pub unsafe extern "C" fn desk_free(reply: *mut c_char) {
    drop(unsafe { CString::from_raw(reply) });
}

#[cfg(test)]
mod tests;
