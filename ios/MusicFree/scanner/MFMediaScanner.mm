#import "MFMediaScanner.h"
#import "MFLegacyTagText.h"

#include <TagLibEngine/TagEngine.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <limits>
#include <memory>
#include <set>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>
#include <vector>

@implementation MFScanRequest
@end

@interface MFScanJob : NSObject {
@public
    std::atomic_bool canceled;
}
@property (nonatomic, strong, readonly) MFScanRequest *request;
@property (nonatomic, copy, readonly) MFScanEmit emit;
- (instancetype)initWithRequest:(MFScanRequest *)request emit:(MFScanEmit)emit;
@end

@implementation MFScanJob
- (instancetype)initWithRequest:(MFScanRequest *)request emit:(MFScanEmit)emit {
    if (self = [super init]) {
        _request = request;
        _emit = [emit copy];
        canceled.store(false);
    }
    return self;
}
@end

namespace {

/// RFC 1321，MD5 只用于与 Android 保持同一套本地路径身份
void md5Block(std::array<uint32_t, 4> &state, const uint8_t *block) {
    static constexpr uint32_t constants[64] = {
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
        0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
        0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
        0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
        0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
        0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
        0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
    };
    static constexpr int shifts[4][4] = {{7, 12, 17, 22}, {5, 9, 14, 20}, {4, 11, 16, 23}, {6, 10, 15, 21}};
    uint32_t words[16];
    for (size_t i = 0; i < 16; ++i) {
        const uint8_t *p = block + 4 * i;
        words[i] = uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
    }
    auto [a, b, c, d] = state;
    for (unsigned i = 0; i < 64; ++i) {
        uint32_t f;
        unsigned word;
        switch (i / 16) {
            case 0: f = (b & c) | (~b & d); word = i; break;
            case 1: f = (d & b) | (~d & c); word = (5 * i + 1) % 16; break;
            case 2: f = b ^ c ^ d; word = (3 * i + 5) % 16; break;
            default: f = c ^ (b | ~d); word = (7 * i) % 16; break;
        }
        uint32_t next = b + std::rotl(a + f + constants[i] + words[word], shifts[i / 16][i % 4]);
        a = d;
        d = c;
        c = b;
        b = next;
    }
    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
}

NSString *pathID(NSString *path) {
    NSData *utf8 = [path dataUsingEncoding:NSUTF8StringEncoding];
    const auto *bytes = static_cast<const uint8_t *>(utf8.bytes);
    const size_t length = utf8.length;
    std::array<uint32_t, 4> state{0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476};
    size_t offset = 0;
    for (; length - offset >= 64; offset += 64) md5Block(state, bytes + offset);
    const size_t tail = length - offset;
    uint8_t finalBlocks[128] = {};
    if (tail) memcpy(finalBlocks, bytes + offset, tail);
    finalBlocks[tail] = 0x80;
    const size_t padded = tail < 56 ? 64 : 128;
    const uint64_t bits = uint64_t(length) * 8;
    for (unsigned i = 0; i < 8; ++i) finalBlocks[padded - 8 + i] = uint8_t(bits >> (8 * i));
    md5Block(state, finalBlocks);
    if (padded == 128) md5Block(state, finalBlocks + 64);

    constexpr char hex[] = "0123456789abcdef";
    char digest[32];
    size_t digit = 0;
    for (uint32_t word : state) {
        for (unsigned i = 0; i < 4; ++i) {
            uint8_t byte = uint8_t(word >> (8 * i));
            digest[digit++] = hex[byte >> 4];
            digest[digit++] = hex[byte & 0xf];
        }
    }
    return [[NSString alloc] initWithBytes:digest length:sizeof(digest) encoding:NSASCIIStringEncoding];
}

bool active(MFScanJob *job) { return !job->canceled.load(); }

bool below(NSString *path, NSString *directory) {
    if ([directory isEqual:@"/"]) return path.length > 1 && [path hasPrefix:@"/"];
    return [path hasPrefix:[directory stringByAppendingString:@"/"]];
}

bool atOrBelow(NSString *path, NSString *directory) { return [path isEqual:directory] || below(path, directory); }

NSString *canonical(NSString *path, int *error = nullptr) {
    char *resolved = realpath(path.fileSystemRepresentation, nullptr);
    if (!resolved) {
        if (error) *error = errno;
        return nil;
    }
    NSString *result = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    if (error) *error = 0;
    return result;
}

/// 找不到末段时仍按同一父目录身份记录不可信前缀
NSString *canonicalWhenMissing(NSString *path) {
    NSString *standard = path.stringByStandardizingPath;
    NSString *parent = standard;
    NSMutableArray<NSString *> *suffix = [NSMutableArray array];
    while (parent.length) {
        if (NSString *resolved = canonical(parent)) {
            for (NSString *name in suffix.reverseObjectEnumerator) {
                resolved = [resolved stringByAppendingPathComponent:name];
            }
            return resolved;
        }
        NSString *next = parent.stringByDeletingLastPathComponent;
        if ([next isEqual:parent]) break;
        [suffix addObject:parent.lastPathComponent];
        parent = next;
    }
    return standard;
}

struct Candidate {
    NSString *path;
    NSString *folder;
    NSString *name;
    NSString *extension;
    int64_t mtimeMs;
    int64_t sizeBytes;
};

struct WalkEntry {
    NSString *directory;
    NSArray<NSString *> *excluded;
};

struct Enumeration {
    std::vector<Candidate> candidates;
    NSMutableSet<NSString *> *untrusted = [NSMutableSet set];
    NSMutableSet<NSString *> *trustedRoots = [NSMutableSet set];
    NSMutableSet<NSString *> *failedPaths = [NSMutableSet set];
    bool blockedRoot = false;
};

bool permissionError(int error) { return error == EACCES || error == EPERM; }

NSString *extensionOf(NSString *name) {
    NSRange dot = [name rangeOfString:@"." options:NSBackwardsSearch];
    return dot.location == NSNotFound ? @"" : [name substringFromIndex:NSMaxRange(dot)].lowercaseString;
}

NSArray<NSString *> *childrenOf(NSString *path, MFScanJob *job, int &error) {
    auto directory = std::unique_ptr<DIR, decltype(&closedir)>(opendir(path.fileSystemRepresentation), closedir);
    if (!directory) {
        error = errno;
        return nil;
    }
    NSMutableArray<NSString *> *children = [NSMutableArray array];
    while (active(job)) {
        errno = 0;
        struct dirent *entry = readdir(directory.get());
        if (!entry) {
            error = errno;
            return error ? nil : children;
        }
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = [NSFileManager.defaultManager stringWithFileSystemRepresentation:entry->d_name length:strlen(entry->d_name)];
        if (name) [children addObject:name];
    }
    return nil;
}

bool hasReadableParent(NSString *path) {
    NSString *parent = path.stringByDeletingLastPathComponent;
    if (!parent.length || [parent isEqual:path]) return false;
    DIR *dir = opendir(parent.fileSystemRepresentation);
    if (!dir) return false;
    errno = 0;
    bool readable = readdir(dir) != nullptr || errno == 0;
    closedir(dir);
    return readable;
}

int64_t truncateToLong(double value) {
    if (std::isnan(value)) return 0;
    if (value >= static_cast<double>(std::numeric_limits<int64_t>::max())) return std::numeric_limits<int64_t>::max();
    if (value <= static_cast<double>(std::numeric_limits<int64_t>::min())) return std::numeric_limits<int64_t>::min();
    return static_cast<int64_t>(value);
}

Enumeration enumerate(MFScanJob *job) {
    Enumeration result;
    MFScanRequest *request = job.request;
    const int64_t minSize = truncateToLong(request.minSizeBytes);
    NSMutableSet<NSString *> *extensions = [NSMutableSet set];
    for (NSString *extension in request.extensions) [extensions addObject:extension.lowercaseString];
    NSMutableArray<NSString *> *exclusions = [NSMutableArray array];
    for (NSString *path in request.excludedDirs) [exclusions addObject:canonicalWhenMissing(path)];
    NSMutableSet<NSString *> *rootPaths = [NSMutableSet set];
    std::vector<WalkEntry> stack;

    for (NSString *input in request.roots) {
        if (!active(job)) return result;
        int error = 0;
        NSString *path = canonical(input, &error);
        struct stat info;
        bool inspected = path && stat(path.fileSystemRepresentation, &info) == 0;
        if (path && !inspected) error = errno;
        if (inspected && S_ISDIR(info.st_mode)) {
            if ([rootPaths containsObject:path]) continue;
            [rootPaths addObject:path];
            NSMutableArray<NSString *> *underRoot = [NSMutableArray array];
            for (NSString *excluded in exclusions) {
                if (below(excluded, path)) [underRoot addObject:excluded];
            }
            stack.push_back({path, underRoot});
        } else {
            NSString *fallback = path ?: canonicalWhenMissing(input);
            if (error == ENOENT && hasReadableParent(fallback)) {
                [result.trustedRoots addObject:fallback];
            } else {
                [result.untrusted addObject:fallback];
                result.blockedRoot |= permissionError(error);
            }
        }
    }

    std::set<std::pair<dev_t, ino_t>> visitedDirectories;
    NSMutableSet<NSString *> *visitedFiles = [NSMutableSet set];
    while (active(job) && !stack.empty()) {
        @autoreleasepool {
            WalkEntry current = std::move(stack.back());
            stack.pop_back();
            NSString *directory = current.directory;
            bool excluded = false;
            for (NSString *prefix in current.excluded) {
                if (atOrBelow(directory, prefix)) { excluded = true; break; }
            }
            if (excluded) continue;
            bool isRoot = [rootPaths containsObject:directory];
            struct stat dirInfo;
            const int status = stat(directory.fileSystemRepresentation, &dirInfo);
            if (status != 0 || !S_ISDIR(dirInfo.st_mode)) {
                result.blockedRoot |= isRoot && status != 0 && permissionError(errno);
                [result.untrusted addObject:directory];
                continue;
            }
            if (!visitedDirectories.emplace(dirInfo.st_dev, dirInfo.st_ino).second) continue;
            int listError = 0;
            NSArray<NSString *> *children = childrenOf(directory, job, listError);
            if (!active(job)) break;
            if (!children) {
                [result.untrusted addObject:directory];
                result.blockedRoot |= isRoot && permissionError(listError);
                continue;
            }
            if (isRoot) {
                [result.trustedRoots addObject:directory];
            } else {
                bool noMedia = false;
                for (NSString *name in children) {
                    if ([name caseInsensitiveCompare:@".nomedia"] == NSOrderedSame) { noMedia = true; break; }
                }
                if (noMedia) continue;
            }
            for (NSString *name in children) {
                if (!active(job)) break;
                @autoreleasepool {
                    NSString *path = [directory stringByAppendingPathComponent:name];
                    NSString *extension = extensionOf(name);
                    struct stat info;
                    if (stat(path.fileSystemRepresentation, &info) != 0) {
                        if (errno != ENOENT && errno != ENOTDIR) {
                            NSString *untrusted = canonicalWhenMissing(path);
                            [result.untrusted addObject:untrusted];
                            if ([extensions containsObject:extension]) [result.failedPaths addObject:untrusted];
                        }
                        continue;
                    }
                    if (S_ISDIR(info.st_mode)) {
                        NSString *resolved = canonical(path);
                        if (resolved) stack.push_back({resolved, current.excluded});
                        else [result.untrusted addObject:canonicalWhenMissing(path)];
                        continue;
                    }
                    if (!S_ISREG(info.st_mode) || info.st_size < minSize || ![extensions containsObject:extension]) continue;
                    NSString *resolved = canonical(path);
                    if (!resolved) {
                        [result.untrusted addObject:canonicalWhenMissing(path)];
                        continue;
                    }
                    if ([visitedFiles containsObject:resolved]) continue;
                    [visitedFiles addObject:resolved];
                    const int64_t mtime = int64_t(info.st_mtimespec.tv_sec) * 1000 + info.st_mtimespec.tv_nsec / 1000000;
                    result.candidates.push_back({resolved, directory, name, extension, mtime, info.st_size});
                }
            }
        }
    }
    return result;
}

bool isUntrusted(NSString *path, const Enumeration &result) {
    NSUInteger deepest = 0;
    for (NSString *prefix in result.untrusted) {
        if (atOrBelow(path, prefix)) deepest = std::max(deepest, prefix.length);
    }
    if (!deepest) return false;
    for (NSString *root in result.trustedRoots) {
        if (root.length > deepest && atOrBelow(path, root)) return false;
    }
    return true;
}

NSDictionary<NSString *, NSString *> *fingerprints(NSString *json) {
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    id object = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![object isKindOfClass:NSDictionary.class]) return @{};
    for (id value in [object allValues]) {
        if (![value isKindOfClass:NSString.class]) return @{};
    }
    return object;
}

