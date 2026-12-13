#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface RDUpdater : NSObject
- (NSString *)readiness:(NSString *)current;
- (NSString *)begin:(NSDictionary *)request;
- (NSDictionary *)snapshot;
- (BOOL)cancel;
- (BOOL)restart;
@end
NS_ASSUME_NONNULL_END
