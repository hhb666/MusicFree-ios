#import <Foundation/Foundation.h>

/// nil 表示未知，空字符串表示明显的文本响应
NSString *_Nullable MFSniffAudioContainer(NSString *_Nonnull path);
NSString *_Nonnull MFDownloadExtension(NSString *_Nullable contentType, NSString *_Nonnull url);
