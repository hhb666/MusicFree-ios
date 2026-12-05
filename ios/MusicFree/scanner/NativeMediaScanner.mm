#import "NativeMediaScanner.h"
#import "MFMediaScanner.h"

static NSArray<NSString *> *copyStrings(const facebook::react::LazyVector<NSString *> &values) {
    NSMutableArray<NSString *> *snapshot = [NSMutableArray arrayWithCapacity:values.size()];
    for (NSString *value : values) {
        if (value) [snapshot addObject:value];
    }
    return snapshot.copy;
}

@implementation NativeMediaScanner {
    MFMediaScanner *_scanner;
}

RCT_EXPORT_MODULE()

- (instancetype)init {
    if (self = [super init]) _scanner = [MFMediaScanner new];
    return self;
}

- (void)startScan:(JS::NativeMediaScanner::ScanOptions &)options {
    MFScanRequest *request = [MFScanRequest new];
    request.scanId = options.scanId();
    request.roots = copyStrings(options.roots());
    request.excludedDirs = copyStrings(options.excludedDirs());
    request.extensions = copyStrings(options.extensions());
    request.minDurationSec = options.minDurationSec();
    request.minSizeBytes = options.minSizeBytes();
    request.knownFingerprintsJson = options.knownFingerprintsJson() ?: @"";
    request.batchSize = options.batchSize();
    request.legacyTagCharset = options.legacyTagCharset() ?: @"";

    __weak NativeMediaScanner *weakSelf = self;
    [_scanner startScan:request emit:^(MFScanEvent event, NSDictionary *payload) {
        __strong NativeMediaScanner *strongSelf = weakSelf;
        if (!strongSelf) return;
        switch (event) {
            case MFScanProgress: [strongSelf emitOnScanProgress:payload]; break;
            case MFScanComplete: [strongSelf emitOnScanComplete:payload]; break;
            case MFScanError: [strongSelf emitOnScanError:payload]; break;
        }
    }];
}

- (void)cancelScan:(double)scanId {
    [_scanner cancelScan:scanId];
}

- (void)invalidate {
    [_scanner invalidate];
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeMediaScannerSpecJSI>(params);
}

@end
