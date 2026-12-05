#import "MFDownloadEngine.h"
#import "MFContainerSniffer.h"
#import "MFReceiptStore.h"

#import <UIKit/UIKit.h>
#include <TagLibEngine/TagEngine.h>
#include <copyfile.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#include <cerrno>
#include <cmath>
#include <cstring>

@implementation MFDownloadTags
@end

@implementation MFDownloadRequest
@end

namespace {

constexpr NSUInteger MaxWorkers = 6;
constexpr NSUInteger MaxTasks = 64;
constexpr NSUInteger MaxCoverBytes = 2 * 1024 * 1024;
constexpr NSUInteger MaxRenameSuffix = 9999;

enum class State { Downloading, Pausing, Paused, Finalizing, Canceling };

NSString *label(State state) {
    switch (state) {
        case State::Downloading: return @"downloading";
        case State::Pausing: return @"pausing";
        case State::Paused: return @"paused";
        case State::Finalizing: return @"finalizing";
        case State::Canceling: return nil;
    }
    return nil;
}

bool nonemptyString(id value) {
    return [value isKindOfClass:NSString.class] && [value length] != 0;
}

bool safeName(NSString *value) {
    return nonemptyString(value) && ![value isEqual:@"."] && ![value isEqual:@".."] &&
        [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 32)]].location == NSNotFound &&
        [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\"]].location == NSNotFound;
}

bool absolutePath(NSString *value) {
    return nonemptyString(value) && [value hasPrefix:@"/"] &&
        [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 1)]].location == NSNotFound;
}

NSURL *httpURL(NSString *value) {
    if (!nonemptyString(value)) return nil;
    NSURL *url = [NSURL URLWithString:value];
    NSString *scheme = url.scheme.lowercaseString;
    return url.host.length && ([scheme isEqual:@"http"] || [scheme isEqual:@"https"]) ? url : nil;
}

