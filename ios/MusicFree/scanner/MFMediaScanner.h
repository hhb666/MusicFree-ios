#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, MFScanEvent) { MFScanProgress, MFScanComplete, MFScanError };
typedef void (^MFScanEmit)(MFScanEvent event, NSDictionary *payload);

@interface MFScanRequest : NSObject
@property (nonatomic) double scanId;
@property (nonatomic, copy) NSArray<NSString *> *roots;
@property (nonatomic, copy) NSArray<NSString *> *excludedDirs;
@property (nonatomic, copy) NSArray<NSString *> *extensions;
@property (nonatomic) double minDurationSec;
@property (nonatomic) double minSizeBytes;
@property (nonatomic, copy) NSString *knownFingerprintsJson;
@property (nonatomic) double batchSize;
@property (nonatomic, copy) NSString *legacyTagCharset;
@end

@interface MFMediaScanner : NSObject
- (void)startScan:(MFScanRequest *)request emit:(MFScanEmit)emit;
- (void)cancelScan:(double)scanId;
- (void)invalidate;
@end

NS_ASSUME_NONNULL_END
