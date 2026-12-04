use super::{download::byte_range, *};
use network::Subnet;
use std::net::Ipv4Addr;
use downdone_core::{
    cloud::coordinator::SystemClock, lan::manager::LanIdentity,
    models::download_job::DownloadStatus, platform::SleepProtecting, stores::DownloadHistoryStore,
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

struct TestSleep;
impl SleepProtecting for TestSleep {
    fn acquire(&self) {}
    fn release(&self) {}
    fn is_active(&self) -> bool {
        false
    }
}

#[tokio::test]
async fn browser_protocol_pairs_once_and_streams_in_both_directions() {
    let workspace = tempfile::tempdir().unwrap();
    let lan = LanShareManager::new(LanIdentity::new(Uuid::new_v4(), "Test PC")).unwrap();
    let downloads = Arc::new(
        DownloadManager::new(
            DownloadHistoryStore::new(workspace.path()),
            Arc::new(TestSleep),
            Default::default(),
            Arc::new(SystemClock),
            Default::default(),
        )
        .unwrap(),
    );
    let controller = MobileTransfer::new(
        lan.clone(),
        downloads.clone(),
        workspace.path().join("scratch"),
    );
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let address = listener.local_addr().unwrap();
    let local = Subnet {
        address: "192.168.1.40".parse().unwrap(),
        mask: "255.255.255.0".parse().unwrap(),
    };
    let (bridge, pending) = Bridge::new(&controller.inner, local, address).unwrap();
    *controller.inner.bridge.lock().unwrap() = Some(bridge.clone());
    controller.inner.events.send_replace(pending.clone());
    assert_eq!(controller.start_from_tray().qr_url, pending.qr_url);
    controller.stop_pairing();
    assert_eq!(controller.snapshot().qr_url, pending.qr_url);
    let server = tokio::spawn(async move {
        // Loopback harness substitutes the validated address at the listener boundary.
        let remote: SocketAddr = "192.168.1.70:43210".parse().unwrap();
        while let Ok((socket, _)) = listener.accept().await {
            tokio::spawn(bridge.clone().serve(socket, remote));
        }
    });
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(4))
        .no_proxy()
        .build()
        .unwrap();
    let qr = pending.qr_url.unwrap();
    let origin = format!("http://{address}");
    let reply = client.get(&qr).send().await.unwrap();
    assert_eq!(reply.status(), 200);
    assert!(reply.headers()[header::CONTENT_SECURITY_POLICY]
        .to_str()
        .unwrap()
        .contains("base-uri 'none'"));
    let logo = client
        .get(format!("{origin}/mobile/logo.png"))
        .send()
        .await
        .unwrap();
    assert_eq!(logo.status(), 200);
    assert_eq!(logo.headers()[header::CONTENT_TYPE], "image/png");
    assert_eq!(logo.bytes().await.unwrap().as_ref(), LOGO);

    let phone = serde_json::json!({ "name": "iPhone · Safari" });
    assert_eq!(
        client.post(&qr).json(&phone).send().await.unwrap().status(),
        404
    );
    let pair = client
        .post(&qr)
        .header(header::ORIGIN, &origin)
        .json(&phone)
        .send()
        .await
        .unwrap();
    assert_eq!(pair.status(), 200);
    let payload: serde_json::Value = pair.json().await.unwrap();
    let session = payload["session"].as_str().unwrap();
    assert_eq!(
        controller.snapshot().peer_name.as_deref(),
        Some("iPhone · Safari")
    );
    assert_eq!(
        client
            .post(&qr)
            .header(header::ORIGIN, &origin)
            .json(&phone)
            .send()
            .await
            .unwrap()
            .status(),
        404
    );
    let endpoint = format!("{origin}/s/{session}");

    let mut socket = BufReader::new(TcpStream::connect(address).await.unwrap());
    let handshake = format!(
        "GET /s/{session}/events HTTP/1.1\r\nHost: {address}\r\nOrigin: {origin}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
    );
    socket
        .get_mut()
        .write_all(handshake.as_bytes())
        .await
        .unwrap();
    let mut status = String::new();
    timeout(Duration::from_secs(4), socket.read_line(&mut status))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(status, "HTTP/1.1 101 Switching Protocols\r\n");
    loop {
        let mut line = String::new();
        assert!(socket.read_line(&mut line).await.unwrap() > 0);
        if line == "\r\n" {
            break;
        }
    }
    assert_eq!(
        browser_update(&mut socket).await["downloads"],
        serde_json::json!([])
    );

    let sendfile = workspace.path().join("send.txt");
    std::fs::write(&sendfile, b"desktop to phone").unwrap();
    controller.send(vec![sendfile]).await.unwrap();
    let snapshot = browser_update(&mut socket).await;
    let download_id = snapshot["downloads"][0]["id"].as_str().unwrap();
    let ranged = client
        .get(format!("{endpoint}/download/{download_id}"))
        .header(header::RANGE, "bytes=0-6")
        .send()
        .await
        .unwrap();
    assert_eq!(ranged.status(), 206);
    assert_eq!(ranged.bytes().await.unwrap().as_ref(), b"desktop");

    let large_photo = workspace.path().join("photo.HEIC");
    std::fs::File::create(&large_photo)
        .unwrap()
        .set_len(archive::MAX_PREVIEW_BYTES + 1)
        .unwrap();
    controller.send(vec![large_photo]).await.unwrap();
    let snapshot = browser_update(&mut socket).await;
    let photo = &snapshot["downloads"][1];
    assert_eq!(photo["image"], true);
    assert_eq!(photo["preview"], false);
    let photo_id = photo["id"].as_str().unwrap();
    let inline = client
        .head(format!("{endpoint}/preview/{photo_id}"))
        .send()
        .await
        .unwrap();
    assert_eq!(inline.status(), 200);
    assert_eq!(inline.headers()[header::CONTENT_TYPE], "image/heic");

    let folder = workspace.path().join("folder");
    std::fs::create_dir(&folder).unwrap();
    std::fs::write(folder.join("one.txt"), b"first").unwrap();
    std::fs::write(folder.join("two.txt"), b"second").unwrap();
    controller.send(vec![folder]).await.unwrap();
    let snapshot = browser_update(&mut socket).await;
    assert_eq!(snapshot["downloads"][2]["name"], "folder.zip");
    let archive_id = snapshot["downloads"][2]["id"].as_str().unwrap();
    let archive = client
        .get(format!("{endpoint}/download/{archive_id}"))
        .send()
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap();
    let mut archive = zip::ZipArchive::new(io::Cursor::new(archive)).unwrap();
    assert_eq!(archive.len(), 2);
    let mut archived_file = String::new();
    io::Read::read_to_string(&mut archive.by_name("two.txt").unwrap(), &mut archived_file).unwrap();
    assert_eq!(archived_file, "second");

    let file = serde_json::json!({ "name": "received.txt", "size": 15 });
    let offer = client
        .post(format!("{endpoint}/offer"))
        .header(header::ORIGIN, &origin)
        .json(&file)
        .send()
        .await
        .unwrap();
    let payload: serde_json::Value = offer.json().await.unwrap();
    let id = Uuid::parse_str(payload["id"].as_str().unwrap()).unwrap();
    assert_eq!(
        browser_update(&mut socket).await["upload"]["state"],
        "waiting"
    );
    assert_eq!(lan.snapshot().incoming[0].id, id);
    let request_before_approval = client
        .put(format!("{endpoint}/upload/{id}"))
        .header(header::ORIGIN, &origin)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .body("phone to laptop")
        .send()
        .await
        .unwrap();
    assert_eq!(request_before_approval.status(), 409);
    let destination = workspace.path().join("phone-uploads");
    std::fs::create_dir(&destination).unwrap();
    std::fs::write(destination.join("received.txt"), b"existing").unwrap();
    assert!(controller.remember_upload(id, destination.clone()).unwrap());
    assert_eq!(
        browser_update(&mut socket).await["upload"]["state"],
        "accepted"
    );
    let upload = client
        .put(format!("{endpoint}/upload/{id}"))
        .header(header::ORIGIN, &origin)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .body("phone to laptop")
        .send()
        .await
        .unwrap();
    assert_eq!(upload.status(), 204);
    assert_eq!(
        std::fs::read(destination.join("received.txt")).unwrap(),
        b"existing"
    );
    let output = destination.join("received (1).txt");
    assert_eq!(std::fs::read(&output).unwrap(), b"phone to laptop");
    let received = lan.snapshot().last_received.unwrap();
    assert_eq!(received.id, id);
    assert_eq!(received.path, output);
    lan.dismiss_last_received(id);
    assert!(lan.snapshot().last_received.is_none());
    let jobs = downloads.jobs();
    assert_eq!(jobs[0].persisted.local_path, output.to_string_lossy());
    assert_eq!(jobs[0].persisted.status, DownloadStatus::Completed);
    let auto_offer = client
        .post(format!("{endpoint}/offer"))
        .header(header::ORIGIN, &origin)
        .json(&file)
        .send()
        .await
        .unwrap();
    let payload: serde_json::Value = auto_offer.json().await.unwrap();
    let auto_id = payload["id"].as_str().unwrap();
    loop {
        let snapshot = browser_update(&mut socket).await;
        if snapshot["upload"]["id"] == auto_id && snapshot["upload"]["state"] == "accepted" {
            break;
        }
    }
    assert!(lan.snapshot().incoming.is_empty());
    let upload = client
        .put(format!("{endpoint}/upload/{auto_id}"))
        .header(header::ORIGIN, &origin)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .body("phone to laptop")
        .send()
        .await
        .unwrap();
    assert_eq!(upload.status(), 204);
    let auto_received = lan.snapshot().last_received.unwrap();
    assert_eq!(auto_received.id.to_string(), auto_id);
    assert_eq!(auto_received.path, destination.join("received (2).txt"));
    lan.dismiss_last_received(auto_received.id);
    let cancellation_offer = client
        .post(format!("{endpoint}/offer"))
        .header(header::ORIGIN, &origin)
        .json(&file)
        .send()
        .await
        .unwrap();
    let payload: serde_json::Value = cancellation_offer.json().await.unwrap();
    let cancellation_id = payload["id"].as_str().unwrap();
    let cancellation = client
        .delete(format!("{endpoint}/upload/{cancellation_id}"))
        .header(header::ORIGIN, &origin)
        .send()
        .await
        .unwrap();
    assert_eq!(cancellation.status(), 204);
    timeout(Duration::from_secs(4), async {
        loop {
            let snapshot = browser_update(&mut socket).await;
            if snapshot["upload"]["id"] == cancellation_id
                && snapshot["upload"]["state"] == "declined"
            {
                break;
            }
        }
    })
    .await
    .unwrap();
    assert!(lan.snapshot().incoming.is_empty());
    assert!(lan.snapshot().last_received.is_none());

    controller.stop();
    assert!(controller.snapshot().peer_name.is_none());
    server.abort();
    lan.shutdown();
}

