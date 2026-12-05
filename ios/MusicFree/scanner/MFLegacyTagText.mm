#import "MFLegacyTagText.h"

#import <CoreFoundation/CoreFoundation.h>
#include <cstdint>

namespace {

/// 每个非 ASCII 字节必须成对且 ≥ 0xA1，至少连续两对；ASCII 打断连续段
bool hasLegacyShape(const uint8_t *bytes, NSUInteger length) {
    NSUInteger run = 0;
    bool hasRun = false;
    for (NSUInteger i = 0; i < length;) {
        if (bytes[i] < 0x80) {
            run = 0;
            ++i;
        } else {
            if (i + 1 >= length || bytes[i] < 0xa1 || bytes[i + 1] < 0xa1) return false;
            hasRun |= ++run >= 2;
            i += 2;
        }
    }
    return hasRun;
}

NSString *decodeMislabeledUTF8(NSData *bytes) {
    const auto *raw = static_cast<const uint8_t *>(bytes.bytes);
    const bool hasBOM = bytes.length >= 3 && raw[0] == 0xef && raw[1] == 0xbb && raw[2] == 0xbf;
    NSData *input = bytes;
    if (hasBOM) {
        /// 加前缀避免 Foundation 吞掉起始 BOM，使结果与 Java 解码一致
        NSMutableData *prefixed = [NSMutableData dataWithBytes:" " length:1];
        [prefixed appendData:bytes];
        input = prefixed;
    }
    NSString *decoded = [[NSString alloc] initWithData:input encoding:NSUTF8StringEncoding];
    if (hasBOM) decoded = [decoded substringFromIndex:1];
    if (!decoded || decoded.length == bytes.length || [decoded rangeOfString:@"\uFFFD"].location != NSNotFound) return nil;
    for (NSUInteger i = 0; i < decoded.length; ++i) {
        unichar ch = [decoded characterAtIndex:i];
        if (ch >= 0x4e00 && ch <= 0x9fff) return decoded;
    }
    return nil;
}

} // namespace

NSString *MFRepairLegacyTagText(NSString *text, NSString *charset) {
    if (!text.length || !charset.length) return text;
    for (NSUInteger i = 0; i < text.length; ++i) {
        if ([text characterAtIndex:i] > 0xff) return text;
    }
    NSData *bytes = [text dataUsingEncoding:NSISOLatin1StringEncoding allowLossyConversion:NO];
    if (!bytes) return text;

    /// 先辨认被误标成 Latin-1 的 UTF-8，避免被本地码表解成别的字
    NSString *utf8 = decodeMislabeledUTF8(bytes);
    if (utf8) return utf8;
    if (!hasLegacyShape(static_cast<const uint8_t *>(bytes.bytes), bytes.length)) return text;

    CFStringEncoding encoding = kCFStringEncodingInvalidId;
    if ([charset caseInsensitiveCompare:@"GBK"] == NSOrderedSame) encoding = kCFStringEncodingGBK_95;
    if ([charset caseInsensitiveCompare:@"BIG5"] == NSOrderedSame) encoding = kCFStringEncodingBig5;
    if (encoding == kCFStringEncodingInvalidId) return text;
    NSString *decoded = [[NSString alloc] initWithData:bytes encoding:CFStringConvertEncodingToNSStringEncoding(encoding)];
    return decoded.length && [decoded rangeOfString:@"\uFFFD"].location == NSNotFound ? decoded : text;
}