namespace tags = musicfree::tags;

NSString *field(const tags::TagSnapshot &tag, const char *key) {
    auto entry = tag.fields.find(key);
    if (entry == tag.fields.end() || entry->second.empty()) return @"";
    const auto &text = entry->second.front();
    return [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding] ?: @"";
}

NSString *nameStem(NSString *name) {
    NSRange dot = [name rangeOfString:@"." options:NSBackwardsSearch];
    return dot.location == NSNotFound ? name : [name substringToIndex:dot.location];
}

NSDictionary *fileRecord(const Candidate &file, const tags::TagSnapshot &tag, NSString *charset) {
    /// 非 ID3 容器的正确 UTF-8 标签与身份 JSON 都不做乱码修复
    NSString *encoding = [file.extension isEqual:@"mp3"] ? charset : @"";
    NSString *title = MFRepairLegacyTagText(field(tag, "TITLE"), encoding);
    NSString *artist = MFRepairLegacyTagText(field(tag, "ARTIST"), encoding);
    NSString *albumArtist = MFRepairLegacyTagText(field(tag, "ALBUMARTIST"), encoding);
    return @{
        @"id": pathID(file.path), @"path": file.path,
        @"title": title.length ? title : nameStem(file.name),
        @"artist": artist, @"album": MFRepairLegacyTagText(field(tag, "ALBUM"), encoding),
        @"albumArtist": albumArtist.length ? albumArtist : artist,
        @"durationMs": @(tag.audio.durationMs), @"sizeBytes": @(file.sizeBytes), @"mtimeMs": @(file.mtimeMs),
        @"folderPath": file.folder, @"extension": file.extension,
        @"hasCoverArt": @(tag.hasCoverArt), @"mfMusicItem": field(tag, "MF_MUSICITEM"),
    };
}

