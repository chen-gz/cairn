//! Pure Zig HTTP REST API and MIME parser backed by a local Neverest pimdir store.

pub const mime = @import("mime.zig");
pub const neverest = @import("neverest.zig");
pub const server = @import("server.zig");
pub const sqlite = @import("sqlite.zig");
pub const watcher = @import("watcher.zig");

pub const Email = mime.Email;
pub const EmailHeaders = mime.EmailHeaders;
pub const Header = mime.Header;
pub const Attachment = mime.Attachment;
pub const Store = neverest.Store;
pub const StoreError = neverest.StoreError;
pub const SearchScope = neverest.SearchScope;
pub const AccountInfo = neverest.AccountInfo;
pub const MailboxInfo = neverest.MailboxInfo;
pub const EmailSummary = neverest.EmailSummary;
pub const EmailResponse = neverest.EmailResponse;
pub const ListResult = neverest.ListResult;
pub const ServerConfig = server.ServerConfig;

pub const parseEmail = mime.parseEmail;
pub const parseEmailHeaders = mime.parseEmailHeaders;

test {
    _ = mime;
    _ = neverest;
    _ = server;
    _ = sqlite;
    _ = watcher;
    _ = @import("tests.zig");
}
