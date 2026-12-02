#import <Foundation/Foundation.h>

#ifndef PPPLog_h
#define PPPLog_h

// Unified log prefix so you can filter the device console:
//   log stream --predicate 'eventMessage CONTAINS "[PerAppProxy]"'
#define PPPLog(fmt, ...) NSLog((@"[PerAppProxy] " fmt), ##__VA_ARGS__)

#endif /* PPPLog_h */