struct ScanRead {
    NSDictionary *item = nil;
    bool tagsRead = false;
    bool failed = false;
};

ScanRead readCandidate(const Candidate &file, NSString *charset, int64_t minDuration) {
    int fd = open(file.path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return {.failed = true};
    struct stat info;
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode)) {
        close(fd);
        return {.failed = true};
    }
    try {
        /// TagEngine 接管 fd，调用后的任何路径都不再 close
        tags::ReadResult read = tags::readTags(fd);
        if (read.err == tags::ErrorCode::Unsupported) return {.item = fileRecord(file, {}, charset)};
        if (read.err != tags::ErrorCode::Ok) return {.failed = true};
        int64_t duration = read.snapshot.audio.durationMs;
        if (duration > 0 && duration < minDuration) return {.tagsRead = true};
        return {.item = fileRecord(file, read.snapshot, charset), .tagsRead = true};
    } catch (...) {
        return {.failed = true};
    }
}

NSOperationQueue *tagReaders() {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.name = @"fun.upup.musicfree.scanner.tags";
        queue.qualityOfService = NSQualityOfServiceUtility;
        queue.maxConcurrentOperationCount = std::clamp(NSProcessInfo.processInfo.activeProcessorCount, NSUInteger(3), NSUInteger(6));
    });
    return queue;
}

