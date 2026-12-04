use super::*;
use crate::{
    cloud::coordinator::SystemClock,
    lan::manager::LanIdentity,
    platform::{PlatformError, SleepProtecting},
    stores::DownloadHistoryStore,
};

#[derive(Default)]
struct TestSecrets(Mutex<Option<String>>);

impl SecretStore for TestSecrets {
    fn save_token(&self, token: &str, id: Uuid) -> Result<(), PlatformError> {
        assert_eq!(id, PASSWORD_ID);
        *self.0.lock().unwrap() = Some(token.into());
        Ok(())
    }

    fn read_token(&self, id: Uuid) -> Result<Option<String>, PlatformError> {
        assert_eq!(id, PASSWORD_ID);
        Ok(self.0.lock().unwrap().clone())
    }

    fn delete_token(&self, _: Uuid) -> Result<(), PlatformError> {
        unreachable!("FTP settings must not delete credentials")
    }
}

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
        configuration: Mutex::new(Configuration::new(
            FtpSettings {
                host: Ipv4Addr::LOCALHOST,
                port: address.port(),
                username: USERNAME,
                password: "test-password".into(),
                destination: destination.clone(),
            },
            &stop,
        )),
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
    let interrupted = wait_for_upload(&lan, "interrupted.jpg").await;
    lan.cancel_transfer(interrupted);
    expect(&mut control, "426").await;
    assert_eq!(std::fs::read_dir(&destination).unwrap().count(), 2);
    assert_eq!(downloads.jobs().len(), 2);
    send(&mut control, "QUIT", "221").await;
    task.await.unwrap();
}

#[test]
fn generated_and_manual_passwords_survive_receiver_recreation() {
    let secrets = Arc::new(TestSecrets::default());
    let initial = FtpReceiver::new(secrets.clone()).saved_password().unwrap();
    assert_eq!(initial.len(), 6);
    assert!(initial.bytes().all(|byte| byte.is_ascii_digit()));

    let receiver = FtpReceiver::new(secrets.clone());
    assert_eq!(receiver.saved_password().unwrap(), initial);
    receiver.set_password("721543".into()).unwrap();
    assert!(receiver.set_password("123".into()).is_err());
    assert!(receiver.set_password("abc def".into()).is_err());
    assert_eq!(
        FtpReceiver::new(secrets).saved_password().unwrap(),
        "721543"
    );
}

#[tokio::test]
async fn folder_and_password_updates_preserve_current_uploads() {
    let tmp = tempfile::tempdir().unwrap();
    let first = tmp.path().join("first");
    let second = tmp.path().join("second");
    std::fs::create_dir(&first).unwrap();
    std::fs::create_dir(&second).unwrap();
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
    let secrets = Arc::new(TestSecrets::default());
    let receiver = FtpReceiver::new(secrets.clone());
    receiver.set_password("741623".into()).unwrap();
    let server = Arc::new(Server {
        configuration: Mutex::new(Configuration::new(
            FtpSettings {
                host: Ipv4Addr::LOCALHOST,
                port: address.port(),
                username: USERNAME,
                password: receiver.saved_password().unwrap(),
                destination: first.clone(),
            },
            &stop,
        )),
        stop,
        lan: lan.clone(),
        downloads,
    });
    let sessions = server.clone();
    let task = tokio::spawn(async move {
        for _ in 0..2 {
            let (socket, _) = listener.accept().await.unwrap();
            sessions.session(socket, Ipv4Addr::LOCALHOST).await.unwrap();
        }
    });
    *receiver.running.lock().unwrap() = Some(Running { server, task });

    let mut control = BufReader::new(TcpStream::connect(address).await.unwrap());
    expect(&mut control, "220").await;
    send(&mut control, "USER downdone", "331").await;
    send(&mut control, "PASS 741623", "230").await;

    let mut data = passive(&mut control).await;
    send(&mut control, "STOR first.jpg", "150").await;
    data.write_all(b"first").await.unwrap();
    wait_for_upload(&lan, "first.jpg").await;
    assert!(receiver
        .set_destination(&tmp.path().join("missing"))
        .is_err());
    assert_eq!(receiver.snapshot().unwrap().destination, first);
    receiver.set_destination(&second).unwrap();
    data.shutdown().await.unwrap();
    expect(&mut control, "226").await;
    assert_eq!(std::fs::read(first.join("first.jpg")).unwrap(), b"first");

    let mut data = passive(&mut control).await;
    send(&mut control, "STOR second.jpg", "150").await;
    data.write_all(b"second").await.unwrap();
    wait_for_upload(&lan, "second.jpg").await;
    receiver.set_password("972813".into()).unwrap();
    data.shutdown().await.unwrap();
    expect(&mut control, "226").await;
    assert!(timeout(Duration::from_secs(4), command(&mut control))
        .await
        .unwrap()
        .is_err());
    assert_eq!(std::fs::read(second.join("second.jpg")).unwrap(), b"second");

    let mut control = BufReader::new(TcpStream::connect(address).await.unwrap());
    expect(&mut control, "220").await;
    send(&mut control, "USER downdone", "331").await;
    send(&mut control, "PASS 741623", "530").await;
    send(&mut control, "PASS 972813", "230").await;
    send(&mut control, "QUIT", "221").await;
    receiver.stop().unwrap().await.unwrap();
    assert_eq!(
        FtpReceiver::new(secrets).saved_password().unwrap(),
        "972813"
    );
}

async fn wait_for_upload(lan: &LanShareManager, name: &str) -> Uuid {
    timeout(Duration::from_secs(4), async {
        loop {
            if let Some(transfer) = lan
                .snapshot()
                .transfers
                .into_iter()
                .find(|t| t.current_file == name)
            {
                return transfer.id;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap()
}
