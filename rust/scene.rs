//! Classify edits only after comparing the complete ordered snapshot. A change
//! outside this small set invalidates the entire patch, including earlier edits.
use serde_json::Value;
use std::slice;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq)]
pub struct Change {
    node: usize,
    property: u32,
    percent: u32,
    value: f64,
}

fn scalar(group: &str, key: &str, v: &Value) -> Option<(u32, u32, f64)> {
    let (property, percent, value) = match (group, key) {
        ("a", "time") => (0, 0, v.as_f64()?),
        ("s", "opacity") => (1, 0, v.as_str()?.parse().ok()?),
        ("s", style) => {
            let kind = match style {
                "width" => 2,
                "height" => 3,
                "left" => 4,
                "top" => 5,
                _ => return None,
            };
            let s = v.as_str()?;
            if let Some(n) = s.strip_suffix('%') {
                (kind, 1, n.parse().ok()?)
            } else {
                (kind, 0, s.strip_suffix("px")?.parse().ok()?)
            }
        }
        _ => return None,
    };
    value.is_finite().then_some((property, percent, value))
}

#[derive(Default)]
struct Patch {
    next: usize,
    count: usize,
}

impl Patch {
    fn walk(&mut self, a: &Value, b: &Value, out: &mut [Change]) -> Option<()> {
        if a.is_string() {
            return (a == b).then_some(());
        }
        let (a, b) = (a.as_object()?, b.as_object()?);
        if a.len() != b.len() {
            return None;
        }
        let node = self.next;
        self.next += 1;
        for (group, old) in a {
            let new = b.get(group)?;
            match group.as_str() {
                "c" => {
                    let (x, y) = (old.as_array()?, new.as_array()?);
                    if x.len() != y.len() {
                        return None;
                    }
                    for (left, right) in x.iter().zip(y) {
                        self.walk(left, right, out)?;
                    }
                }
                "s" | "a" if old != new => {
                    let (x, y) = (old.as_object()?, new.as_object()?);
                    if x.len() != y.len() {
                        return None;
                    }
                    for (key, prev) in x {
                        let next = y.get(key)?;
                        if next == prev {
                            continue;
                        }
                        scalar(group, key, prev)?;
                        let (property, percent, value) = scalar(group, key, next)?;
                        *out.get_mut(self.count)? = Change {
                            node,
                            property,
                            percent,
                            value,
                        };
                        self.count += 1;
                    }
                }
                _ if old != new => return None,
                _ => {}
            }
        }
        Some(())
    }
}

fn changes(before: &[u8], after: &[u8], out: &mut [Change]) -> Option<usize> {
    let mut patch = Patch::default();
    patch.walk(
        &serde_json::from_slice(before).ok()?,
        &serde_json::from_slice(after).ok()?,
        out,
    )?;
    Some(patch.count)
}

/// # Safety
/// Inputs must be readable for their supplied byte counts. The output must be
/// aligned, initialized, writable and disjoint from the inputs for 'cap' items.
#[no_mangle]
pub unsafe extern "C" fn fm_diff(
    before: *const u8,
    n: usize,
    after: *const u8,
    m: usize,
    out: *mut Change,
    cap: usize,
) -> isize {
    let (before, after, out) = unsafe {
        (
            slice::from_raw_parts(before, n),
            slice::from_raw_parts(after, m),
            slice::from_raw_parts_mut(out, cap),
        )
    };
    changes(before, after, out).map_or(-1, |n| n as isize)
}

#[cfg(test)]
mod tests {
    use super::*;
    const START: &[u8] =
        br#"{"t":"div","c":["label",{"s":{"width":"30px"}},{"a":{"time":1.2,"video":"a"}}]}"#;
    #[test]
    fn counts_elements_before_yoga_and_preserves_units() {
        let next =
            br#"{"t":"div","c":["label",{"s":{"width":"8.125%"}},{"a":{"video":"a","time":0}}]}"#;
        let mut edits = [Change::default(); 2];
        assert_eq!(changes(START, next, &mut edits), Some(2));
        assert_eq!(
            edits[0],
            Change {
                node: 1,
                property: 2,
                percent: 1,
                value: 8.125
            }
        );
        assert_eq!(
            edits[1],
            Change {
                node: 2,
                property: 0,
                percent: 0,
                value: 0.
            }
        );
        assert_eq!(changes(START, next, &mut edits[..1]), None);
        assert_eq!(changes(START, START, &mut []), Some(0));
    }
    #[test]
    fn any_unhandled_change_invalidates_the_whole_update() {
        let old = std::str::from_utf8(START).unwrap();
        for (key, other) in [
            ("label", "Label"),
            ("video", "poster"),
            ("30px", "auto"),
            ("30px", "NaNpx"),
            ("div", "span"),
            ("\"a\"}}", "\"b\"}}"),
            ("30px", "calc(2vw)"),
        ] {
            let next = old.replace("1.2", "1.5").replace(key, other);
            assert_eq!(
                changes(START, next.as_bytes(), &mut [Change::default(); 4]),
                None,
                "{other}"
            );
        }
        assert_eq!(changes(START, b"{}", &mut []), None);
        assert_eq!(changes(START, b"null", &mut []), None);
    }
}