struct ReadBatch {
    explicit ReadBatch(std::vector<Candidate> input)
        : files(std::move(input)), results(files.size()) {}

    std::vector<Candidate> files;
    std::vector<ScanRead> results;
    std::atomic_size_t next{0};
};

bool readBatch(MFScanJob *job, std::shared_ptr<ReadBatch> batch, int64_t minDuration) {
    NSOperationQueue *queue = tagReaders();
    const NSUInteger workers = std::min(batch->files.size(), size_t(queue.maxConcurrentOperationCount));
    NSString *charset = job.request.legacyTagCharset;
    dispatch_group_t done = dispatch_group_create();
    for (NSUInteger worker = 0; worker < workers; ++worker) {
        dispatch_group_enter(done);
        /// 每条 reader lane 按需取文件，旧代次取消后不会留下整批待执行操作
        [queue addOperationWithBlock:^{
            @try {
                while (active(job)) {
                    size_t index = batch->next.fetch_add(1);
                    if (index >= batch->files.size()) break;
                    @autoreleasepool {
                        @try {
                            batch->results[index] = readCandidate(batch->files[index], charset, minDuration);
                        } @catch (NSException *) {
                            batch->results[index].failed = true;
                        }
                    }
                }
            } @finally {
                dispatch_group_leave(done);
            }
        }];
    }

    /// TagLib 单次调用不能中断；取消时枚举线程不用等已进入 TagLib 的调用
    while (active(job)) {
        if (dispatch_group_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC)) == 0) return active(job);
    }
    return false;
}

} // namespace

