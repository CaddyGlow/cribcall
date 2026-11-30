#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface JournalEncoder : NSObject
- (nullable NSArray<NSDictionary *> *)faces:(NSData *)image
                                 enrollment:(BOOL)enrollment
                                      error:(NSError **)error;
- (nullable NSArray<NSNumber *> *)voice:(NSData *)pcm error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END
