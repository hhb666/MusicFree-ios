#import "NativeDownloadEngine.h"
#import "MFDownloadEngine.h"

static MFDownloadReply Reply(RCTPromiseResolveBlock resolve, RCTPromiseRejectBlock reject) {
    return ^(id result, NSString *code, NSString *message) {
        if (code) reject(code, message, nil);
        else resolve(result);
    };
}

@implementation NativeDownloadEngine

RCT_EXPORT_MODULE()

- (void)setup:(JS::NativeDownloadEngine::DownloadSetupOptions &)options
      resolve:(RCTPromiseResolveBlock)resolve
       reject:(RCTPromiseRejectBlock)reject {
    __weak NativeDownloadEngine *weakSelf = self;
    [[MFDownloadEngine shared] setupWithInterval:options.progressIntervalMs()
                                           owner:self
                                            emit:^(MFDownloadEvent event, NSDictionary *payload) {
        __strong NativeDownloadEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        switch (event) {
            case MFDownloadEventBegin: [strongSelf emitOnBegin:payload]; break;
            case MFDownloadEventProgress: [strongSelf emitOnProgress:payload]; break;
            case MFDownloadEventFinalizing: [strongSelf emitOnFinalizing:payload]; break;
            case MFDownloadEventComplete: [strongSelf emitOnComplete:payload]; break;
            case MFDownloadEventError: [strongSelf emitOnError:payload]; break;
            case MFDownloadEventCanceled: [strongSelf emitOnCanceled:payload]; break;
            case MFDownloadEventPaused: [strongSelf emitOnPaused:payload]; break;
            case MFDownloadEventNotificationAction: [strongSelf emitOnNotificationAction:payload]; break;
        }
    } reply:Reply(resolve, reject)];
}

- (void)invalidate {
    [[MFDownloadEngine shared] detachOwner:self];
}

- (void)start:(JS::NativeDownloadEngine::DownloadRequest &)request
      resolve:(RCTPromiseResolveBlock)resolve
       reject:(RCTPromiseRejectBlock)reject {
    @try {
        MFDownloadRequest *req = [MFDownloadRequest new];
        req.taskId = request.taskId();
        req.attemptId = request.attemptId();
        req.contentKey = request.contentKey();
        req.url = request.url();
        req.headers = request.headers();
        req.destDir = request.destDir();
        req.stagingKey = request.stagingKey();
        req.finalName = request.finalName();
        req.conflictStrategy = request.conflictStrategy();
        if (auto tags = request.tags()) {
            req.tags = [MFDownloadTags new];
            req.tags.fields = tags->fields();
            req.tags.coverURL = tags->coverUrl();
            req.tags.coverHeaders = tags->coverHeaders();
        }
        [[MFDownloadEngine shared] start:req reply:Reply(resolve, reject)];
    } @catch (NSException *) {
        reject(@"invalidRequest", @"bad request", nil);
    }
}

- (void)pause:(NSString *)taskId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [[MFDownloadEngine shared] pause:taskId reply:Reply(resolve, reject)];
}

- (void)cancel:(NSString *)taskId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [[MFDownloadEngine shared] cancel:taskId reply:Reply(resolve, reject)];
}

- (void)getActiveTasks:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [[MFDownloadEngine shared] activeTasks:Reply(resolve, reject)];
}

- (void)getUnackedCompletions:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
    [[MFDownloadEngine shared] unackedCompletions:Reply(resolve, reject)];
}

- (void)ackCompletion:(NSString *)taskId {
    [[MFDownloadEngine shared] ackCompletion:taskId];
}

/// iOS 没有 Android 聚合前台服务通知
- (void)setNotificationContext:(JS::NativeDownloadEngine::NotificationContext &)context {}

- (void)cleanupOrphans:(NSString *)downloadRoot
       liveStagingKeys:(NSArray *)liveStagingKeys
               resolve:(RCTPromiseResolveBlock)resolve
                reject:(RCTPromiseRejectBlock)reject {
    [[MFDownloadEngine shared] cleanupOrphans:downloadRoot liveStagingKeys:liveStagingKeys reply:Reply(resolve, reject)];
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params {
    return std::make_shared<facebook::react::NativeDownloadEngineSpecJSI>(params);
}

@end