@implementation MFMediaScanner {
    dispatch_queue_t _scanQueue;
    NSRecursiveLock *_generationLock;
    MFScanJob *_current;
    BOOL _invalidated;
}

- (instancetype)init {
    if (self = [super init]) {
        _scanQueue = dispatch_queue_create("fun.upup.musicfree.scanner",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        _generationLock = [NSRecursiveLock new];
    }
    return self;
}

- (void)startScan:(MFScanRequest *)request emit:(MFScanEmit)emit {
    MFScanJob *job = [[MFScanJob alloc] initWithRequest:request emit:emit];
    [_generationLock lock];
    if (_invalidated) {
        [_generationLock unlock];
        return;
    }
    if (_current) _current->canceled.store(true);
    _current = job;
    [_generationLock unlock];

    __weak MFMediaScanner *weakSelf = self;
    dispatch_async(_scanQueue, ^{
        __strong MFMediaScanner *strongSelf = weakSelf;
        if (!strongSelf || !active(job)) return;
        @autoreleasepool {
            @try {
                try { [strongSelf runScan:job]; }
                catch (...) { [strongSelf errorForJob:job code:@"E_UNKNOWN" message:@"scan failed"]; }
            } @catch (NSException *) {
                [strongSelf errorForJob:job code:@"E_UNKNOWN" message:@"scan failed"];
            }
        }
    });
}

- (void)cancelScan:(double)scanId {
    [_generationLock lock];
    if (_current && _current.request.scanId == scanId) {
        _current->canceled.store(true);
        _current = nil;
    }
    [_generationLock unlock];
}

- (void)invalidate {
    [_generationLock lock];
    _invalidated = YES;
    if (_current) _current->canceled.store(true);
    _current = nil;
    [_generationLock unlock];
}

- (void)runScan:(MFScanJob *)job {
    MFScanRequest *request = job.request;
    if (!request.roots.count) {
        [self errorForJob:job code:@"E_IO" message:@"no scan roots"];
        return;
    }
    NSDictionary<NSString *, NSString *> *known = fingerprints(request.knownFingerprintsJson);
    Enumeration inventory = enumerate(job);
    if (!active(job)) return;
    if (inventory.blockedRoot && !inventory.trustedRoots.count) {
        [self errorForJob:job code:@"E_PERMISSION" message:@"scan roots are inaccessible"];
        return;
    }

    std::vector<Candidate> toRead;
    NSMutableSet<NSString *> *retained = [NSMutableSet set];
    NSUInteger reused = 0;
    for (const Candidate &candidate : inventory.candidates) {
        if (!active(job)) return;
        @autoreleasepool {
            NSString *prior = known[candidate.path];
            if (prior && [prior isEqual:[NSString stringWithFormat:@"%lld:%lld",
                                         (long long)candidate.mtimeMs, (long long)candidate.sizeBytes]]) {
                ++reused;
                [retained addObject:candidate.path];
            } else {
                toRead.push_back(candidate);
            }
        }
    }

    NSUInteger tagsRead = 0;
    const size_t batchSize = size_t(std::clamp(truncateToLong(request.batchSize), int64_t(1), int64_t(500)));
    const int64_t minDuration = truncateToLong(request.minDurationSec * 1000);
    const size_t total = toRead.size();
    for (size_t first = 0; first < total;) {
        if (!active(job)) return;
        @autoreleasepool {
            size_t end = std::min(first + batchSize, total);
            auto batch = std::make_shared<ReadBatch>(std::vector<Candidate>(toRead.begin() + first, toRead.begin() + end));
            if (!readBatch(job, batch, minDuration)) return;
            NSMutableArray *items = [NSMutableArray array];
            for (size_t i = 0; i < batch->files.size(); ++i) {
                const Candidate &file = batch->files[i];
                const ScanRead &read = batch->results[i];
                if (read.tagsRead) ++tagsRead;
                if (read.failed) [inventory.failedPaths addObject:file.path];
                if (read.item) {
                    [retained addObject:file.path];
                    [items addObject:read.item];
                }
            }
            [self deliver:MFScanProgress job:job payload:@{
                @"scanId": @(request.scanId), @"batch": items, @"processed": @(end), @"total": @(total),
                @"currentPath": batch->files.back().folder,
            }];
            first = end;
        }
    }

    NSMutableArray *removed = [NSMutableArray array];
    for (NSString *path in known) {
        if (!active(job)) return;
        @autoreleasepool {
            if (![retained containsObject:path] && ![inventory.failedPaths containsObject:path] && !isUntrusted(path, inventory)) {
                [removed addObject:path];
            }
        }
    }
    [self deliver:MFScanComplete job:job payload:@{
        @"scanId": @(request.scanId), @"removedPaths": removed, @"failedPaths": inventory.failedPaths.allObjects,
        @"tagsRead": @(tagsRead), @"reused": @(reused),
    }];
}

- (void)errorForJob:(MFScanJob *)job code:(NSString *)code message:(NSString *)message {
    [self deliver:MFScanError job:job payload:@{@"scanId": @(job.request.scanId), @"code": code, @"message": message}];
}

/// BLIND-WRITE: 真机核对主线程投递和 React Native 桥销毁时的事件顺序
- (void)deliver:(MFScanEvent)event job:(MFScanJob *)job payload:(NSDictionary *)payload {
    __weak MFMediaScanner *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong MFMediaScanner *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf->_generationLock lock];
        @try {
            if (strongSelf->_current == job && active(job)) {
                if (event != MFScanProgress) strongSelf->_current = nil;
                job.emit(event, payload);
            }
        } @finally {
            [strongSelf->_generationLock unlock];
        }
    });
}

@end
