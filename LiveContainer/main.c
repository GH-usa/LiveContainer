#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <unistd.h>

void* lcShared = 0;

// Preload fuse (2.0.0.6): the queue is consumed before any dlopen, and a
// cross-launch attempt marker makes a blocking/crashing preload target
// one-strike: if the previous launch wrote the marker but never cleared it
// (process died or wedged before the UI or a guest scene became active),
// this launch skips every preload, drops the queue, and tells
// LiveContainerMain (ZC_PRELOAD_FUSED=1) to land on the desktop.
// LCBootstrap clears the marker once the desktop UI loads or a guest
// scene activates (SideStoreHooks clears it on SS scene activation).
static void zcPreloadFuse(const char *home) {
    char queuePath[PATH_MAX];
    char markerPath[PATH_MAX];
    char consumingPath[PATH_MAX];
    snprintf(queuePath, sizeof(queuePath), "%s/Library/preloadLibraries.txt", home);
    snprintf(markerPath, sizeof(markerPath), "%s/Library/preloadAttempted.txt", home);
    snprintf(consumingPath, sizeof(consumingPath), "%s/Library/preloadLibraries.consuming.txt", home);

    FILE *marker = fopen(markerPath, "r");
    if (marker) {
        // Previous launch attempted a preload and never cleared the
        // marker: a preload target wedged the launch. Fuse it.
        fclose(marker);
        remove(markerPath);
        remove(queuePath);
        remove(consumingPath);
        setenv("ZC_PRELOAD_FUSED", "1", 1);
        return;
    }

    // Consume the queue first: rename it away so a blocking dlopen or a
    // process death mid-preload can never replay the same queue.
    if (rename(queuePath, consumingPath) != 0) {
        return; // no queue
    }
    FILE *file = fopen(consumingPath, "r");
    if (!file) {
        remove(consumingPath);
        return;
    }

    // Record the attempt (targets + pid) before loading anything.
    FILE *attempt = fopen(markerPath, "w");
    if (attempt) {
        fprintf(attempt, "pid=%d\n", getpid());
        char line[PATH_MAX];
        long pos = ftell(file);
        while (fgets(line, sizeof(line), file)) {
            fputs(line, attempt);
        }
        fflush(attempt);
        fclose(attempt);
        fseek(file, pos, SEEK_SET);
    }

    char line[PATH_MAX];
    while (fgets(line, sizeof(line), file)) {
        size_t len = strlen(line);
        if (len > 0 && line[len - 1] == '\n') {
            line[len - 1] = '\0';
        }
        if (line[0] == '\0') {
            continue;
        }
        // A failed dlopen is skipped; a blocking one is caught by the
        // marker on the next launch.
        dlopen(line, RTLD_LAZY|RTLD_GLOBAL);
    }

    fclose(file);
    remove(consumingPath);
}

int LiveContainerMainC(int argc, char *argv[], char *envp[]) {
    const char *home = getenv("HOME");

    int (*lcMain)(int argc, char *argv[], char *envp[]) = 0;

    if (!home) {
        abort();
    }
    zcPreloadFuse(home);

loadlc:
    lcShared = dlopen("@executable_path/Frameworks/LiveContainerShared.framework/LiveContainerShared", RTLD_LAZY|RTLD_GLOBAL);
    lcMain = dlsym(lcShared, "LiveContainerMain");
    __attribute__((musttail)) return lcMain(argc, argv, envp);
}

#ifdef DEBUG
int main(int argc, char *argv[], char *envp[]) {

    if(lcShared == NULL) {
        __attribute__((musttail)) return LiveContainerMainC(argc, argv, envp);
    }
    int (*callAppMain)(int argc, char *argv[], char *envp[]) = dlsym(lcShared, "callAppMain");
    __attribute__((musttail)) return callAppMain(argc, argv, envp);

}
#endif
