#import "MFReceiptStore.h"

@implementation MFReceiptStore {
    NSURL *_directory;
}

- (instancetype)init {
    if (self = [super init]) {
        NSURL *support = [[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                               inDomains:NSUserDomainMask] firstObject];
        _directory = [[support URLByAppendingPathComponent:@"MusicFree" isDirectory:YES]
            URLByAppendingPathComponent:@"download-receipts" isDirectory:YES];
    }
    return self;
}

- (NSURL *)fileForTask:(NSString *)taskId {
    if (!_directory || ![taskId isKindOfClass:NSString.class] || !taskId.length ||
        [taskId isEqual:@"."] || [taskId isEqual:@".."] || [taskId hasSuffix:@".tmp"] ||
        [taskId lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 255 ||
        [taskId rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 1)]].location != NSNotFound ||
        [taskId rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\"]].location != NSNotFound) {
        return nil;
    }
    return [_directory URLByAppendingPathComponent:taskId isDirectory:NO];
}

- (void)write:(NSDictionary *)receipt {
    NSURL *file = [self fileForTask:receipt[@"taskId"]];
    if (!file || ![NSFileManager.defaultManager createDirectoryAtURL:_directory
                                        withIntermediateDirectories:YES attributes:nil error:nil]) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:receipt options:0 error:nil];
    [json writeToURL:file options:NSDataWritingAtomic error:nil];
}

- (NSArray<NSDictionary *> *)unacked {
    if (!_directory) return @[];
    NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:_directory
                                                    includingPropertiesForKeys:nil options:0
                                                    error:nil];
    NSMutableArray *receipts = [NSMutableArray array];
    for (NSURL *file in files) {
        if ([file.lastPathComponent hasSuffix:@".tmp"]) continue;
        NSData *data = [NSData dataWithContentsOfURL:file];
        if (!data) continue;
        id entry = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *receipt = entry;
        BOOL valid = YES;
        for (NSString *key in @[@"taskId", @"contentKey", @"path", @"extension"]) {
            if (![receipt[key] isKindOfClass:NSString.class]) { valid = NO; break; }
        }
        if (valid && [receipt[@"taskId"] isEqual:file.lastPathComponent] &&
            [receipt[@"sizeBytes"] isKindOfClass:NSNumber.class] && [receipt[@"taggedOk"] isKindOfClass:NSNumber.class]) {
            [receipts addObject:receipt];
        }
    }
    return receipts;
}

- (void)remove:(NSString *)taskId {
    NSURL *file = [self fileForTask:taskId];
    if (file) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
}

@end
