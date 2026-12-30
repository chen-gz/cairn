//! Compatibility exports of the native Himalaya library.
const native = @import("himalaya").toml_util;

pub const accountConfigValue = native.accountConfigValue;
pub const parseFromFromToml = native.parseFromFromToml;
