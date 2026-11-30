#import <AVFoundation/AVFoundation.h>
#import <Flutter/Flutter.h>

NS_ASSUME_NONNULL_BEGIN
@interface CameraBridge : NSObject
+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger NS_SWIFT_NAME(register(with:));
+ (NSArray<NSString *> *)concurrentCameraPair;
+ (nullable AVCaptureDevice *)deviceForTrack:(NSString *)track NS_SWIFT_NAME(device(forTrack:));
@end
NS_ASSUME_NONNULL_END
