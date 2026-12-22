//! `Dart_PostCObject` posting, laid out exactly like `native/fushi_compute/src/dart_port.rs`.
//!
//! Variants B and B2 wake Dart through a native port (`ReceivePort.sendPort.nativePort`) and
//! `NativeApi.postCObject`, never through `NativeCallable.listener`: a listener belongs to the
//! isolate that created it and the VM aborts the whole process when native code calls it after
//! that isolate is gone (Android BUG-5413), whereas a closed port just makes the post return
//! `false` and drops the message.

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

#[repr(C)]
#[derive(Clone, Copy)]
#[allow(dead_code)]
struct DartCObjectArray {
    length: isize,
    values: *mut *mut DartCObject,
}

impl DartCObject {
    fn int64(value: i64) -> Self {
        Self {
            kind: KIND_INT64,
            value: DartCObjectValue { as_int64: value },
        }
    }
}

/// A Dart native port plus the post entry point. Copyable and shareable: a closed port only
/// makes [`post_int`](Self::post_int) return `false`.
#[derive(Clone, Copy)]
pub struct DartPort {
    post: PostCObjectFn,
    port: i64,
}

// A function pointer and an integer; `Dart_PostCObject` may be called from any thread.
unsafe impl Send for DartPort {}
unsafe impl Sync for DartPort {}

impl DartPort {
    /// `None` when `post` is null.
    pub fn new(post: Option<PostCObjectFn>, port: i64) -> Option<Self> {
        post.map(|post| Self { post, port })
    }

    pub fn port(&self) -> i64 {
        self.port
    }

    /// Posts one `int`. `false` means the port is closed; nothing else happens.
    pub fn post_int(&self, value: i64) -> bool {
        let mut message = DartCObject::int64(value);
        // SAFETY: `message` lives for the whole call and the VM copies it before returning.
        unsafe { (self.post)(self.port, &mut message) }
    }
}

#[cfg(test)]
pub(crate) mod testing {
    use super::*;
    use std::sync::Mutex;

    pub(crate) static POSTED: Mutex<Vec<(i64, i64)>> = Mutex::new(Vec::new());

    /// Fake `Dart_PostCObject`: a negative port is a closed port.
    pub(crate) unsafe extern "C" fn fake_post(port: i64, message: *mut DartCObject) -> bool {
        if port < 0 {
            return false;
        }
        // SAFETY: the tests only post messages built by `DartCObject::int64`.
        let value = unsafe { (*message).value.as_int64 };
        POSTED.lock().unwrap().push((port, value));
        true
    }
}

#[cfg(test)]
mod tests {
    use super::testing::*;
    use super::*;

    #[test]
    fn posts_an_int_and_survives_a_closed_port() {
        let open = DartPort::new(Some(fake_post), 7001).unwrap();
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
    fn layout_matches_dart_native_api() {
        assert_eq!(std::mem::offset_of!(DartCObject, value), 8);
        assert_eq!(
            std::mem::offset_of!(DartCObjectArray, values),
            std::mem::size_of::<isize>()
        );
    }
}
