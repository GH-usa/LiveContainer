#import <Foundation/Foundation.h>

// ZC font replacement engine (2.0.0.53).
//
// One engine, two scopes:
//  - Guest: per-app font chosen in the app's settings (guestAppInfo keys
//    ZCFontName / ZCFontFile). Installed from the constructor below when a
//    guest is running.
//  - Host: zContainer's own interface font (shared defaults keys
//    ZCFontHostName / ZCFontHostFile). Installed when the host UI runs.
//
// Safety contract (crash review 2026-12-21): only system font families are
// replaced; every failure falls back to the original font; a guest that
// dies before its scene activates gets the font skipped on the next launch
// until its font setting changes. SideStore and the ZCDroid core guest are
// never touched.

// Validates a font file for import: registers it in this process, reads
// its family name, and reports whether it carries CJK glyphs. Returns NO
// (and an error) when the file cannot be registered as a font.
BOOL ZCFontValidateFile(NSString *path, NSString **outFamily, BOOL *outHasCJK, NSError **error);

// The app-group folder imported font files live in.
NSString *ZCFontLibraryPath(void);

// The host interface font's family (2.0.0.62), registered at launch
// by the constructor below, or nil for the system default. The host
// process installs no font hooks: its SwiftUI applies this family
// through the environment font and text-style mapping, and its UIKit
// controls through appearance proxies, so no replacement object ever
// flows through the host's text layout. Factory hooks remain a
// guest-only mechanism.
NSString *ZCFontHostFamily(void);

// Prepares the crash guard for an intentional apply-and-restart
// (2.0.0.64): records an explicit apply for the chosen host font
// while preserving the accumulated unproven-death count for the
// same configuration, so re-applying a parked font earns exactly
// one probationary launch — a death on it parks the font again
// immediately instead of resetting the count. An empty family
// (default restored) clears the marker.
void ZCFontGuardPrepareApply(NSString *family, NSString *fileName);
