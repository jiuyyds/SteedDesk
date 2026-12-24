use super::*;

fn invoke(request: Value) -> Value {
    let raw = CString::new(request.to_string()).unwrap();
    unsafe {
        let out = desk_call(raw.as_ptr());
        let value = serde_json::from_slice(CStr::from_ptr(out).to_bytes()).unwrap();
        desk_free(out);
        value
    }
}

#[test]
fn malformed_input_never_echoes_secrets() {
    let result = invoke(json!({"action":"login","password":"supersecret"}));
    assert!(result["error"].is_string());
    assert!(!result.to_string().contains("supersecret"));
}

#[test]
fn device_limit_preserves_server_slots_for_the_login_retry() {
    let device = serde_json::from_value(json!({
        "id":"old", "user_id":"u", "device_name":"Mac", "hostname":"mac", "os":"macos",
        "allow_remote":true, "prefer_virtual_display":false, "is_offline":true,
        "sort_order":7, "last_seen_at":20, "created_at":10
    }))
    .unwrap();
    let result = reply(Err(ApiError::DeviceLimitReached {
        max_devices: 1,
        message: "full".into(),
        devices: vec![device],
    }));
    assert_eq!(result["code"], "DEVICE_LIMIT_REACHED");
    assert_eq!(result["status"], 409);
    assert_eq!(result["limit"]["max_devices"], 1);
    let devices = &result["limit"]["devices"];
    assert_eq!(devices[0]["id"], "old");
    assert_eq!(devices[0]["sort_order"], 7);
    assert_eq!(devices[0]["is_offline"], true);
}

#[test]
fn account_address_and_device_id_are_stable() {
    let result = invoke(json!({"action":"address","id":"desk"}));
    assert_eq!(
        result["value"],
        freedesk_core::mesh::derive_deterministic_ipv4("desk")
    );
}

#[test]
fn device_updates_keep_renaming_and_sharing_independent() {
    let rename = json!({"action":"update","token":"t","id":"phone","name":"My iPhone"});
    let Request::Update { name, allow, .. } = serde_json::from_value(rename).unwrap() else {
        panic!("expected a device update")
    };
    assert_eq!(name.as_deref(), Some("My iPhone"));
    assert_eq!(allow, None);

    for enabled in [true, false] {
        let sharing = json!({"action":"update","token":"t","id":"phone","allow":enabled});
        let Request::Update { name, allow, .. } = serde_json::from_value(sharing).unwrap() else {
            panic!("expected a device update")
        };
        assert_eq!(name, None);
        assert_eq!(allow, Some(enabled));
    }
}

#[test]
fn bridge_uses_the_core_pairing_role_and_keeps_tokens_separate() {
    let response: freedesk_core::api::TempPairingJoinResponse = serde_json::from_value(json!({
        "ok":true, "code":"ABC234","status":"paired","controller_token":"controller",
        "expires_at":600, "host":{"host_name":"pc","host_lan_ips":["192.168.1.23","10.144.1.1"],"prefer_virtual_display":false},
        "mesh":{"network_name":"mesh","network_secret":"shared"},
        "public_nodes":[{"uri":"tcp://peer:1234","region":"cn","priority":1}]
    }))
    .unwrap();
    let result = pairing(
        ActiveTempPairing::from(&response),
        &response.public_nodes,
        &response.host.host_lan_ips,
    );
    assert_eq!(result["host_lan_ips"], json!(["192.168.1.23"]));
    assert_eq!(result["pairing_code_tag"], compute_pairing_tag("ABC234"));
    assert_eq!(result["cidr"], "10.144.252.2/16");
    assert_eq!(result["host_ip"], "10.144.252.1");
    assert_eq!(result["controller_ip"], "10.144.252.2");
    assert_eq!(result["session_token"], "controller");
    assert_eq!(result["mesh"]["network_secret"], "shared");
    assert_eq!(result["peers"][0], "tcp://peer:1234");
}

#[test]
fn lan_probes_require_a_matching_physical_interface_and_an_identity() {
    for action in ["prepare_lan", "probe_lan"] {
        let mut input = json!({"action":action,"ips":["127.0.0.1","10.144.0.1","8.8.8.8"],
            "port":48190, "secret":"secret", "device_id":"windows-pc"});
        if action == "prepare_lan" {
            input["quality"] = json!("auto");
        }
        assert_eq!(invoke(input.clone())["value"], json!({"reachable":false}));
        input["device_id"] = Value::Null;
        assert!(invoke(input)["error"].is_string());
    }
    for ip in ["127.0.0.1", "10.144.0.1", "8.8.8.8", "localhost"] {
        let result = invoke(json!({"action":"lan_request", "ip":ip,"port":48190, "name":"Mac"}));
        assert_eq!(result["error"], "目标不在本机物理局域网内");
    }
}

enum Gateway {
    Download,
    Legacy,
    Unavailable,
}

