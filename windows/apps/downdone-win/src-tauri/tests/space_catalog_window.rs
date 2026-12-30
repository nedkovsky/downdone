// Integration test executables get the Common Controls v6 manifest in build.rs.
#![cfg(debug_assertions)]

use downdone_win_lib::spaces_commands::{emit_catalog_changed, SPACE_CATALOG_CHANGED_EVENT};
use std::sync::{Arc, Mutex};

#[test]
fn emit_catalog_changed_targets_main_window_only() {
    use tauri::{
        test::{mock_builder, mock_context, noop_assets},
        Listener, WebviewUrl, WebviewWindowBuilder,
    };

    // No windows yet: must not panic or error
    let empty_app = mock_builder()
        .build(mock_context(noop_assets()))
        .expect("mock app");
    emit_catalog_changed(&empty_app.handle(), "space-empty", 2);

    let app = mock_builder()
        .build(mock_context(noop_assets()))
        .expect("mock app");
    let main_win = WebviewWindowBuilder::new(&app, "main", WebviewUrl::default())
        .build()
        .expect("main window");
    let qr_win = WebviewWindowBuilder::new(&app, "phone-qr", WebviewUrl::default())
        .build()
        .expect("qr window");

    let main_received = Arc::new(Mutex::new(Vec::<String>::new()));
    let qr_received = Arc::new(Mutex::new(Vec::<String>::new()));

    let main_sink = Arc::clone(&main_received);
    main_win.listen(SPACE_CATALOG_CHANGED_EVENT, move |event| {
        main_sink.lock().unwrap().push(event.payload().to_string());
    });
    let qr_sink = Arc::clone(&qr_received);
    qr_win.listen(SPACE_CATALOG_CHANGED_EVENT, move |event| {
        qr_sink.lock().unwrap().push(event.payload().to_string());
    });

    emit_catalog_changed(&app.handle(), "space-target", 9_007_199_254_740_995u64);

    let main_msgs = main_received.lock().unwrap();
    let qr_msgs = qr_received.lock().unwrap();
    assert_eq!(main_msgs.len(), 1);
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&main_msgs[0]).unwrap(),
        serde_json::json!({
            "spaceId": "space-target",
            "revision": "9007199254740995"
        })
    );
    assert!(qr_msgs.is_empty());
}
