// Types used in document handlers
const std = @import("std");

pub const EncodedImage = struct { base64: []const u8, width: u16, height: u16 };

pub const ScrollDirection = enum { Up, Down, Left, Right };

pub const DocumentError = error{
    FailedToCreateContext,
    FailedToOpenDocument,
    FailedToRenderPage,
    InvalidPageNumber,
    UnsupportedFileFormat,
};

pub const FileFormat = enum {
    pdf,
    epub,

    pub fn fromPath(path: []const u8) DocumentError!FileFormat {
        if (std.ascii.endsWithIgnoreCase(path, ".pdf")) return .pdf;
        if (std.ascii.endsWithIgnoreCase(path, ".epub")) return .epub;
        return DocumentError.UnsupportedFileFormat;
    }

    /// MuPDF picks its handler by extension.
    pub fn extension(self: FileFormat) []const u8 {
        return switch (self) {
            .pdf => ".pdf",
            .epub => ".epub",
        };
    }
};
