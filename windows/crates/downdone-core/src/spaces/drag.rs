//! Transient drag leases for a single host session. Bindings, permissions, object
//! snapshots and monotonic milliseconds must come from the host.
const LEASE_MS: u64 = 2_000;
const MAX_ACTIVE: usize = 32;
const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DragTarget {
    Card { id: String, parent: Option<String> },
    Zone { id: String },
}

impl DragTarget {
    fn valid(&self) -> bool {
        match self {
            Self::Zone { id } => !id.is_empty(),
            Self::Card { id, parent } => {
                !id.is_empty() && parent.as_ref().is_none_or(|p| !p.is_empty())
            }
        }
    }

    fn conflicts(&self, other: &Self) -> bool {
        use DragTarget::*;
        match (self, other) {
            (Zone { id: a }, Zone { id: b }) | (Card { id: a, .. }, Card { id: b, .. }) => a == b,
            (Zone { id }, Card { parent, .. }) | (Card { parent, .. }, Zone { id }) => {
                parent.as_ref() == Some(id)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DragObject {
    pub target: DragTarget,
    pub version: String,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DragPoint {
    pub x: f64,
    pub y: f64,
}

impl DragPoint {
    fn valid(self) -> bool {
        self.x.abs() <= 1e7 && self.y.abs() <= 1e7
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct DragLease {
    pub binding: String,
    pub token: u64,
    pub object: DragObject,
    pub deadline_ms: u64,
    pub seq: u64,
    pub preview: Option<DragPoint>,
}

#[derive(Debug, PartialEq)]
pub enum DragFinish {
    Ignored,
    Rollback(DragLease),
    Commit(DragLease, DragPoint),
}

#[derive(Default)]
pub struct DragLeases {
    active: Vec<DragLease>,
    last_token: u64,
}

impl DragLeases {
    pub fn next_deadline(&self) -> Option<u64> {
        self.active.iter().map(|l| l.deadline_ms).min()
    }

    pub fn expire(&mut self, now: u64) -> Vec<DragLease> {
        self.active
            .extract_if(.., |l| l.deadline_ms <= now)
            .collect()
    }

    /// Drain expired leases into the caller's rollback events even on refusal.
    pub fn begin(
        &mut self,
        binding: &str,
        writer: bool,
        object: DragObject,
        now: u64,
        expired: &mut Vec<DragLease>,
    ) -> Option<&DragLease> {
        expired.extend(self.expire(now));
        if !writer
            || binding.is_empty()
            || object.version.is_empty()
            || !object.target.valid()
            || self.active.len() >= MAX_ACTIVE
            || self.last_token >= MAX_SAFE_INTEGER
            || self
                .active
                .iter()
                .any(|l| l.binding == binding || l.object.target.conflicts(&object.target))
        {
            return None;
        }
        let deadline_ms = now.checked_add(LEASE_MS)?;
        self.last_token += 1;
        self.active.push(DragLease {
            binding: binding.to_owned(),
            token: self.last_token,
            object,
            deadline_ms,
            seq: 0,
            preview: None,
        });
        self.active.last()
    }

    pub fn update(
        &mut self,
        binding: &str,
        token: u64,
        seq: u64,
        point: DragPoint,
        now: u64,
    ) -> Option<&DragLease> {
        let lease = self
            .active
            .iter_mut()
            .find(|l| l.binding == binding && l.token == token)?;
        if now >= lease.deadline_ms || seq <= lease.seq || seq > MAX_SAFE_INTEGER || !point.valid()
        {
            return None;
        }
        lease.deadline_ms = now.checked_add(LEASE_MS)?;
        lease.seq = seq;
        lease.preview = Some(point);
        Some(lease)
    }

    /// Consume once. A commit intent still needs the normal authorization and
    /// version checks on the durable write. A missing current object rolls back.
    pub fn finish(
        &mut self,
        binding: &str,
        token: u64,
        current: Option<&DragObject>,
        point: DragPoint,
        now: u64,
    ) -> DragFinish {
        let Some(index) = self
            .active
            .iter()
            .position(|l| l.binding == binding && l.token == token)
        else {
            return DragFinish::Ignored;
        };
        let lease = self.active.remove(index);
        if now >= lease.deadline_ms || current != Some(&lease.object) || !point.valid() {
            return DragFinish::Rollback(lease);
        }
        DragFinish::Commit(lease, point)
    }

    /// The host cancels a binding on disconnect, replacement or loss of write permission.
    pub fn cancel(&mut self, binding: &str) -> Option<DragLease> {
        let index = self.active.iter().position(|l| l.binding == binding)?;
        Some(self.active.remove(index))
    }

    pub fn clear(&mut self) -> Vec<DragLease> {
        std::mem::take(&mut self.active)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const POINT: DragPoint = DragPoint { x: -1e7, y: 1e7 };

    fn card(id: &str, parent: Option<&str>) -> DragObject {
        DragObject {
            target: DragTarget::Card {
                id: id.into(),
                parent: parent.map(String::from),
            },
            version: "v1".into(),
        }
    }

    fn start(state: &mut DragLeases, binding: &str, object: DragObject) -> Option<u64> {
        state
            .begin(binding, true, object, 0, &mut vec![])
            .map(|l| l.token)
    }

    #[test]
    fn zone_excludes_children_in_both_orders_but_siblings_are_independent() {
        let mut state = DragLeases::default();
        let zone = DragObject {
            target: DragTarget::Zone { id: "z".into() },
            version: "v1".into(),
        };
        let a = card("a", Some("z"));
        assert!(state
            .begin("viewer", false, a.clone(), 0, &mut vec![])
            .is_none());
        assert!(start(&mut state, "A", card("", None)).is_none());
        assert!(start(&mut state, "A", a.clone()).is_some());
        assert!(start(&mut state, "A", card("b", None)).is_none());
        assert!(start(&mut state, "B", card("a", None)).is_none());
        assert!(start(&mut state, "B", card("b", Some("z"))).is_some());
        assert!(start(&mut state, "C", zone.clone()).is_none());
        assert_eq!(state.clear().len(), 2);
        assert!(start(&mut state, "C", zone).is_some());
        assert!(start(&mut state, "A", a).is_none());
        assert!(start(&mut state, "B", card("z", None)).is_some());
    }

    #[test]
    fn only_fresh_valid_preview_renews_before_deadline() {
        let mut state = DragLeases::default();
        let token = start(&mut state, "A", card("a", None)).unwrap();
        let lease = state.update("A", token, 3, POINT, 1999).unwrap().clone();
        assert_eq!(lease.preview, Some(POINT));
        assert_eq!(lease.deadline_ms, 3999);
        for seq in [0, 2, 3, MAX_SAFE_INTEGER + 1] {
            assert!(state.update("A", token, seq, POINT, 3000).is_none());
        }
        for y in [f64::INFINITY, f64::NAN, -10000001.0] {
            assert!(state
                .update("A", token, 4, DragPoint { y, ..POINT }, 3000)
                .is_none());
        }
        assert!(state.update("B", token, 4, POINT, 3000).is_none());
        assert!(state.update("A", token + 1, 4, POINT, 3000).is_none());
        assert_eq!(state.next_deadline(), Some(3999));
        assert!(state.update("A", token, 4, POINT, 3999).is_none());
        assert_eq!(state.expire(3999), vec![lease]);
        assert_eq!(state.next_deadline(), None);
    }

    #[test]
    fn late_finish_cannot_release_successor_or_replay_commit() {
        let mut state = DragLeases::default();
        let a = card("a", None);
        let old = start(&mut state, "A", a.clone()).unwrap();
        let mut expired = vec![];
        let token = state
            .begin("B", true, a.clone(), 2000, &mut expired)
            .unwrap()
            .token;
        assert_eq!(expired[0].token, old);
        for (who, key) in [("A", old), ("B", old), ("A", token)] {
            assert_eq!(
                state.finish(who, key, Some(&a), POINT, 2001),
                DragFinish::Ignored
            );
        }
        let lease = state
            .update("B", token, MAX_SAFE_INTEGER, POINT, 2002)
            .unwrap()
            .clone();
        let end = DragPoint { x: 1.0, y: 2.0 };
        assert_eq!(
            state.finish("B", token, Some(&a), end, 2003),
            DragFinish::Commit(lease, end)
        );
        assert_eq!(
            state.finish("B", token, Some(&a), end, 2003),
            DragFinish::Ignored
        );
    }

    #[test]
    fn stale_object_or_expired_finish_consumes_the_lease() {
        let mut state = DragLeases::default();
        let a = card("a", None);
        let mut changed = a.clone();
        changed.version = "v2".into();
        for (current, now) in [
            (Some(changed), 1),
            (Some(card("a", Some("z"))), 1),
            (None, 1),
            (Some(a.clone()), 2000),
        ] {
            let token = start(&mut state, "A", a.clone()).unwrap();
            assert!(matches!(
                state.finish("A", token, current.as_ref(), POINT, now),
                DragFinish::Rollback(_)
            ));
            assert!(state.cancel("A").is_none());
        }
    }

    #[test]
    fn bounded_without_token_reuse_or_deadline_overflow() {
        let mut state = DragLeases::default();
        for n in 0..32 {
            let id = n.to_string();
            assert!(start(&mut state, &id, card(&id, None)).is_some());
        }
        assert!(start(&mut state, "A", card("a", None)).is_none());
        assert_eq!(state.cancel("0").unwrap().token, 1);
        assert_eq!(state.clear().len(), 31);
        assert_eq!(start(&mut state, "0", card("0", None)), Some(33));
        state.clear();
        state.last_token = MAX_SAFE_INTEGER - 1;
        assert!(state
            .begin("A", true, card("a", None), u64::MAX, &mut vec![])
            .is_none());
        assert_eq!(
            start(&mut state, "A", card("a", None)),
            Some(MAX_SAFE_INTEGER)
        );
        state.clear();
        assert!(start(&mut state, "A", card("a", None)).is_none());
    }
}
