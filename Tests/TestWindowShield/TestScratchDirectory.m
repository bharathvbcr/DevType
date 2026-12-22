#import "TestWindowShield.h"

#import <objc/runtime.h>
#include <dirent.h>
#include <errno.h>
#include <fts.h>
#include <removefile.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// MARK: - Private temporary directory per test process
//
// Tests and the default stores (`SupportDirectory.testDirectory`) build their scratch folders under
// `FileManager.default.temporaryDirectory`. Nothing removed the default-store root, many tests have
// no teardown, and some folders come back after teardown because a store finishes a write late.
// Under `--parallel` every test class is its own process, so one run left hundreds of folders, some
// of them hundreds of megabytes. Here each process gets its own temporary directory, and that one
// directory is removed when the process exits, whatever the tests put in it.
//
// `NSTemporaryDirectory()` is a C function and is not redirected, so tests must not use it;
// TestScratchDirectoryTests fails if one does. Do not "fix" that with libc's private
// `_set_user_dir_suffix`: macOS marks the directory it makes as SIP-protected, and then nobody,
// this hook included, can delete it.
//
// `DEVTYPE_TEST_SHARED_TMP=1` keeps the shared directory, to look at what a test left behind.

static const char *const kDTScratchPrefix = "devtype-test-scratch.";

/// Resolved once at install, so the exit handler deletes exactly this path and computes nothing.
static char gScratchPath[PATH_MAX];
static pid_t gScratchOwner;

/// The owning pid when `name` is exactly `devtype-test-scratch.<pid>.<8 hex digits>`, otherwise -1. The
/// whole name has to match: a `DevType-tests-<UUID>` folder can start with digits too.
static pid_t DTScratchOwnerFromName(const char *name) {
    const size_t prefixLength = strlen(kDTScratchPrefix);
    if (strncmp(name, kDTScratchPrefix, prefixLength) != 0) {
        return -1;
    }
    const char *digits = name + prefixLength;
    const size_t digitCount = strspn(digits, "0123456789");
    if (digitCount == 0 || digitCount > 9 || digits[digitCount] != '.') {
        return -1;
    }
    const char *token = digits + digitCount + 1;
    if (strlen(token) != 8 || strspn(token, "0123456789abcdef") != 8) {
        return -1;
    }
    const long pid = strtol(digits, NULL, 10);
    return pid > 1 ? (pid_t)pid : -1;
}

/// Makes a tree deletable: a test may leave a folder read-only or a file locked on purpose.
static void DTUnlockTree(char *path) {
    char *roots[] = {path, NULL};
    FTS *tree = fts_open(roots, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (tree == NULL) {
        return;
    }
    FTSENT *entry;
    while ((entry = fts_read(tree)) != NULL) {
        if (entry->fts_info == FTS_DP || entry->fts_statp == NULL) {
            continue;
        }
        if ((entry->fts_statp->st_flags & (UF_IMMUTABLE | UF_APPEND)) != 0) {
            lchflags(entry->fts_accpath, 0);
        }
        if (entry->fts_info == FTS_D) {
            chmod(entry->fts_accpath, S_IRWXU);
        }
    }
    fts_close(tree);
}

/// Removes `path` without following symlinks. Retries a few times, since a background write can
/// add a file while the tree is being removed. What still survives is left to the next run's sweep.
static void DTRemoveTree(const char *path) {
    char target[PATH_MAX];
    if (strlcpy(target, path, sizeof(target)) >= sizeof(target)) {
        return;
    }
    for (int attempt = 0; attempt < 4; attempt++) {
        if (removefile(target, NULL, REMOVEFILE_RECURSIVE) == 0 || errno == ENOENT) {
            struct stat info;
            if (lstat(target, &info) != 0) {
                return;
            }
        }
        DTUnlockTree(target);
    }
}

void DTRemoveStaleTestScratch(NSString *parent) {
    // Plain readdir: the temporary directory can hold thousands of entries, and every test process
    // comes through here.
    DIR *handle = opendir(parent.fileSystemRepresentation);
    if (handle == NULL) {
        return;
    }
    NSMutableArray<NSString *> *stale = [NSMutableArray new];
    NSString *own = DTTestScratchDirectory().lastPathComponent;
    struct dirent *entry;
    while ((entry = readdir(handle)) != NULL) {
        const pid_t owner = DTScratchOwnerFromName(entry->d_name);
        if (owner < 0) {
            continue; // not a directory this hook made
        }
        NSString *name = @(entry->d_name);
        if (owner == getpid()) {
            if ([name isEqualToString:own]) {
                continue;
            }
            // An earlier process that had this pid: its random part differs from ours.
        } else if (kill(owner, 0) == 0 || errno != ESRCH) {
            continue; // its process still exists
        }
        [stale addObject:name];
    }
    closedir(handle);
    for (NSString *name in stale) {
        DTRemoveTree([parent stringByAppendingPathComponent:name].fileSystemRepresentation);
    }
}

/// Each test bundle links its own copy of this file; this selector is how every copy agrees,
/// process-wide, on the one scratch directory.
static SEL DTScratchSelector(void) {
    return sel_registerName("dt_testScratchDirectory");
}

NSString *DTTestScratchDirectory(void) {
    Method method = class_getClassMethod([NSFileManager class], DTScratchSelector());
    if (method == NULL) {
        return nil;
    }
    return ((NSString *(*)(id, SEL))method_getImplementation(method))([NSFileManager class], DTScratchSelector());
}

static void DTRemoveOwnScratch(void) {
    if (getpid() == gScratchOwner) { // a forked child must not delete its parent's files
        DTRemoveTree(gScratchPath);
    }
}

__attribute__((constructor))
static void DTInstallTestScratchDirectory(void) {
    const char *shared = getenv("DEVTYPE_TEST_SHARED_TMP");
    if (shared != NULL && strcmp(shared, "1") == 0) {
        fprintf(stderr, "TestWindowShield: DEVTYPE_TEST_SHARED_TMP=1, test files stay in the shared temporary directory\n");
        return;
    }
    @autoreleasepool {
        if (DTTestScratchDirectory() != nil) {
            return; // another test bundle in this process already installed it
        }

        // On a failure below nothing is redirected: TestScratchDirectoryTests asserts that the
        // private directory is in use, so the suite fails rather than quietly leaking again.
        NSURL *parent = NSFileManager.defaultManager.temporaryDirectory;
        NSString *name = [NSString stringWithFormat:@"%s%d.%08x", kDTScratchPrefix, getpid(), arc4random()];
        NSURL *scratch = [parent URLByAppendingPathComponent:name isDirectory:YES];
        Method temporary = class_getInstanceMethod([NSFileManager class], @selector(temporaryDirectory));
        const char *path = scratch.fileSystemRepresentation;
        if (temporary == NULL || path == NULL || strlcpy(gScratchPath, path, sizeof(gScratchPath)) >= sizeof(gScratchPath)
            || mkdir(gScratchPath, S_IRWXU) != 0) {
            fprintf(stderr, "TestWindowShield: cannot create a private temporary directory; NOT isolated\n");
            return;
        }
        gScratchOwner = getpid();
        atexit(DTRemoveOwnScratch);
        method_setImplementation(temporary, imp_implementationWithBlock(^NSURL *(id _) { return scratch; }));
        NSString *scratchPath = scratch.path;
        class_addMethod(object_getClass([NSFileManager class]), DTScratchSelector(),
                        imp_implementationWithBlock(^NSString *(id _) { return scratchPath; }), "@@:");

        // A run that crashed or was killed never reached its exit handler.
        DTRemoveStaleTestScratch(parent.path);
    }
}