async fn browser_update(socket: &mut BufReader<TcpStream>) -> serde_json::Value {
    timeout(Duration::from_secs(4), async {
        assert_eq!(socket.read_u8().await.unwrap(), 0x81);
        let length = match socket.read_u8().await.unwrap() {
            126 => socket.read_u16().await.unwrap() as usize,
            length => length as usize,
        };
        let mut bytes = vec![0; length];
        socket.read_exact(&mut bytes).await.unwrap();
        serde_json::from_slice(&bytes).unwrap()
    })
    .await
    .unwrap()
}
#[test]
fn qr_key_is_random_128_bits() {
    let first = token().unwrap();
    assert_eq!(URL_SAFE_NO_PAD.decode(&first).unwrap().len(), 16);
    assert_ne!(first, token().unwrap());
}

#[test]
fn subnet_only_admits_neighbor_addresses() {
    let subnet = Subnet {
        address: "192.168.1.40".parse().unwrap(),
        mask: "255.255.255.0".parse().unwrap(),
    };
    assert!(subnet.contains("192.168.1.1".parse().unwrap()));
    assert!(!subnet.contains("192.168.2.1".parse().unwrap()));
    assert!(!subnet.contains("192.168.1.255".parse().unwrap()));
    assert!(!subnet.contains("8.8.8.8".parse().unwrap()));
}

#[test]
fn single_download_ranges() {
    assert_eq!(byte_range("bytes=2-", 10), Some((2, 8)));
    assert_eq!(byte_range("bytes=2-4", 10), Some((2, 3)));
    assert_eq!(byte_range("bytes=-3", 10), Some((7, 3)));
    assert_eq!(byte_range("bytes=10-", 10), None);
    assert_eq!(byte_range("bytes=2-4,5-9", 10), None);
    assert_eq!(byte_range("bytes=0-", 0), None);
}
