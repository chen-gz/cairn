//! Cairn's native pimdir mail frontend. Neverest remains the store owner.
pub const db = @import("db.zig");
pub const mail = @import("mail.zig");
pub const mime = @import("mime.zig");
pub const rfc5322 = @import("rfc5322.zig");
pub const toml_util = @import("mail_config").toml;
pub const config = @import("config.zig");
pub const config_files = @import("mail_config").files;
pub const store = @import("store.zig");
pub const Client = store.Client;

test {
    _ = db;
    _ = mail;
    _ = mime;
    _ = rfc5322;
    _ = toml_util;
    _ = config_files;
    _ = store;
}
