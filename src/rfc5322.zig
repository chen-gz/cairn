//! Compatibility exports of the native Himalaya library.
const native = @import("himalaya").rfc5322;

pub const SendEmailRequest = native.SendEmailRequest;
pub const sanitizeHeaderValue = native.sanitizeHeaderValue;
pub const buildRfc5322 = native.buildRfc5322;
pub const buildRfc5322Draft = native.buildRfc5322Draft;
