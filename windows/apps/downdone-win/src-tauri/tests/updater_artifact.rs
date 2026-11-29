use std::{fs, io::{Read, Write}, net::TcpListener, path::PathBuf, thread};
use tauri::test::{mock_builder, mock_context, noop_assets};
use tauri_plugin_updater::UpdaterExt;

// Run explicitly after the signed installer has been built. Never executes it.
#[tokio::test]
#[ignore = "requires release-assets; run in the release workflow after signing"]
async fn native_updater_accepts_signed_installer_and_rejects_tampering() {
    let directory = PathBuf::from(std::env::var_os("DOWNDONE_UPDATE_ASSET_DIR").expect("release assets directory required"));
    let installer = fs::read(directory.join("DownDone-Windows-x64-setup.exe")).unwrap();
    let signature = fs::read_to_string(directory.join("DownDone-Windows-x64-setup.exe.sig")).unwrap();
    let config: serde_json::Value = serde_json::from_str(include_str!("../tauri.conf.json")).unwrap();
    let version = config["version"].as_str().unwrap();
    let mut context = mock_context(noop_assets());
    context.config_mut().plugins.0.insert("updater".into(), config["plugins"]["updater"].clone());
    let app = mock_builder().plugin(tauri_plugin_updater::Builder::new().build()).build(context).unwrap();
    let updater = app.updater_builder().target("windows-x86_64").no_proxy().build().unwrap();
    for scenario in ["valid", "changed installer", "forged version"] {
        let mut bytes = installer.clone();
        if scenario == "changed installer" { let middle = bytes.len() / 2; bytes[middle] ^= 1; }
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0; 4096];
            stream.read(&mut request).unwrap();
            write!(stream, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", bytes.len()).unwrap();
            stream.write_all(&bytes).unwrap();
        });
        let announced = if scenario == "forged version" { "9999.0.0" } else { version };
        let metadata = serde_json::json!({"version": announced, "platforms": {"windows-x86_64": {
            "url": format!("http://{address}/installer.exe"), "signature": signature.trim()
        }}});
        let update = updater.restore_update(metadata).unwrap().expect("newer than the mock app version");
        let result = update.download(|_, _| {}, || {}).await;
        server.join().unwrap();
        match scenario {
            "valid" => assert_eq!(result.unwrap(), installer),
            _ => assert!(result.is_err(), "native updater accepted {scenario}"),
        }
    }
    // The same version and older versions must not be offered for installation.
    for version in ["0.1.0", "0.0.1"] {
        assert!(updater.restore_update(serde_json::json!({"version": version, "platforms": {"windows-x86_64": {"url": "https://example.invalid/unused.exe", "signature": signature.trim()}}})).unwrap().is_none());
    }
}
