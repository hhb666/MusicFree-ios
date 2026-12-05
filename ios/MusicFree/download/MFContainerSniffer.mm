#import "MFContainerSniffer.h"

#include <fcntl.h>
#include <unistd.h>
#include <cerrno>
#include <cstring>
#include <string_view>

namespace {

using std::string_view;

bool matches(string_view bytes, size_t offset, string_view prefix) {
    return offset <= bytes.size() && bytes.substr(offset).starts_with(prefix);
}

NSString *detect(string_view bytes) {
    if (bytes.size() < 4) return nil;
    if (matches(bytes, 0, "fLaC")) return @"flac";
    if (matches(bytes, 0, "OggS")) return bytes.find("OpusHead") != string_view::npos ? @"opus" : @"ogg";
    if (matches(bytes, 0, "RIFF") && matches(bytes, 8, "WAVE")) return @"wav";
    if (matches(bytes, 4, "ftyp")) return @"m4a";
    if (matches(bytes, 0, "MAC ")) return @"ape";
    if (matches(bytes, 0, "\x30\x26\xB2\x75\x8E\x66\xCF\x11")) return @"wma";

    unsigned b1 = static_cast<uint8_t>(bytes[1]);
    if (static_cast<uint8_t>(bytes[0]) == 0xff && (b1 & 0xe0) == 0xe0) {
        if ((b1 & 0xf6) == 0xf0) return @"aac";
        if ((b1 & 0x06) == 0x02 && (b1 & 0x18) != 0x08) return @"mp3";
    }
    return nil;
}

bool asciiSpace(unsigned char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; }

bool looksLikeText(string_view bytes) {
    if (matches(bytes, 0, "\xEF\xBB\xBF")) bytes.remove_prefix(3);
    for (unsigned char c : bytes) {
        if (asciiSpace(c)) continue;
        if (c == '{' || c == '[' || c == '<') return true;
        break;
    }
    for (unsigned char c : bytes) {
        if (!asciiSpace(c) && (c < 0x20 || c > 0x7e)) return false;
    }
    return true;
}

off_t id3Size(string_view bytes) {
    if (bytes.size() < 10 || static_cast<uint8_t>(bytes[3]) == 0xff) return -1;
    off_t size = 0;
    for (size_t i = 6; i <= 9; ++i) {
        unsigned byte = static_cast<uint8_t>(bytes[i]);
        if (byte & 0x80) return -1;
        size = (size << 7) | byte;
    }
    return 10 + size + ((bytes[5] & 0x10) ? 10 : 0);
}

template <size_t N>
string_view readAt(int fd, off_t offset, char (&buffer)[N]) {
    size_t count = 0;
    while (count < N) {
        ssize_t read = pread(fd, buffer + count, N - count, offset + count);
        if (read < 0 && errno == EINTR) continue;
        if (read < 0) return {};
        if (read == 0) break;
        count += static_cast<size_t>(read);
    }
    return {buffer, count};
}

} // namespace

NSString *MFSniffAudioContainer(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return nil;
    char buffer[64];
    auto bytes = readAt(fd, 0, buffer);
    if (matches(bytes, 0, "ID3")) {
        off_t offset = id3Size(bytes);
        NSString *ext = offset < 0 ? nil : detect(readAt(fd, offset, buffer));
        close(fd);
        return ext ?: @"mp3";
    }
    close(fd);
    if (bytes.empty()) return nil;
    return detect(bytes) ?: (looksLikeText(bytes) ? @"" : nil);
}

NSString *MFDownloadExtension(NSString *contentType, NSString *url) {
    NSDictionary *extensions = @{
        @"audio/mpeg": @"mp3", @"audio/mp3": @"mp3", @"audio/aac": @"aac",
        @"audio/mp4": @"m4a", @"audio/x-m4a": @"m4a", @"audio/flac": @"flac", @"audio/x-flac": @"flac",
        @"audio/ogg": @"ogg", @"application/ogg": @"ogg", @"audio/wav": @"wav", @"audio/x-wav": @"wav",
    };
    NSString *mime = [[contentType componentsSeparatedByString:@";"].firstObject
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    NSString *known = mime ? extensions[mime] : nil;
    if (known) return known;
    NSString *base = [url componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]].firstObject;
    NSRange dot = [base rangeOfString:@"." options:NSBackwardsSearch];
    NSString *suffix = dot.location != NSNotFound ? [base substringFromIndex:NSMaxRange(dot)].lowercaseString : @"";
    return suffix.length >= 1 && suffix.length <= 4 &&
        [suffix rangeOfCharacterFromSet:NSCharacterSet.alphanumericCharacterSet.invertedSet].location == NSNotFound
        ? suffix : @"mp3";
}
