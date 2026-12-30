//! Compatibility exports of the native Himalaya library.
const native = @import("himalaya").config_files;

pub const max_config_bytes = native.max_config_bytes;
pub const Files = native.Files;
pub const locate = native.locate;
pub const migrateNative = native.migrateNative;
pub const migrateOwner = native.migrateOwner;
