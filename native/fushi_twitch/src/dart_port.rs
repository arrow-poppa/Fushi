//! `Dart_PostCObject` posting for the `DartPort` event transport (Variant B2, Milestone 1.5c).
//!
//! The wakeup that tells Dart "there is something to poll" goes through a native port
//! (`ReceivePort.sendPort.nativePort`) and `NativeApi.postCObject`, never through
//! `NativeCallable.listener`: a listener belongs to the isolate that created it, and the VM
//! aborts the whole process when native code calls it after that isolate is gone (Android
//! BUG-5413), whereas a closed port just makes the post return `false` and the message is
//! dropped.
//!
//! Only the part of `Dart_CObject` this crate needs is declared: the `type` tag and an 8-byte
//! aligned value union that is only ever written as an `int64`. The layout is pinned by the unit
//! tests below. The posted payload carries no information (it is a doorbell), and nothing but
//! this module knows how a `Dart_CObject` looks.
//!
//! This file is compiled twice: as part of the crate and, through `#[path]`, by the standalone
//! loom crate (`loom_check`), so it may only depend on `std`.

/// `Dart_PostCObject` (`dart_native_api.h`).
pub type PostCObjectFn = unsafe extern "C" fn(port: i64, message: *mut DartCObject) -> bool;

/// `Dart_CObject_kInt64`.
const KIND_INT64: i32 = 3;

/// The part of `Dart_CObject` this crate uses: `type`, then an 8-byte aligned value union.
#[repr(C)]
pub struct DartCObject {
    kind: i32,
    value: DartCObjectValue,
}

#[repr(C)]
#[allow(dead_code)]
union DartCObjectValue {
    as_int64: i64,
    as_array: DartCObjectArray,
}

/// Never constructed: it only gives [`DartCObjectValue`] the size and alignment of the C union,
/// whose largest member is the array view.
#[repr(C)]
#[derive(Clone, Copy)]
#[allow(dead_code)]
struct DartCObjectArray {
    length: isize,
    values: *mut *mut DartCObject,
}

impl DartCObject {
    /// A message that carries one `int64`.
    pub fn from_int64(value: i64) -> Self {
        Self {
            kind: KIND_INT64,
            value: DartCObjectValue { as_int64: value },
        }
    }

    /// The `int64` of a message built by [`from_int64`](Self::from_int64); `None` for any other
    /// kind of message. Lets a test double read what it was asked to post.
    pub fn int64(&self) -> Option<i64> {
        if self.kind != KIND_INT64 {
            return None;
        }
        // SAFETY: `kind` says the union currently holds an `int64`, the only member this type
        // ever writes.
        let value = unsafe { self.value.as_int64 };
        Some(value)
    }
}

/// A Dart native port plus the post entry point. Copyable and shareable: a closed port only
/// makes [`post_int`](Self::post_int) return `false`.
#[derive(Clone, Copy)]
pub struct DartPort {
    post: PostCObjectFn,
    port: i64,
}

// SAFETY: a `DartPort` is a function pointer and an integer. `Dart_PostCObject` is documented as
// callable from any thread, so moving the pair to another thread is sound.
unsafe impl Send for DartPort {}
// SAFETY: see `Send`: there is no interior state, and concurrent posts are what the VM expects.
unsafe impl Sync for DartPort {}

impl DartPort {
    /// `None` when `post` is null.
    pub fn new(post: Option<PostCObjectFn>, port: i64) -> Option<Self> {
        post.map(|post| Self { post, port })
    }

    pub fn port(&self) -> i64 {
        self.port
    }

    /// Posts one `int`. `false` means the port is closed (or the post was refused): nothing
    /// else happens and nothing is queued.
    pub fn post_int(&self, value: i64) -> bool {
        let mut message = DartCObject::from_int64(value);
        // SAFETY: `post` is `Dart_PostCObject` (or a test double with the same contract); the
        // message is a valid, exclusively borrowed `DartCObject` that lives for the whole call,
        // and the VM copies it before returning.
        unsafe { (self.post)(self.port, &mut message) }
    }
}

#[cfg(all(test, not(loom)))]
pub(crate) mod testing {
    use super::*;
    use std::sync::Mutex;

    /// Every `(port, value)` the fake accepted, in order.
    pub(crate) static POSTED: Mutex<Vec<(i64, i64)>> = Mutex::new(Vec::new());

    /// Fake `Dart_PostCObject`: a negative port is a closed port.
    pub(crate) unsafe extern "C" fn fake_post(port: i64, message: *mut DartCObject) -> bool {
        if port < 0 {
            return false;
        }
        // SAFETY: the caller passes a pointer to a live message, as `Dart_PostCObject` requires.
        let message = unsafe { &*message };
        let value = message.int64().unwrap_or(-1);
        POSTED
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((port, value));
        true
    }

    /// How many messages the fake accepted for `port`.
    pub(crate) fn posts_to(port: i64) -> usize {
        POSTED
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .filter(|&&(p, _)| p == port)
            .count()
    }
}

#[cfg(all(test, not(loom)))]
mod tests {
    use super::testing::*;
    use super::*;

    #[test]
    fn posts_an_int_and_survives_a_closed_port() {
        let open = DartPort::new(Some(fake_post), 7001).unwrap();
        assert_eq!(open.port(), 7001);
        assert!(open.post_int(42));
        assert!(
            POSTED
                .lock()
                .unwrap()
                .iter()
                .any(|&(p, v)| p == 7001 && v == 42)
        );
        let closed = DartPort::new(Some(fake_post), -7001).unwrap();
        assert!(!closed.post_int(1));
        assert!(DartPort::new(None, 1).is_none());
    }

    #[test]
    fn int64_reads_back_only_its_own_kind() {
        let message = DartCObject::from_int64(-5);
        assert_eq!(message.int64(), Some(-5));
        let other = DartCObject {
            kind: 0,
            value: DartCObjectValue { as_int64: 9 },
        };
        assert_eq!(other.int64(), None);
    }

    #[test]
    fn layout_matches_dart_native_api() {
        // `type` is a 4-byte enum followed by a union that holds 8-byte members.
        assert_eq!(
            std::mem::offset_of!(DartCObject, value),
            std::mem::align_of::<DartCObjectValue>()
        );
        #[cfg(target_pointer_width = "64")]
        assert_eq!(std::mem::offset_of!(DartCObject, value), 8);
        assert_eq!(
            std::mem::offset_of!(DartCObjectArray, values),
            std::mem::size_of::<isize>()
        );
        assert!(std::mem::size_of::<DartCObjectValue>() >= std::mem::size_of::<i64>());
    }
}
