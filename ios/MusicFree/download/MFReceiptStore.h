#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 由下载引擎的串行队列读写
@interface MFReceiptStore : NSObject
- (void)write:(NSDictionary *)receipt;
- (NSArray<NSDictionary *> *)unacked;
- (void)remove:(NSString *)taskId;
@end

NS_ASSUME_NONNULL_END
