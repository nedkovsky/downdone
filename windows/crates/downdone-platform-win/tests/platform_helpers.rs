use downdone_platform_win::{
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