async fn mesh_gateway(gateway: Gateway) -> (u16, std::sync::mpsc::Receiver<String>) {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (sender, requests) = std::sync::mpsc::channel();
    tokio::spawn(async move {
        while let Ok((socket, _)) = listener.accept().await {
            let mut reader = BufReader::new(socket);
            let mut request = String::new();
            reader.read_line(&mut request).await.unwrap();
            let mut length = 0;
            let mut authorized = false;
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).await.unwrap() == 0 || line == "\r\n" {
                    break;
                }
                if let Some((key, value)) = line.split_once(':') {
                    if key.eq_ignore_ascii_case("content-length") {
                        length = value.trim().parse().unwrap();
                    } else if key.eq_ignore_ascii_case("x-freedesk-secret") {
                        authorized = value.trim() == "key";
                    }
                }
            }
            let path = request.split_ascii_whitespace().nth(1).unwrap();
            sender.send(path.to_owned()).unwrap();
            let (status, body) = if request.starts_with("GET /probe/ping ") {
                ("200 OK", r#"{"ok":true}"#.to_owned())
            } else if request.starts_with("GET /probe/download?")
                && matches!(gateway, Gateway::Download)
            {
                let bytes: usize = path
                    .strip_prefix("/probe/download?bytes=")
                    .unwrap()
                    .parse()
                    .unwrap();
                ("200 OK", "d".repeat(bytes))
            } else if request.starts_with("POST /probe/burst ") {
                reader.read_exact(&mut vec![0; length]).await.unwrap();
                if matches!(gateway, Gateway::Legacy) {
                    ("200 OK", r#"{"ok":true,"throughput_mbps":50.0}"#.to_owned())
                } else {
                    ("503 Unavailable", "{}".to_owned())
                }
            } else if request.starts_with("GET /host/capabilities ") && authorized {
                (
                    "200 OK",
                    r#"{"allow_remote":true,"hostname":"Mac","native_stream_online":true,"stream_port":49191,"recommended_app":"Desktop","used_virtual_display":false}"#.to_owned(),
                )
            } else {
                ("403 Forbidden", "{}".to_owned())
            };
            let response = format!(
                "HTTP/1.1 {status}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            reader
                .get_mut()
                .write_all(response.as_bytes())
                .await
                .unwrap();
        }
    });
    (port, requests)
}

#[tokio::test]
async fn mesh_prepare_uses_only_authenticated_capabilities_and_the_actual_route() {
    let (port, requests) = mesh_gateway(Gateway::Unavailable).await;
    for (direct, route, tier) in [(false, "relay", "high"), (true, "p2p", "ultra")] {
        let plan = prepare(port, "key", "auto", direct).await.unwrap();
        assert_eq!(plan["stream_port"], 49191);
        assert_eq!(plan["route"], route);
        assert!(plan["rtt_ms"].as_f64().unwrap() >= 0.0);
        assert_eq!(plan["tier"]["id"], tier);
        assert_eq!(
            requests.try_iter().collect::<Vec<_>>(),
            ["/host/capabilities"]
        );
    }
}

#[tokio::test]
async fn mesh_prepare_preserves_manual_quality_and_rejects_bad_credentials() {
    let (port, _requests) = mesh_gateway(Gateway::Unavailable).await;
    let plan = prepare(port, "key", "balanced", true).await.unwrap();
    assert_eq!(plan["route"], "p2p");
    assert_eq!(plan["tier"]["id"], "balanced");
    let error = prepare(port, "wrong", "auto", true).await.unwrap_err();
    assert!(error.contains("403"), "{error}");
}

async fn probe_mesh(port: u16, direct: bool, secret: &str) -> Value {
    let request = json!({"action":"probe", "port":port, "direct":direct, "secret":secret});
    tokio::task::spawn_blocking(move || invoke(request))
        .await
        .unwrap()
}

#[tokio::test]
async fn mesh_manual_probe_authenticates_then_samples_latency_and_downloads() {
    for (direct, route, download) in [
        (true, "p2p", "/probe/download?bytes=2097152"),
        (false, "relay", "/probe/download?bytes=524288"),
    ] {
        let (port, requests) = mesh_gateway(Gateway::Download).await;
        let result = probe_mesh(port, direct, "key").await;
        let probe = &result["value"];
        assert_eq!(probe["route"], route, "{result}");
        assert!(probe["rtt_ms"].as_f64().unwrap() >= 0.0);
        assert!(probe["throughput_mbps"].as_f64().unwrap() > 0.0);
        assert_eq!(
            requests.try_iter().collect::<Vec<_>>(),
            [
                "/host/capabilities",
                "/probe/ping",
                "/probe/ping",
                "/probe/ping",
                download
            ]
        );
    }
}

#[tokio::test]
async fn mesh_manual_probe_stops_on_bad_credentials() {
    let (port, requests) = mesh_gateway(Gateway::Download).await;
    let result = probe_mesh(port, true, "wrong").await;
    assert!(
        result["error"].as_str().unwrap().contains("403"),
        "{result}"
    );
    assert_eq!(
        requests.try_iter().collect::<Vec<_>>(),
        ["/host/capabilities"]
    );
}

#[tokio::test]
async fn mesh_manual_probe_supports_legacy_hosts_and_surfaces_measurement_failures() {
    let (port, _legacy) = mesh_gateway(Gateway::Legacy).await;
    let result = probe_mesh(port, false, "key").await;
    assert!(
        result["value"]["throughput_mbps"]
            .as_f64()
            .is_some_and(|v| v > 0.0),
        "{result}"
    );
    let (port, _failed) = mesh_gateway(Gateway::Unavailable).await;
    let result = probe_mesh(port, false, "key").await;
    assert!(
        result["error"].as_str().unwrap().contains("503"),
        "{result}"
    );
}
