//
//  NativeSharedStorage.mm
//  MusicFree —— SharedStorage TurboModule iOS 实现（New Architecture）
//
//  导出的备份放到 Files 可见的 Documents/backup，内部状态在 Library/Application Support/MusicFree
//

#import "NativeSharedStorage.h"

static NSString *_Nullable MFResolveLocalFilePath(NSString *fileLocation) {
    if ([fileLocation hasPrefix:@"/"]) return fileLocation;

    NSString *filePrefix = @"file://";
    if ([fileLocation rangeOfString:filePrefix options:NSAnchoredSearch | NSCaseInsensitiveSearch].location != 0) {
        return nil;
    }
    NSURL *url = [NSURL URLWithString:fileLocation];
    if (url && !url.query && !url.fragment) return url.path;

    /// 裸文件名中的 ? 和 # 可能被 URL 解析为分隔符，按文件路径还原
    NSString *path = [fileLocation substringFromIndex:filePrefix.length];
    NSString *localHostPrefix = @"localhost/";
    if ([path rangeOfString:localHostPrefix options:NSAnchoredSearch | NSCaseInsensitiveSearch].location == 0) {
        path = [path substringFromIndex:localHostPrefix.length - 1];
    }
    if (![path hasPrefix:@"/"]) return nil;
    return path.stringByRemovingPercentEncoding ?: path;
}

@implementation NativeSharedStorage

RCT_EXPORT_MODULE()

- (void)saveToDownloads:(NSString *)sourcePath
               fileName:(NSString *)fileName
               mimeType:(NSString *)mimeType
                resolve:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
    // 拷贝可能是数十 MB，别占住调用线程
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:sourcePath]) {
            reject(@"E_SAVE_TO_DOWNLOADS",
                   [NSString stringWithFormat:@"source file not found: %@", sourcePath],
                   nil);
            return;
        }

        NSURL *documents = [[fm URLsForDirectory:NSDocumentDirectory
                                       inDomains:NSUserDomainMask] firstObject];
        if (documents == nil) {
            reject(@"E_SAVE_TO_DOWNLOADS", @"documents directory unavailable", nil);
            return;
        }

        NSURL *dir = [documents URLByAppendingPathComponent:@"backup" isDirectory:YES];
        NSError *error = nil;
        if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:&error]) {
            reject(@"E_SAVE_TO_DOWNLOADS", error.localizedDescription, error);
            return;
        }

        // 让出已占用的文件名，避免覆盖用户已有文件（与 Android 侧行为一致）
        NSString *base = [fileName stringByDeletingPathExtension];
        NSString *ext = [fileName pathExtension];
        NSURL *target = [dir URLByAppendingPathComponent:fileName];
        NSUInteger serial = 1;
        while ([fm fileExistsAtPath:target.path]) {
            NSString *candidate = ext.length == 0
                ? [NSString stringWithFormat:@"%@(%lu)", base, (unsigned long)serial]
                : [NSString stringWithFormat:@"%@(%lu).%@", base, (unsigned long)serial, ext];
            target = [dir URLByAppendingPathComponent:candidate];
            serial += 1;
        }

        error = nil;
        BOOL ok = [fm copyItemAtURL:[NSURL fileURLWithPath:sourcePath]
                              toURL:target
                              error:&error];
        if (!ok) {
            reject(@"E_SAVE_TO_DOWNLOADS", error.localizedDescription, error);
            return;
        }
        resolve(target.absoluteString);
    });
}

- (void)findReadableFilePath:(NSString *)fileLocation
                     resolve:(RCTPromiseResolveBlock)resolve
                      reject:(RCTPromiseRejectBlock)reject {
    NSString *path = MFResolveLocalFilePath(fileLocation);
    if (path.length == 0) {
        resolve(@"");
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // 与 Android 的 canonicalPath 对齐：检查链接目标，使同一文件恒得同一路径
        NSString *resolvedPath = path.stringByResolvingSymlinksInPath;
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm isReadableFileAtPath:resolvedPath]) {
            resolve(@"");
            return;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:resolvedPath error:nil];
        if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
            resolve(@"");
            return;
        }
        resolve(resolvedPath);
    });
}

- (void)findDisplayName:(NSString *)fileLocation
                resolve:(RCTPromiseResolveBlock)resolve
                 reject:(RCTPromiseRejectBlock)reject {
    NSString *path = MFResolveLocalFilePath(fileLocation);
    resolve(path.lastPathComponent ?: @"");
}

#pragma mark - TurboModule

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeSharedStorageSpecJSI>(params);
}

@end
