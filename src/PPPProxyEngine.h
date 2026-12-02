#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Objective-C level proxy injection.
 *
 * Swizzles NSURLSessionConfiguration factories / getter / setter and the
 * NSURLSession factory methods so that every session created by the host app
 * picks up our connectionProxyDictionary. Also rebinds
 * CFNetworkCopySystemProxySettings for libraries that consult CFNetwork
 * directly instead of NSURLSession.
 */
@interface PPPProxyEngine : NSObject

+ (void)install;
+ (void)applyProxyToConfiguration:(NSURLSessionConfiguration *)configuration;

@end

NS_ASSUME_NONNULL_END
