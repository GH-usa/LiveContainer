#import <Foundation/Foundation.h>

extern int extract(NSString* fileToExtract, NSString* extractionPath, NSProgress* progress);

/* The bundle identifier of the app inside an IPA, read from
 * Payload/<App>.app/Info.plist without unpacking anything, or
 * nil when the archive has no such entry or it doesn't parse.
 * Lets an update's progress sit on the installed app's icon
 * from the first moment instead of a placeholder (2.0.0.47). */
extern NSString* _Nullable ipaBundleIdentifier(NSString* ipaPath);
