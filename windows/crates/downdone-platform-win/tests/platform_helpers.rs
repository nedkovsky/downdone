use downdone_platform_win::{
    associations::{
        get_torrent_association_status, parse_reg_query_value, register_torrent_and_protocol,
        TorrentAssociationStatus, TORRENT_PROG_ID,
    },
    paths::resolve_data_dir,
    util::{
        credential_target_name, known_windows_candidate_paths,
        known_windows_candidate_paths_with_path, to_wide_null, zeroize_bytes,
    },
};
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
};
use uuid::Uuid;

#[test]
fn wide_strings_include_terminator() {
    for value in ["Hello", "Привет"] {
        let result = to_wide_null(value);
        assert_eq!(result.last(), Some(&0));
        assert_eq!(
            &result[..result.len() - 1],
            value.encode_utf16().collect::<Vec<_>>()
        );
    }
}
#[test]
fn credential_name_is_stable() {
    let id = Uuid::parse_str("A1B2C3D4-1234-5678-ABCD-123456789ABC").unwrap();
    assert_eq!(
        credential_target_name(id),
        "DownDone:oauth:a1b2c3d4-1234-5678-abcd-123456789abc"
    );
}
#[test]
fn clears_secret() {
    let mut bytes = [1, 2, 3, 255];
    zeroize_bytes(&mut bytes);
    assert_eq!(bytes, [0; 4]);
}
#[test]
fn known_tools_have_deduplicated_candidates() {
    let root = Path::new("root");
    for tool in ["rclone", "aria2c", "yt-dlp", "ffmpeg", "ffprobe", "qjs"] {
        let paths = known_windows_candidate_paths(
            tool,
            Some(root),
            Some(root),
            Some(root),
            Some(root),
            Some(root),
        );
        assert_eq!(
            paths,
            known_windows_candidate_paths(
                &format!("{}.EXE", tool.to_uppercase()),
                Some(root),
                Some(root),
                Some(root),
                Some(root),
                Some(root)
            )
        );
        assert_eq!(paths.len(), paths.iter().collect::<HashSet<_>>().len());
        assert!(paths.contains(
            &root
                .join("Microsoft")
                .join("WinGet")
                .join("Links")
                .join(format!("{tool}.exe"))
        ));
        assert!(paths.contains(
            &root
                .join("DownDone")
                .join("helpers")
                .join(format!("{tool}.exe"))
        ));
        assert!(paths.contains(&root.join("scoop").join("shims").join(format!("{tool}.exe"))));
        assert!(paths.contains(
            &root
                .join("chocolatey")
                .join("bin")
                .join(format!("{tool}.exe"))
        ));
    }
    assert!(known_windows_candidate_paths(
        "unknown.exe",
        Some(root),
        Some(root),
        Some(root),
        Some(root),
        Some(root)
    )
    .is_empty());
}
#[test]
fn data_directory_prefers_known_folder() {
    assert_eq!(
        resolve_data_dir(Some(PathBuf::from("known")), Some(PathBuf::from("env"))).unwrap(),
        PathBuf::from("known").join("DownDone")
    );
    assert_eq!(
        resolve_data_dir(None, Some(PathBuf::from("env"))).unwrap(),
        PathBuf::from("env").join("DownDone")
    );
    assert!(resolve_data_dir(None, None).is_err());
}

#[test]
fn path_candidates_are_included_and_deduplicated() {
    let root = Path::new("root");
    let winget = root.join("Microsoft/WinGet/Links");
    let custom = root.join("custom");
    let path_env = std::env::join_paths([&custom, &winget, &custom]).unwrap();
    let paths = known_windows_candidate_paths_with_path(
        "yt-dlp",
        Some(root),
        Some(root),
        Some(root),
        Some(root),
        Some(root),
        Some(&path_env),
    );
    assert!(paths.contains(&custom.join("yt-dlp.exe")));
    assert!(paths.contains(&winget.join("yt-dlp.exe")));
    assert!(paths.contains(&root.join("scoop/shims/yt-dlp.exe")));
    assert!(paths.contains(&root.join("chocolatey/bin/yt-dlp.exe")));
    assert_eq!(paths.len(), paths.iter().collect::<HashSet<_>>().len());
}

#[cfg(windows)]
#[test]
fn windows_path_separators_and_case_are_deduplicated() {
    let path_env = std::env::join_paths([
        Path::new(r"C:\tools"),
        Path::new("C:/tools"),
        Path::new(r"c:\TOOLS"),
    ])
    .unwrap();
    let paths = known_windows_candidate_paths_with_path(
        "yt-dlp", None, None, None, None, None, Some(&path_env),
    );
    assert_eq!(paths, vec![Path::new(r"C:\tools").join("yt-dlp.exe")]);
}

#[test]
fn reg_query_parser_extracts_named_default_and_quoted_values() {
    let user_choice_out = "\r\nHKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FileExts\\.torrent\\UserChoice\r\n    Hash    REG_SZ    AbCdEf12345=\r\n    ProgId    REG_SZ    DownDone.Torrent\r\n\r\n";
    assert_eq!(
        parse_reg_query_value(user_choice_out, "ProgId").as_deref(),
        Some(TORRENT_PROG_ID)
    );
    assert_eq!(
        parse_reg_query_value(user_choice_out, "progid").as_deref(),
        Some(TORRENT_PROG_ID)
    );
    assert_eq!(
        parse_reg_query_value(user_choice_out, "Hash").as_deref(),
        Some("AbCdEf12345=")
    );
    assert_eq!(parse_reg_query_value(user_choice_out, "Missing"), None);

    let default_cmd_out = r#"
HKEY_CURRENT_USER\Software\Classes\DownDone.Torrent\shell\open\command
    (Default)    REG_SZ    "C:\Program Files\DownDone\DownDone.exe" "%1"
"#;
    assert_eq!(
        parse_reg_query_value(default_cmd_out, "(Default)").as_deref(),
        Some(r#""C:\Program Files\DownDone\DownDone.exe" "%1""#)
    );
    assert_eq!(
        parse_reg_query_value(default_cmd_out, "").as_deref(),
        Some(r#""C:\Program Files\DownDone\DownDone.exe" "%1""#)
    );

    // Value name with spaces and REG_EXPAND_SZ
    let multi_word_out = r#"
HKEY_CURRENT_USER\Software\DownDone\Capabilities
    Application Name    REG_EXPAND_SZ    DownDone Manager
    Empty Val    REG_SZ    
"#;
    assert_eq!(
        parse_reg_query_value(multi_word_out, "Application Name").as_deref(),
        Some("DownDone Manager")
    );
    assert_eq!(parse_reg_query_value(multi_word_out, "Empty Val"), None);

    // Error / empty output returns None
    assert_eq!(
        parse_reg_query_value(
            "ERROR: The system was unable to find the specified registry key or value.",
            "ProgId"
        ),
        None
    );
    assert_eq!(parse_reg_query_value("", "ProgId"), None);
}

#[cfg(not(windows))]
#[test]
fn non_windows_association_helpers_return_clean_fallback() {
    let expected = TorrentAssociationStatus {
        is_default: false,
        current_prog_id: None,
        registered: false,
    };
    assert_eq!(get_torrent_association_status(), expected);
    assert_eq!(
        register_torrent_and_protocol(Path::new("/usr/local/bin/downdone")).unwrap(),
        expected
    );
}
