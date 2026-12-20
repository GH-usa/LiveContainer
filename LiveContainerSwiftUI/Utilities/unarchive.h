#import <Foundation/Foundation.h>

extern int extract(NSString* fileToExtract, NSString* extractionPath, NSProgress* progress);

/* The bundle identifier of the app inside an IPA, read from
 * Payload/<App>.app/Info.plist without unpacking anything, or
 * nil when the archive has no such entry or it doesn't parse.
 * Lets an update's progress sit on the installed app's icon
 * from the first moment instead of a placeholder (2.0.0.47). */
extern NSString* _Nullable ipaBundleIdentifier(NSString* ipaPath);

/* Extracts just enough of the app inside an IPA to draw its
 * icon — Payload/<App>.app's Info.plist, Assets.car and the
 * loose PNGs beside them — into destinationPath/<App>.app,
 * and returns that bundle's path, or nil when no app bundle
 * with an Info.plist is in there. Lets a new install show
 * its real icon from the first moment instead of a
 * placeholder tile (2.0.0.49). Entry sizes are capped; a
 * hostile archive can waste a bounded amount of disk in the
 * caller's own temporary folder and nothing else. */
extern NSString* _Nullable ipaPeekBundle(NSString* ipaPath, NSString* destinationPath);
