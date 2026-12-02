#import <Foundation/Foundation.h>

#ifndef PPPVersion_h
#define PPPVersion_h

NS_ASSUME_NONNULL_BEGIN

/** Marketing version, e.g. "0.2.0" or "0.2.0-dev.42". */
FOUNDATION_EXPORT NSString *PPPVersionString(void);
/** Build identifier, usually the short git sha, e.g. "a1b2c3d". */
FOUNDATION_EXPORT NSString *PPPBuildString(void);
/** "0.2.0+abc1234" — shown in the panel footer and the first log line. */
FOUNDATION_EXPORT NSString *PPPFullVersionString(void);

/** Visible in the binary via `strings`: "PerAppProxy/0.2.0+abc1234". */
FOUNDATION_EXPORT const char *PPPVersionCString(void) __attribute__((visibility("default")));

NS_ASSUME_NONNULL_END

#endif /* PPPVersion_h */
