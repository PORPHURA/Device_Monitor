#import <Foundation/Foundation.h>

static inline NSString *L(NSString *key) {
    if (!key) return nil;
    return [NSBundle.mainBundle localizedStringForKey:key value:key table:nil];
}