bool validHeaders(id headers) {
    if (!headers || headers == NSNull.null) return true;
    if (![headers isKindOfClass:NSDictionary.class]) return false;
    NSCharacterSet *invalidName = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^`_|~"].invertedSet;
    NSMutableCharacterSet *invalidValue = [NSCharacterSet characterSetWithRange:NSMakeRange(0, 32)].mutableCopy;
    [invalidValue removeCharactersInString:@"\t"];
    for (id key in headers) {
        id value = headers[key];
        if (!nonemptyString(key) || [key rangeOfCharacterFromSet:invalidName].location != NSNotFound ||
            ![value isKindOfClass:NSString.class] || [value rangeOfCharacterFromSet:invalidValue].location != NSNotFound) {
            return false;
        }
    }
    return true;
}

NSString *validate(MFDownloadRequest *request) {
    if (!safeName(request.taskId) || !safeName(request.stagingKey) || !safeName(request.finalName)) return @"unsafe file name";
    double attempt = request.attemptId;
    if (!std::isfinite(attempt) || attempt < 0 || attempt > INT_MAX || std::floor(attempt) != attempt) {
        return @"attemptId must be a non-negative integer";
    }
    if (!nonemptyString(request.contentKey)) return @"missing required field";
    if (!httpURL(request.url)) return @"url must be a valid http(s) url";
    if (!absolutePath(request.destDir)) return @"destDir must be absolute";
    if (request.conflictStrategy && ![@[@"fail", @"overwrite", @"rename"] containsObject:request.conflictStrategy]) {
        return @"invalid conflictStrategy";
    }
    if (!validHeaders(request.headers) || !validHeaders(request.tags.coverHeaders)) return @"invalid headers";
    if (request.tags) {
        id fields = request.tags.fields;
        if (![fields isKindOfClass:NSDictionary.class]) return @"tags.fields required";
        for (id key in fields) {
            id values = fields[key];
            if (![key isKindOfClass:NSString.class] || ![values isKindOfClass:NSArray.class]) return @"invalid tag field";
            for (id value in values) {
                if (![value isKindOfClass:NSString.class]) return @"field value must be string";
            }
        }
    }
    return nil;
}

NSMutableURLRequest *httpRequest(NSURL *url, id headers, NSTimeInterval timeout) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    if ([headers isKindOfClass:NSDictionary.class]) {
        for (NSString *key in headers) {
            NSString *lower = key.lowercaseString;
            if (![lower isEqual:@"range"] && ![lower isEqual:@"accept-encoding"]) {
                [request setValue:headers[key] forHTTPHeaderField:key];
            }
        }
    }
    return request;
}

long long fileSize(NSString *path) {
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) ? st.st_size : 0;
}

bool removePart(NSString *path) { return unlink(path.fileSystemRepresentation) == 0 || errno == ENOENT; }

NSString *fileError(int error) {
    if (error == ENOSPC) return @"diskFull";
    if (error == EACCES || error == EPERM || error == EROFS) return @"permission";
    return @"io";
}

int posixError(NSError *error) {
    if ([error.domain isEqual:NSPOSIXErrorDomain]) return static_cast<int>(error.code);
    NSError *cause = error.userInfo[NSUnderlyingErrorKey];
    if (cause) return posixError(cause);
    if (error.code == NSFileWriteOutOfSpaceError) return ENOSPC;
    if (error.code == NSFileWriteNoPermissionError || error.code == NSFileReadNoPermissionError) return EACCES;
    return EIO;
}

bool retryableNetwork(NSError *error) {
    switch (error.code) {
        case NSURLErrorBadURL:
        case NSURLErrorUnsupportedURL:
        case NSURLErrorSecureConnectionFailed:
        case NSURLErrorServerCertificateHasBadDate:
        case NSURLErrorServerCertificateUntrusted:
        case NSURLErrorServerCertificateHasUnknownRoot:
        case NSURLErrorServerCertificateNotYetValid:
        case NSURLErrorClientCertificateRejected:
        case NSURLErrorClientCertificateRequired:
        case NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return false;
        default:
            return true;
    }
}

NSString *trim(NSString *value) {
    return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

long long parseLength(NSString *value) {
    NSScanner *scanner = [NSScanner scannerWithString:trim(value) ?: @""];
    long long length = -1;
    return [scanner scanLongLong:&length] && scanner.isAtEnd && length >= 0 ? length : -1;
}

/// bytes start-end/total 或 416 的 bytes */total
NSArray<NSString *> *rangeParts(NSString *value) {
    NSString *header = trim(value);
    if (![header hasPrefix:@"bytes"]) return nil;
    NSArray *parts = [[header substringFromIndex:5] componentsSeparatedByString:@"/"];
    return parts.count == 2 ? parts : nil;
}

NSString *imageMime(NSData *data) {
    const auto *b = static_cast<const uint8_t *>(data.bytes);
    NSUInteger n = data.length;
    if (n >= 3 && !memcmp(b, "\xff\xd8\xff", 3)) return @"image/jpeg";
    if (n >= 8 && !memcmp(b, "\x89PNG\r\n\x1a\n", 8)) return @"image/png";
    if (n >= 12 && !memcmp(b, "RIFF", 4) && !memcmp(b + 8, "WEBP", 4)) return @"image/webp";
    if (n >= 6 && (!memcmp(b, "GIF87a", 6) || !memcmp(b, "GIF89a", 6))) return @"image/gif";
    return nil;
}

bool syncFile(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return false;
    bool success = fsync(fd) == 0;
    close(fd);
    return success;
}

bool samePublishedFile(NSString *path, const struct stat &original) {
    struct stat current;
    return lstat(path.fileSystemRepresentation, &current) == 0 &&
        current.st_dev == original.st_dev && current.st_ino == original.st_ino;
}

bool writeTags(NSString *path, MFDownloadTags *patch, NSData *cover, const struct stat &original) {
    namespace tags = musicfree::tags;
    if (!samePublishedFile(path, original)) return false;
    NSString *mime = imageMime(cover);
    bool coverOK = !patch.coverURL.length || mime != nil;
    std::map<std::string, std::vector<std::string>> fields;
    for (NSString *key in patch.fields) {
        auto &values = fields[key.UTF8String ?: ""];
        for (NSString *value in patch.fields[key]) values.emplace_back(value.UTF8String ?: "");
    }
    if (fields.empty() && !mime) {
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) return false;
        try { return tags::readTags(fd).err == tags::ErrorCode::Ok && coverOK; }
        catch (...) { return false; }
    }
    NSString *name = [NSString stringWithFormat:@".musicfree-tag-%@.tmp", NSUUID.UUID.UUIDString];
    NSString *stage = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:name];
    @try {
        if (copyfile(path.fileSystemRepresentation, stage.fileSystemRepresentation, nullptr,
                     COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC) != 0) return false;
        int fd = open(stage.fileSystemRepresentation, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) return false;
        tags::ErrorCode result;
        try {
            /// TagEngine 接管 fd，连失败路径也由它关闭
            result = tags::writeTags(fd, fields, {}, mime ? tags::CoverOp::Replace : tags::CoverOp::Unchanged,
                                     mime ? static_cast<const uint8_t *>(cover.bytes) : nullptr,
                                     mime ? cover.length : 0, mime.UTF8String);
            if (result != tags::ErrorCode::Ok && result != tags::ErrorCode::FieldsRejected) return false;
            fd = open(stage.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
            if (fd < 0 || tags::readTags(fd).err != tags::ErrorCode::Ok) return false;
        } catch (...) { return false; }
        if (chmod(stage.fileSystemRepresentation, original.st_mode & 0777) != 0 || !syncFile(stage) ||
            !samePublishedFile(path, original) || rename(stage.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
            return false;
        }
        syncFile(path.stringByDeletingLastPathComponent);
        return result == tags::ErrorCode::Ok && coverOK;
    } @finally {
        unlink(stage.fileSystemRepresentation);
    }
}

} // namespace

@interface MFDownloadTask : NSObject
@property (nonatomic, strong) MFDownloadRequest *request;
@property (nonatomic, copy) NSString *directory;
@property (nonatomic, copy) NSString *part;
@property (nonatomic, copy) NSString *nameReservation;
@property (nonatomic, copy) NSString *committedReservation;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, copy) NSString *finalPath;
@property (nonatomic, copy) NSString *extension;
@property (nonatomic) struct stat publishedStat;
@property (nonatomic, strong) NSURLSessionDataTask *network;
@property (nonatomic, strong) NSMutableData *cover;
@property (nonatomic, copy) MFDownloadReply admissionReply;
@property (nonatomic) State state;
@property (nonatomic) BOOL resuming;
@property (nonatomic) BOOL worker;
@property (nonatomic) int fd;
@property (nonatomic) long long startOffset;
@property (nonatomic) long long downloaded;
@property (nonatomic) long long total;
@property (nonatomic) NSTimeInterval lastProgress;
@end

@implementation MFDownloadTask
- (instancetype)init {
    if (self = [super init]) {
        _fd = -1;
        _total = -1;
    }
    return self;
}
@end

/// URLSession 强持有 delegate，用弱代理断开与引擎的引用环
@interface MFDownloadSessionDelegate : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, weak) id<NSURLSessionDataDelegate> owner;
@end

@implementation MFDownloadSessionDelegate
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    id<NSURLSessionDataDelegate> owner = self.owner;
    if (!owner) { completion(NSURLSessionResponseCancel); return; }
    [owner URLSession:session dataTask:task didReceiveResponse:response completionHandler:completion];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    [self.owner URLSession:session dataTask:task didReceiveData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [self.owner URLSession:session task:task didCompleteWithError:error];
}
@end

@interface MFDownloadEngine () <NSURLSessionDataDelegate>
- (void)pump;
- (UIBackgroundTaskIdentifier)expireBackground:(NSUInteger)generation;
- (void)launch:(MFDownloadTask *)task;
- (void)stopNetwork:(MFDownloadTask *)task;
- (int)closePart:(MFDownloadTask *)task flush:(BOOL)flush;
- (NSString *)commit:(MFDownloadTask *)task;
- (void)finalizeTags:(MFDownloadTask *)task cover:(NSData *)cover;
- (void)fail:(MFDownloadTask *)task code:(NSString *)code phase:(NSString *)phase status:(NSInteger)status
        retry:(BOOL)retry message:(NSString *)message;
@end

@implementation MFDownloadEngine {
    dispatch_queue_t _queue;
    dispatch_queue_t _tagsQueue;
    NSURLSession *_session;
    MFReceiptStore *_receipts;
    NSMutableDictionary<NSString *, MFDownloadTask *> *_tasks;
    NSMutableDictionary<NSString *, MFDownloadTask *> *_reservedPaths;
    NSMutableDictionary<NSNumber *, MFDownloadTask *> *_network;
    NSMutableArray<MFDownloadTask *> *_pending;
    NSUInteger _workers;
    NSTimeInterval _progressInterval;
    __weak id _owner;
    MFDownloadEmit _emit;
    UIBackgroundTaskIdentifier _backgroundId;
    NSUInteger _backgroundGeneration;
    BOOL _requestingBackground;
}

+ (instancetype)shared {
    static MFDownloadEngine *engine;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [MFDownloadEngine new]; });
    return engine;
}

- (instancetype)init {
    if (self = [super init]) {
        _queue = dispatch_queue_create("fun.upup.musicfree.download",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        _tagsQueue = dispatch_queue_create("fun.upup.musicfree.download.tags",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0));
        _tasks = [NSMutableDictionary dictionary];
        _reservedPaths = [NSMutableDictionary dictionary];
        _network = [NSMutableDictionary dictionary];
        _pending = [NSMutableArray array];
        _progressInterval = 1.0;
        _backgroundId = UIBackgroundTaskInvalid;
        NSOperationQueue *delegateQueue = [NSOperationQueue new];
        delegateQueue.maxConcurrentOperationCount = 1;
        delegateQueue.underlyingQueue = _queue;
        MFDownloadSessionDelegate *delegate = [MFDownloadSessionDelegate new];
        delegate.owner = self;
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPMaximumConnectionsPerHost = MaxWorkers;
        config.timeoutIntervalForRequest = 30;
        config.URLCache = nil;
        config.HTTPShouldSetCookies = NO;
        config.HTTPCookieStorage = nil;
        config.URLCredentialStorage = nil;
        _session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:delegateQueue];
    }
    return self;
}

- (void)dealloc {
    [_session invalidateAndCancel];
}

- (void)setupWithInterval:(double)interval owner:(id)owner emit:(MFDownloadEmit)emit reply:(MFDownloadReply)reply {
    __weak id weakOwner = owner;
    dispatch_async(_queue, ^{
        id strongOwner = weakOwner;
        if (strongOwner) {
            self->_owner = strongOwner;
            self->_emit = [emit copy];
        }
        if (!self->_receipts) self->_receipts = [MFReceiptStore new];
        if (std::isfinite(interval) && interval >= 250 && interval <= 10000) {
            self->_progressInterval = std::floor(interval) / 1000;
        }
        reply(nil, nil, nil);
    });
}

- (void)detachOwner:(id)owner {
    __weak id weakOwner = owner;
    dispatch_async(_queue, ^{
        if (self->_owner == weakOwner) {
            self->_owner = nil;
            self->_emit = nil;
        }
    });
}

- (void)start:(MFDownloadRequest *)request reply:(MFDownloadReply)reply {
    dispatch_async(_queue, ^{
        NSString *invalid = validate(request);
        if (invalid || !self->_receipts) {
            reply(nil, @"invalidRequest", invalid ?: @"download engine not initialized");
            return;
        }
        MFDownloadTask *task = self->_tasks[request.taskId];
        BOOL resuming = task != nil;
        if (task) {
            MFDownloadRequest *old = task.request;
            if (task.state != State::Paused || request.attemptId <= old.attemptId ||
                ![old.contentKey isEqual:request.contentKey] || ![old.destDir isEqual:request.destDir] ||
                ![old.stagingKey isEqual:request.stagingKey] || ![old.finalName isEqual:request.finalName]) {
                reply(nil, @"invalidRequest", @"task already active");
                return;
            }
            old.attemptId = request.attemptId;
            old.url = request.url;
            old.headers = request.headers;
        } else {
            if (self->_tasks.count >= MaxTasks) {
                reply(nil, @"capacity", @"too many active downloads");
                return;
            }
            task = [MFDownloadTask new];
            task.request = request;
            task.directory = request.destDir.stringByStandardizingPath.stringByResolvingSymlinksInPath;
            task.part = [task.directory stringByAppendingPathComponent:[request.stagingKey stringByAppendingString:@".part"]];
            if (![request.conflictStrategy isEqual:@"rename"]) {
                task.nameReservation = [task.directory stringByAppendingPathComponent:request.finalName];
            }
            if (self->_reservedPaths[task.part] ||
                (task.nameReservation && (self->_reservedPaths[task.nameReservation] || [task.part isEqual:task.nameReservation]))) {
                reply(nil, @"invalidRequest", @"task already active");
                return;
            }
            self->_tasks[request.taskId] = task;
            self->_reservedPaths[task.part] = task;
            if (task.nameReservation) self->_reservedPaths[task.nameReservation] = task;
        }
        task.state = State::Downloading;
        task.startOffset = fileSize(task.part);
        task.downloaded = task.startOffset;
        task.total = -1;
        task.lastProgress = 0;
        task.contentType = nil;
        task.admissionReply = reply;
        task.resuming = resuming;
        [self->_pending addObject:task];
        if (self->_backgroundId != UIBackgroundTaskInvalid) [self acknowledgeStart:task];
        [self pump];
    });
}

- (void)pause:(NSString *)taskId reply:(MFDownloadReply)reply {
    dispatch_async(_queue, ^{
        MFDownloadTask *task = self->_tasks[taskId];
        if (task && task.state == State::Downloading) {
            task.state = State::Pausing;
            reply(nil, nil, nil);
            dispatch_async(self->_queue, ^{ [self finishPause:task]; });
            return;
        }
        reply(nil, nil, nil);
    });
}

- (void)cancel:(NSString *)taskId reply:(MFDownloadReply)reply {
    dispatch_async(_queue, ^{
        MFDownloadTask *task = self->_tasks[taskId];
        if (task && task.state != State::Finalizing && task.state != State::Canceling) {
            task.state = State::Canceling;
            [self acknowledgeStart:task];
            [self stopNetwork:task];
            [self closePart:task flush:NO];
            removePart(task.part);
            [self retire:task];
            [self emit:MFDownloadEventCanceled task:task payload:nil];
            [self pump];
        }
        reply(nil, nil, nil);
    });
}

- (void)activeTasks:(MFDownloadReply)reply {
    dispatch_async(_queue, ^{
        NSMutableArray *snapshot = [NSMutableArray array];
        for (MFDownloadTask *task in self->_tasks.allValues) {
            if (NSString *state = label(task.state)) {
                [snapshot addObject:@{@"taskId": task.request.taskId, @"attemptId": @(task.request.attemptId),
                                      @"state": state, @"downloadedBytes": @(task.downloaded), @"totalBytes": @(task.total)}];
            }
        }
        reply(snapshot, nil, nil);
    });
}

- (void)unackedCompletions:(MFDownloadReply)reply {
    dispatch_async(_queue, ^{ reply([self->_receipts unacked] ?: @[], nil, nil); });
}

- (void)ackCompletion:(NSString *)taskId {
    dispatch_async(_queue, ^{ [self->_receipts remove:taskId]; });
}

- (void)cleanupOrphans:(NSString *)root liveStagingKeys:(NSArray *)keys reply:(MFDownloadReply)reply {
    if (!absolutePath(root)) {
        reply(nil, @"invalidRequest", @"downloadRoot must be absolute");
        return;
    }
    NSSet *live = [NSSet setWithArray:keys];
    dispatch_async(_queue, ^{
        NSString *directory = root.stringByStandardizingPath.stringByResolvingSymlinksInPath;
        NSArray<NSString *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:nil];
        NSUInteger unresolved = files ? 0 : 1;
        for (NSString *name in files) {
            if (name.length != 69 || ![name hasSuffix:@".part"]) continue;
            NSString *key = [name substringToIndex:64];
            static NSCharacterSet *nonHex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"].invertedSet;
            if ([key rangeOfCharacterFromSet:nonHex].location != NSNotFound || [live containsObject:key]) continue;
            NSString *path = [directory stringByAppendingPathComponent:name];
            struct stat st;
            if (!self->_reservedPaths[path] && stat(path.fileSystemRepresentation, &st) == 0 &&
                S_ISREG(st.st_mode) && !removePart(path)) ++unresolved;
        }
        reply(@(unresolved), nil, nil);
    });
}

#pragma mark - UIKit 保活与 worker 生命周期

- (void)acknowledgeStart:(MFDownloadTask *)task {
    MFDownloadReply reply = task.admissionReply;
    if (!reply) return;
    task.admissionReply = nil;
    reply(@{@"taskId": task.request.taskId, @"attemptId": @(task.request.attemptId),
            @"existingBytes": @(task.startOffset)}, nil, nil);
}

- (void)pump {
    if (!_workers && !_pending.count) {
        [self endBackground];
        return;
    }
    if (_backgroundId == UIBackgroundTaskInvalid) {
        if (!_requestingBackground && _pending.count) [self requestBackground];
        return;
    }
    while (_workers < MaxWorkers && _pending.count) {
        MFDownloadTask *task = _pending.firstObject;
        [_pending removeObjectAtIndex:0];
        if (task.state != State::Downloading) continue;
        [self acknowledgeStart:task];
        task.worker = YES;
        ++_workers;
        [self launch:task];
    }
}

/// BLIND-WRITE: 需在真机确认 UIKit 期限回调能在系统挂起前完成 .part 的截停与落盘
- (void)requestBackground {
    _requestingBackground = YES;
    const NSUInteger generation = ++_backgroundGeneration;
    __weak MFDownloadEngine *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong MFDownloadEngine *strongSelf = weakSelf;
        if (!strongSelf) return;
        UIApplication *app = UIApplication.sharedApplication;
        UIBackgroundTaskIdentifier identifier = [app beginBackgroundTaskWithName:@"MusicFree Downloads" expirationHandler:^{
            __strong MFDownloadEngine *engine = weakSelf;
            if (!engine) return;
            __block UIBackgroundTaskIdentifier expired = UIBackgroundTaskInvalid;
            dispatch_sync(engine->_queue, ^{ expired = [engine expireBackground:generation]; });
            if (expired != UIBackgroundTaskInvalid) [app endBackgroundTask:expired];
        }];
        dispatch_async(strongSelf->_queue, ^{
            if (generation != strongSelf->_backgroundGeneration) {
                if (identifier != UIBackgroundTaskInvalid) {
                    dispatch_async(dispatch_get_main_queue(), ^{ [app endBackgroundTask:identifier]; });
                }
                return;
            }
            strongSelf->_requestingBackground = NO;
            strongSelf->_backgroundId = identifier;
            if (identifier == UIBackgroundTaskInvalid) {
                strongSelf->_requestingBackground = YES;
                NSArray *pending = strongSelf->_pending.copy;
                for (MFDownloadTask *task in pending) {
                    if (task.state == State::Pausing) {
                        [strongSelf finishPause:task];
                        continue;
                    }
                    MFDownloadReply reply = task.admissionReply;
                    task.admissionReply = nil;
                    if (task.resuming) {
                        [strongSelf releaseWorker:task];
                        task.state = State::Paused;
                    } else {
                        [strongSelf retire:task];
                    }
                    if (reply) reply(nil, @"systemLimit", @"background task unavailable");
                }
                strongSelf->_requestingBackground = NO;
                return;
            }
            for (MFDownloadTask *task in strongSelf->_pending) [strongSelf acknowledgeStart:task];
            [strongSelf pump];
        });
    });
}

- (UIBackgroundTaskIdentifier)expireBackground:(NSUInteger)generation {
    if (generation != _backgroundGeneration) return UIBackgroundTaskInvalid;
    /// 先标记全部下载，避免暂停一个时 pump 又启动其他任务
    for (MFDownloadTask *task in _tasks.allValues) {
        if (task.state == State::Downloading) task.state = State::Pausing;
    }
    _requestingBackground = YES;
    UIBackgroundTaskIdentifier identifier = _backgroundId;
    _backgroundId = UIBackgroundTaskInvalid;
    for (MFDownloadTask *task in _tasks.allValues) {
        if (task.state == State::Pausing) [self finishPause:task];
        if (task.state == State::Finalizing && task.cover && task.network) {
            [self stopNetwork:task];
            [self finalizeTags:task cover:nil];
        }
    }
    _requestingBackground = NO;
    ++_backgroundGeneration;
    return identifier;
}

- (void)endBackground {
    if (_requestingBackground) return;
    UIBackgroundTaskIdentifier identifier = _backgroundId;
    _backgroundId = UIBackgroundTaskInvalid;
    if (identifier != UIBackgroundTaskInvalid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [UIApplication.sharedApplication endBackgroundTask:identifier];
        });
    }
}

- (void)releaseWorker:(MFDownloadTask *)task {
    [_pending removeObjectIdenticalTo:task];
    if (task.worker) {
        task.worker = NO;
        --_workers;
    }
}

- (void)retire:(MFDownloadTask *)task {
    [self releaseWorker:task];
    for (NSString *path in @[task.part, task.nameReservation ?: task.part, task.committedReservation ?: task.part]) {
        if (_reservedPaths[path] == task) [_reservedPaths removeObjectForKey:path];
    }
    [_tasks removeObjectForKey:task.request.taskId];
}

- (void)finishPause:(MFDownloadTask *)task {
    if (task.state != State::Pausing) return;
    [self acknowledgeStart:task];
    [self stopNetwork:task];
    int error = [self closePart:task flush:YES];
    if (error) {
        [self fail:task code:fileError(error) phase:@"transfer" status:0 retry:NO message:@"could not flush partial file"];
        return;
    }
    [self releaseWorker:task];
    task.state = State::Paused;
    [self emit:MFDownloadEventPaused task:task payload:nil];
    [self pump];
}

#pragma mark - URLSession 与分片

- (void)launch:(MFDownloadTask *)task {
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:task.directory withIntermediateDirectories:YES attributes:nil error:&error]) {
        [self fail:task code:fileError(posixError(error)) phase:@"transfer" status:0 retry:NO message:@"could not create download directory"];
        return;
    }
    NSMutableURLRequest *request = httpRequest(httpURL(task.request.url), task.request.headers, 30);
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    if (task.startOffset > 0) {
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-", task.startOffset] forHTTPHeaderField:@"Range"];
    }
    [self send:request task:task];
}

- (void)send:(NSURLRequest *)request task:(MFDownloadTask *)task {
    NSURLSessionDataTask *network = [_session dataTaskWithRequest:request];
    task.network = network;
    _network[@(network.taskIdentifier)] = task;
    [network resume];
}

- (void)stopNetwork:(MFDownloadTask *)task {
    if (!task.network) return;
    [_network removeObjectForKey:@(task.network.taskIdentifier)];
    [task.network cancel];
    task.network = nil;
}

- (int)closePart:(MFDownloadTask *)task flush:(BOOL)flush {
    if (task.fd < 0) return 0;
    int fd = task.fd;
    task.fd = -1;
    int result = flush && fsync(fd) != 0 ? errno : 0;
    if (close(fd) != 0 && !result) result = errno;
    return result;
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)network
didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    MFDownloadTask *task = _network[@(network.taskIdentifier)];
    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
    NSInteger status = http.statusCode;
    long long length = response.expectedContentLength;
    if (task.cover) {
        BOOL accepted = status >= 200 && status < 300 && length <= static_cast<long long>(MaxCoverBytes);
        completion(accepted ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
        if (!accepted) {
            [self stopNetwork:task];
            [self finalizeTags:task cover:nil];
        }
        return;
    }
    if (!task || task.state != State::Downloading) {
        completion(NSURLSessionResponseCancel);
        return;
    }
    if (!http) {
        completion(NSURLSessionResponseCancel);
        [self fail:task code:@"network" phase:@"transfer" status:0 retry:YES message:@"empty response"];
        return;
    }
    NSArray<NSString *> *range = rangeParts([http valueForHTTPHeaderField:@"Content-Range"]);
    task.contentType = [http valueForHTTPHeaderField:@"Content-Type"];
    if (status == 416 && task.startOffset > 0 && [trim(range.firstObject) isEqual:@"*"] &&
        parseLength(range.lastObject) == task.startOffset && fileSize(task.part) == task.startOffset) {
        task.total = task.startOffset;
        completion(NSURLSessionResponseCancel);
        [self stopNetwork:task];
        [self beginFinalizing:task];
        return;
    }
    if (status < 200 || status >= 300) {
        completion(NSURLSessionResponseCancel);
        BOOL retry = status == 408 || status == 429 || (status >= 500 && status <= 599);
        NSString *message = status == 416 ? @"range not satisfiable" : [NSString stringWithFormat:@"HTTP %ld", (long)status];
        [self fail:task code:@"http" phase:@"connect" status:status retry:retry message:message];
        return;
    }
    BOOL resumed = status == 206;
    task.total = length;
    if (resumed) {
        NSArray<NSString *> *bounds = [range.firstObject componentsSeparatedByString:@"-"];
        long long start = parseLength(bounds.firstObject);
        long long end = parseLength(bounds.lastObject);
        BOOL unknownTotal = [trim(range.lastObject) isEqual:@"*"];
        long long total = parseLength(range.lastObject);
        NSString *encoding = [http valueForHTTPHeaderField:@"Content-Encoding"];
        if (bounds.count != 2 || start != task.startOffset || end < start ||
            (!unknownTotal && total <= end) || (encoding.length && ![encoding.lowercaseString isEqual:@"identity"]) ||
            (length >= 0 && (end - start == LLONG_MAX || end - start + 1 != length || start > LLONG_MAX - length))) {
            completion(NSURLSessionResponseCancel);
            [self fail:task code:@"http" phase:@"connect" status:206 retry:NO message:@"range mismatch"];
            return;
        }
        task.total = unknownTotal ? (length >= 0 ? start + length : -1) : total;
    }
    NSString *disposition = resumed ? @"resumed" : (task.startOffset > 0 ? @"restarted" : @"fresh");
    [self emit:MFDownloadEventBegin task:task payload:@{@"disposition": disposition, @"totalBytes": @(task.total)}];
    task.fd = open(task.part.fileSystemRepresentation, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    struct stat st;
    int error = task.fd < 0 ? errno : 0;
    if (!error && fstat(task.fd, &st) != 0) error = errno;
    if (!error && (!S_ISREG(st.st_mode) || (resumed && st.st_size != task.startOffset))) error = EIO;
    if (!error && (resumed ? lseek(task.fd, task.startOffset, SEEK_SET) < 0 : ftruncate(task.fd, 0) != 0)) error = errno;
    if (error) {
        completion(NSURLSessionResponseCancel);
        [self fail:task code:fileError(error) phase:@"transfer" status:0 retry:NO message:@"could not open partial file"];
        return;
    }
    if (!resumed) task.downloaded = 0;
    completion(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)network didReceiveData:(NSData *)data {
    MFDownloadTask *task = _network[@(network.taskIdentifier)];
    if (task.cover) {
        if (data.length > MaxCoverBytes - task.cover.length) {
            [self stopNetwork:task];
            [self finalizeTags:task cover:nil];
        } else {
            [task.cover appendData:data];
        }
        return;
    }
    if (!task || task.state != State::Downloading || task.fd < 0) return;
    if (task.total >= 0 && data.length > static_cast<unsigned long long>(task.total - task.downloaded)) {
        [self fail:task code:@"network" phase:@"transfer" status:0 retry:YES message:@"response exceeds declared length"];
        return;
    }
    const uint8_t *bytes = static_cast<const uint8_t *>(data.bytes);
    NSUInteger count = data.length;
    while (count) {
        ssize_t written = write(task.fd, bytes, count);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) {
            int error = written < 0 ? errno : EIO;
            [self fail:task code:fileError(error) phase:@"transfer" status:0 retry:NO message:@"could not write partial file"];
            return;
        }
        bytes += written;
        count -= written;
        task.downloaded += written;
    }
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - task.lastProgress >= _progressInterval) [self progress:task];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)network didCompleteWithError:(NSError *)error {
    NSNumber *key = @(network.taskIdentifier);
    MFDownloadTask *task = _network[key];
    if (!task) return;
    [_network removeObjectForKey:key];
    task.network = nil;
    if (task.cover) {
        [self finalizeTags:task cover:error ? nil : task.cover];
        return;
    }
    if (task.state == State::Pausing) {
        [self finishPause:task];
        return;
    }
    int flushError = [self closePart:task flush:YES];
    if (flushError) {
        [self fail:task code:fileError(flushError) phase:@"transfer" status:0 retry:NO message:@"could not flush partial file"];
    } else if (error) {
        [self fail:task code:@"network" phase:@"transfer" status:0 retry:retryableNetwork(error)
            message:[NSString stringWithFormat:@"URLSession error %ld", (long)error.code]];
    } else if (!task.downloaded || (task.total >= 0 && task.downloaded != task.total)) {
        [self fail:task code:@"network" phase:@"transfer" status:0 retry:YES message:task.downloaded ? @"incomplete" : @"empty response"];
    } else {
        [self beginFinalizing:task];
    }
}

#pragma mark - 发布与回执

- (void)beginFinalizing:(MFDownloadTask *)task {
    task.state = State::Finalizing;
    [self emit:MFDownloadEventFinalizing task:task payload:nil];
    NSString *ext = MFSniffAudioContainer(task.part);
    if (ext && !ext.length) {
        removePart(task.part);
        [self fail:task code:@"notAudio" phase:@"finalize" status:0 retry:NO message:@"server returned non-audio content"];
        return;
    }
    task.extension = ext ?: MFDownloadExtension(task.contentType, task.request.url);
    task.finalPath = [self commit:task];
    if (!task.finalPath) return;
    if (!task.request.tags) {
        [self complete:task tagged:YES];
        return;
    }
    struct stat original;
    if (lstat(task.finalPath.fileSystemRepresentation, &original) != 0 || !S_ISREG(original.st_mode)) {
        [self complete:task tagged:NO];
        return;
    }
    task.publishedStat = original;
    if (NSURL *coverURL = httpURL(task.request.tags.coverURL)) {
        task.cover = [NSMutableData data];
        [self send:httpRequest(coverURL, task.request.tags.coverHeaders, 30) task:task];
        return;
    }
    [self finalizeTags:task cover:nil];
}

- (NSString *)commit:(MFDownloadTask *)task {
    NSString *strategy = task.request.conflictStrategy ?: @"fail";
    BOOL numbered = [strategy isEqual:@"rename"];
    BOOL overwrite = [strategy isEqual:@"overwrite"];
    for (NSUInteger index = 0; index <= (numbered ? MaxRenameSuffix : 0); ++index) {
        NSString *base = index ? [NSString stringWithFormat:@"%@ (%lu)", task.request.finalName, (unsigned long)index]
                               : task.request.finalName;
        NSString *key = [task.directory stringByAppendingPathComponent:base];
        if (numbered && _reservedPaths[key]) continue;
        NSString *candidate = [key stringByAppendingPathExtension:task.extension];
        if (_reservedPaths[candidate] && _reservedPaths[candidate] != task) continue;
        /// Darwin 提供单步 no-replace，避免创建零字节占位
        int result = overwrite ? rename(task.part.fileSystemRepresentation, candidate.fileSystemRepresentation)
                               : renamex_np(task.part.fileSystemRepresentation, candidate.fileSystemRepresentation, RENAME_EXCL);
        if (result == 0) {
            _reservedPaths[key] = task;
            task.committedReservation = key;
            return candidate;
        }
        int error = errno;
        if (error == EEXIST && !overwrite) continue;
        [self fail:task code:fileError(error) phase:@"publish" status:0 retry:NO message:@"could not publish file"];
        return nil;
    }
    removePart(task.part);
    [self fail:task code:@"targetExists" phase:@"publish" status:0 retry:NO
           message:numbered ? @"rename suffix exhausted" : @"target exists"];
    return nil;
}

- (void)finalizeTags:(MFDownloadTask *)task cover:(NSData *)cover {
    task.cover = nil;
    NSString *path = task.finalPath;
    MFDownloadTags *patch = task.request.tags;
    const struct stat original = task.publishedStat;
    __weak MFDownloadEngine *weakSelf = self;
    dispatch_async(_tagsQueue, ^{
        @autoreleasepool {
            BOOL tagged = writeTags(path, patch, cover, original);
            __strong MFDownloadEngine *strongSelf = weakSelf;
            if (!strongSelf) return;
            dispatch_async(strongSelf->_queue, ^{ [strongSelf complete:task tagged:tagged]; });
        }
    });
}

- (void)complete:(MFDownloadTask *)task tagged:(BOOL)tagged {
    NSDictionary *receipt = @{
        @"taskId": task.request.taskId, @"contentKey": task.request.contentKey,
        @"path": task.finalPath, @"extension": task.extension, @"sizeBytes": @(fileSize(task.finalPath)), @"taggedOk": @(tagged),
    };
    [_receipts write:receipt];
    [self retire:task];
    [self progress:task];
    [self emit:MFDownloadEventComplete task:task payload:receipt];
    [self pump];
}

- (void)fail:(MFDownloadTask *)task code:(NSString *)code phase:(NSString *)phase status:(NSInteger)status
        retry:(BOOL)retry message:(NSString *)message {
    [self stopNetwork:task];
    [self closePart:task flush:NO];
    BOOL retained = fileSize(task.part) > 0;
    [self retire:task];
    [self progress:task];
    [self emit:MFDownloadEventError task:task payload:@{
        @"code": code, @"phase": phase, @"httpStatus": @(status),
        @"retryable": @(retry), @"partialRetained": @(retained), @"message": message,
    }];
    [self pump];
}

- (void)progress:(MFDownloadTask *)task {
    task.lastProgress = NSProcessInfo.processInfo.systemUptime;
    [self emit:MFDownloadEventProgress task:task payload:@{
        @"downloadedBytes": @(task.downloaded), @"totalBytes": @(task.total),
    }];
}

- (void)emit:(MFDownloadEvent)event task:(MFDownloadTask *)task payload:(NSDictionary *)payload {
    if (!_owner || !_emit) return;
    NSMutableDictionary *data = payload ? payload.mutableCopy : [NSMutableDictionary dictionary];
    data[@"taskId"] = task.request.taskId;
    data[@"attemptId"] = @(task.request.attemptId);
    @try {
        try { _emit(event, data); } catch (...) {}
    } @catch (NSException *) {}
}

@end
