#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, MFDownloadEvent) {
    MFDownloadEventBegin,
    MFDownloadEventProgress,
    MFDownloadEventFinalizing,
    MFDownloadEventComplete,
    MFDownloadEventError,
    MFDownloadEventCanceled,
    MFDownloadEventPaused,
    MFDownloadEventNotificationAction,
};

typedef void (^MFDownloadReply)(id _Nullable result, NSString *_Nullable code, NSString *_Nullable message);
typedef void (^MFDownloadEmit)(MFDownloadEvent event, NSDictionary *payload);

@interface MFDownloadTags : NSObject
@property (nonatomic, copy, nullable) id fields;
@property (nonatomic, copy, nullable) NSString *coverURL;
@property (nonatomic, copy, nullable) id coverHeaders;
@end

@interface MFDownloadRequest : NSObject
@property (nonatomic, copy, nullable) NSString *taskId;
@property (nonatomic) double attemptId;
@property (nonatomic, copy, nullable) NSString *contentKey;
@property (nonatomic, copy, nullable) NSString *url;
@property (nonatomic, copy, nullable) id headers;
@property (nonatomic, copy, nullable) NSString *destDir;
@property (nonatomic, copy, nullable) NSString *stagingKey;
@property (nonatomic, copy, nullable) NSString *finalName;
@property (nonatomic, copy, nullable) NSString *conflictStrategy;
@property (nonatomic, strong, nullable) MFDownloadTags *tags;
@end

@interface MFDownloadEngine : NSObject
+ (instancetype)shared;
- (void)setupWithInterval:(double)interval owner:(id)owner emit:(MFDownloadEmit)emit reply:(MFDownloadReply)reply;
- (void)detachOwner:(id)owner;
- (void)start:(MFDownloadRequest *)request reply:(MFDownloadReply)reply;
- (void)pause:(NSString *)taskId reply:(MFDownloadReply)reply;
- (void)cancel:(NSString *)taskId reply:(MFDownloadReply)reply;
- (void)activeTasks:(MFDownloadReply)reply;
- (void)unackedCompletions:(MFDownloadReply)reply;
- (void)ackCompletion:(NSString *)taskId;
- (void)cleanupOrphans:(NSString *)root liveStagingKeys:(NSArray *)keys reply:(MFDownloadReply)reply;
@end

NS_ASSUME_NONNULL_END
