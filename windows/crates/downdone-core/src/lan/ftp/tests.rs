use super::*;
use crate::{
    cloud::coordinator::SystemClock, lan::manager::LanIdentity, platform::SleepProtecting,
    stores::DownloadHistoryStore,
};

struct TestSleep;

impl SleepProtecting for TestSleep {
    fn acquire(&self) {}
    fn release(&self) {}
    fn is_active(&self) -> bool {
        false
    }
}

async fn expect(control: &mut BufReader<TcpStream>, code: &str) -> String {
    let response = timeout(Duration::from_secs(4), command(control))
        .await
        .unwrap()
        .unwrap();
    assert!(
        response.starts_with(code),
        "Expected {code}, received {response}"
    );
    response
}

async fn send(control: &mut BufReader<TcpStream>, line: &str, code: &str) -> String {
    reply(control, line).await.unwrap();
    expect(control, code).await
}

async fn passive(control: &mut BufReader<TcpStream>) -> TcpStream {
    let reply = send(control, "EPSV", "229").await;
    let (_, endpoint) = reply.split_once("(|||").unwrap();
    let port: u16 = endpoint.split('|').next().unwrap().parse().unwrap();
    TcpStream::connect((Ipv4Addr::LOCALHOST, port))
        .await
        .unwrap()
}

#[tokio::test]
async fn receiver_authenticates_uploads_and_preserves_completed_files() {
    let tmp = tempfile::tempdir().unwrap();
    let destination = tmp.path().join("photos");
    std::fs::create_dir(&destination).unwrap();
    let lan = LanShareManager::new(LanIdentity::new(Uuid::new_v4(), "Test receiver")).unwrap();
    let downloads = Arc::new(
        DownloadManager::new(
            DownloadHistoryStore::new(tmp.path()),
            Arc::new(TestSleep),
            Default::default(),
            Arc::new(SystemClock),
            Default::default(),
        )
        .unwrap(),
    );
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let address = listener.local_addr().unwrap();
    let stop = CancellationToken::new();
    let server = Arc::new(Server {
        lan: lan.clone(),
        downloads: downloads.clone(),
        settings: FtpSettings {
            host: Ipv4Addr::LOCALHOST,
            port: address.port(),
            username: USERNAME,
            password: "test-password".into(),
            destination: destination.clone(),
        },
        stop: stop.clone(),
    });
    let task = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        server.session(socket, Ipv4Addr::LOCALHOST).await.unwrap();
    });
    let mut control = BufReader::new(TcpStream::connect(address).await.unwrap());
    expect(&mut control, "220").await;
    send(&mut control, "PASV", "530").await;
    send(&mut control, "USER downdone", "331").await;
    send(&mut control, "PASS incorrect", "530").await;
    send(&mut control, "PASS test-password", "230").await;
    send(&mut control, "CWD /", "250").await;
    send(&mut control, "TYPE I", "200").await;
    send(&mut control, "STOR ../outside.jpg", "553").await;
    send(&mut control, "RETR sample.jpg", "502").await;
    send(&mut control, "PORT 127,0,0,2,10,1", "501").await;
    send(&mut control, "PORT 127,0,0,1,0,21", "501").await;

    let mut data = passive(&mut control).await;
    send(&mut control, "STOR /sample.jpg", "150").await;
    data.write_all(b"passive image").await.unwrap();
    data.shutdown().await.unwrap();
    expect(&mut control, "226").await;

    let active = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
    let port = active.local_addr().unwrap().port();
    send(&mut control, &format!("EPRT |1|127.0.0.1|{port}|"), "200").await;
    send(&mut control, "STOR sample.jpg", "150").await;
    let (mut data, _) = active.accept().await.unwrap();
    data.write_all(b"active image").await.unwrap();
    data.shutdown().await.unwrap();
    expect(&mut control, "226").await;

    assert_eq!(
        std::fs::read(destination.join("sample.jpg")).unwrap(),
        b"passive image"
    );
    assert_eq!(
        std::fs::read(destination.join("sample (1).jpg")).unwrap(),
        b"active image"
    );
    assert_eq!(
        downloads
            .jobs()
            .iter()
            .filter(|job| job.persisted.status == DownloadStatus::Completed)
            .count(),
        2
    );

    let mut data = passive(&mut control).await;
    send(&mut control, "STOR interrupted.jpg", "150").await;
    data.write_all(b"incomplete").await.unwrap();
    let interrupted = timeout(Duration::from_secs(4), async {
        loop {
            if let Some(transfer) = lan
                .snapshot()
                .transfers
                .into_iter()
                .find(|t| t.current_file == "interrupted.jpg")
            {
                break transfer.id;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    lan.cancel_transfer(interrupted);
    expect(&mut control, "426").await;
    assert_eq!(std::fs::read_dir(&destination).unwrap().count(), 2);
    assert_eq!(downloads.jobs().len(), 2);
    send(&mut control, "QUIT", "221").await;
    task.await.unwrap();
}
