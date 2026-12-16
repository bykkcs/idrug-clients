//! cryoglyph 0.1.0 requires lru ^0.16. Its only import is LruCache.
//! Forward it to the fixed upstream implementation (RUSTSEC-2026-0253).
#![forbid(unsafe_code)]
pub use lru_patched::LruCache;
