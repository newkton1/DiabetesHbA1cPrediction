#import <Foundation/Foundation.h>

#if __has_attribute(swift_private)
#define AC_SWIFT_PRIVATE __attribute__((swift_private))
#else
#define AC_SWIFT_PRIVATE
#endif

/// The "AppIconImage" asset catalog image resource.
static NSString * const ACImageNameAppIconImage AC_SWIFT_PRIVATE = @"AppIconImage";

/// The "PaywallBackground" asset catalog image resource.
static NSString * const ACImageNamePaywallBackground AC_SWIFT_PRIVATE = @"PaywallBackground";

#undef AC_SWIFT_PRIVATE
