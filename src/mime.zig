//! Compatibility exports of the native Himalaya library.
const native = @import("himalaya").mime;

pub const Header = native.Header;
pub const Attachment = native.Attachment;
pub const EmailHeaders = native.EmailHeaders;
pub const Email = native.Email;
pub const ParseError = native.ParseError;
pub const splitHeaderAndBody = native.splitHeaderAndBody;
pub const parseHeaders = native.parseHeaders;
pub const findHeader = native.findHeader;
pub const parseEmailHeaders = native.parseEmailHeaders;
pub const parseEmail = native.parseEmail;
pub const extractMediaType = native.extractMediaType;
pub const extractParam = native.extractParam;
pub const decodeBody = native.decodeBody;
pub const decodeBase64 = native.decodeBase64;
pub const decodeQuotedPrintable = native.decodeQuotedPrintable;
pub const decodeEncodedWords = native.decodeEncodedWords;
pub const convertToUtf8 = native.convertToUtf8;
pub const sanitizeUtf8 = native.sanitizeUtf8;
