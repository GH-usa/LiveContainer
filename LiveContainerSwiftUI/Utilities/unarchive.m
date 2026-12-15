#import "unarchive.h"

#include "archive.h"
#include "archive_entry.h"

static int
copy_data(struct archive *ar, struct archive *aw, NSProgress *progress)
{
  int r;
  const void *buff;
  size_t size;
  la_int64_t offset;

  for (;;) {
    r = archive_read_data_block(ar, &buff, &size, &offset);
    if (r == ARCHIVE_EOF)
      return (ARCHIVE_OK);
    if (r < ARCHIVE_OK)
      return (r);
    r = archive_write_data_block(aw, buff, size, offset);
    if (r < ARCHIVE_OK) {
      fprintf(stderr, "%s\n", archive_error_string(aw));
      return (r);
    }
    progress.completedUnitCount += size;
  }
}

int extract(NSString* fileToExtract, NSString* extractionPath, NSProgress* progress)
{
    struct archive *a;
    struct archive *ext;
    struct archive_entry *entry;
    int flags;
    int r;

    /* Select which attributes we want to restore. */
    flags = ARCHIVE_EXTRACT_TIME;
    flags |= ARCHIVE_EXTRACT_PERM;
    flags |= ARCHIVE_EXTRACT_ACL;
    flags |= ARCHIVE_EXTRACT_FFLAGS;

    // Calculate decompressed size
    a = archive_read_new();
    archive_read_support_format_all(a);
    archive_read_support_filter_all(a);
    if ((r = archive_read_open_filename(a, fileToExtract.fileSystemRepresentation, 10240))) {
        archive_read_free(a);
        return 1;
    }
    while ((r = archive_read_next_header(a, &entry)) != ARCHIVE_EOF) {
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(a));
        if (r < ARCHIVE_WARN) {
            archive_read_close(a);
            archive_read_free(a);
            return 1;
        }
        progress.totalUnitCount += archive_entry_size(entry);
    }
    archive_read_close(a);
    archive_read_free(a);

    // Re-open the archive and extract
    a = archive_read_new();
    archive_read_support_format_all(a);
    archive_read_support_filter_all(a);
    if ((r = archive_read_open_filename(a, fileToExtract.fileSystemRepresentation, 10240))) {
        archive_read_free(a);
        return 1;
    }
    ext = archive_write_disk_new();
    archive_write_disk_set_options(ext, flags);
    archive_write_disk_set_standard_lookup(ext);

    while ((r = archive_read_next_header(a, &entry)) != ARCHIVE_EOF) {
        if (r == ARCHIVE_EOF)
            break;
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(a));
        if (r < ARCHIVE_WARN)
            break;
        
        NSString* currentFile = [NSString stringWithUTF8String:archive_entry_pathname(entry)];
        NSString* fullOutputPath = [extractionPath stringByAppendingPathComponent:currentFile];
        //printf("extracting %@ to %@\n", currentFile, fullOutputPath);
        archive_entry_set_pathname(entry, fullOutputPath.fileSystemRepresentation);
        
        r = archive_write_header(ext, entry);
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(ext));
        else if (archive_entry_size(entry) > 0) {
            r = copy_data(a, ext, progress);
            if (r < ARCHIVE_OK)
                fprintf(stderr, "%s\n", archive_error_string(ext));
            if (r < ARCHIVE_WARN)
                break;
        }
        r = archive_write_finish_entry(ext);
        if (r < ARCHIVE_OK)
            fprintf(stderr, "%s\n", archive_error_string(ext));
        if (r < ARCHIVE_WARN)
            break;
    }
    archive_read_close(a);
    archive_read_free(a);
    archive_write_close(ext);
    archive_write_free(ext);
    
    return 0;
}

// Peek the app display name out of an IPA without
// extracting it (Ann 2026-12-15): scan the archive
// directory for Payload/<App>.app/Info.plist, read
// just that entry, and return CFBundleDisplayName /
// CFBundleName / CFBundleExecutable — the same
// fallback order as LCAppInfo.displayName. Returns
// nil when anything is off; callers keep the filename.
NSString* peekAppDisplayName(NSString* ipaPath)
{
    struct archive *a = archive_read_new();
    archive_read_support_format_all(a);
    archive_read_support_filter_all(a);
    if (archive_read_open_filename(a, ipaPath.fileSystemRepresentation, 10240)) {
        archive_read_free(a);
        return nil;
    }
    NSString* result = nil;
    struct archive_entry *entry;
    int r;
    while ((r = archive_read_next_header(a, &entry)) != ARCHIVE_EOF) {
        if (r < ARCHIVE_WARN) break;
        const char* pathname = archive_entry_pathname(entry);
        if (!pathname) continue;
        NSString* path = [NSString stringWithUTF8String:pathname];
        NSArray<NSString*>* parts = path.pathComponents;
        if (parts.count != 3 || ![parts[0] isEqualToString:@"Payload"]
            || ![parts[1] hasSuffix:@".app"]
            || ![parts[2] isEqualToString:@"Info.plist"]) {
            continue;
        }
        la_int64_t size = archive_entry_size(entry);
        if (size <= 0 || size > 4 * 1024 * 1024) break;
        NSMutableData* data = [NSMutableData dataWithLength:(NSUInteger)size];
        // archive_read_data may return short reads;
        // loop until the entry is fully in hand.
        la_ssize_t totalRead = 0;
        while (totalRead < size) {
            la_ssize_t read = archive_read_data(a,
                (char*)data.mutableBytes + totalRead,
                (size_t)(size - totalRead));
            if (read <= 0) break;
            totalRead += read;
        }
        if (totalRead != size) break;
        NSDictionary* plist = [NSPropertyListSerialization
            propertyListWithData:data options:0 format:nil error:nil];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            result = plist[@"CFBundleDisplayName"] ?: plist[@"CFBundleName"]
                ?: plist[@"CFBundleExecutable"];
            if (![result isKindOfClass:[NSString class]] || result.length == 0) {
                result = nil;
            }
        }
        break;
    }
    archive_read_close(a);
    archive_read_free(a);
    return result;
}
