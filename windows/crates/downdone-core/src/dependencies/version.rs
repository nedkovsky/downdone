use std::cmp::Ordering;
pub fn first_semantic_version(line: &str) -> Option<String> {
    let b = line.as_bytes();
    for start in 0..b.len() {
        if !b[start].is_ascii_digit() || (start > 0 && b[start - 1].is_ascii_digit()) {
            continue;
        }
        let mut i = start;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        if i >= b.len() || b[i] != b'.' || i + 1 >= b.len() || !b[i + 1].is_ascii_digit() {
            continue;
        }
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
        }
        if i + 1 < b.len() && b[i] == b'.' && b[i + 1].is_ascii_digit() {
            i += 1;
            while i < b.len() && b[i].is_ascii_digit() {
                i += 1;
            }
        }
        return Some(line[start..i].to_owned());
    }
    None
}
pub fn compare_versions(a: &str, b: &str) -> Ordering {
    fn normalize(s: Option<&str>) -> &str {
        let s = s.unwrap_or("0");
        if s.bytes().all(|c| c.is_ascii_digit()) {
            let s = s.trim_start_matches('0');
            if s.is_empty() {
                "0"
            } else {
                s
            }
        } else {
            "0"
        }
    }
    let mut a = a.split('.');
    let mut b = b.split('.');
    loop {
        match (a.next(), b.next()) {
            (None, None) => return Ordering::Equal,
            (x, y) => {
                let x = normalize(x);
                let y = normalize(y);
                let order = x.len().cmp(&y.len()).then_with(|| x.cmp(y));
                if order != Ordering::Equal {
                    return order;
                }
            }
        }
    }
}
