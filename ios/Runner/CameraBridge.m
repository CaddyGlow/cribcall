#import "CameraBridge.h"
#import <flutter_webrtc/FlutterWebRTCPlugin.h>
#import <flutter_webrtc/LocalVideoTrack.h>
#import <CoreImage/CoreImage.h>

static FlutterError *CameraError(NSString *reason) {
  return [FlutterError errorWithCode:@"camera" message:reason details:nil];
}

static RTCVideoTrack *LocalTrackForID(NSString *identifier) {
  if (!identifier) return nil;
  RTCMediaStreamTrack *track = [FlutterWebRTCPlugin.sharedSingleton.localTracks[identifier] track];
  return [track isKindOfClass:RTCVideoTrack.class] ? (RTCVideoTrack *)track : nil;
}

// Camera frames usually arrive in NV12. WebRTC may also supply planar I420.
static CVPixelBufferRef CopyPixels(RTCVideoFrame *frame) {
  if ([frame.buffer isKindOfClass:RTCCVPixelBuffer.class]) {
    return CVPixelBufferRetain(((RTCCVPixelBuffer *)frame.buffer).pixelBuffer);
  }
  id<RTCI420Buffer> src = frame.buffer.toI420;
  CVPixelBufferRef buffer = NULL;
  NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
  if (!src || CVPixelBufferCreate(NULL, src.width, src.height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (__bridge CFDictionaryRef)attrs, &buffer) != kCVReturnSuccess) return NULL;
  if (CVPixelBufferLockBaseAddress(buffer, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(buffer);
    return NULL;
  }
  [RTCYUVHelper I420ToNV12:src.dataY srcStrideY:src.strideY srcU:src.dataU srcStrideU:src.strideU
    srcV:src.dataV srcStrideV:src.strideV dstY:CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
    dstStrideY:(int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    dstUV:CVPixelBufferGetBaseAddressOfPlane(buffer, 1) dstStrideUV:(int)CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    width:src.width height:src.height];
  CVPixelBufferUnlockBaseAddress(buffer, 0);
  return buffer;
}

// A camera can be interrupted while the viewer is requesting a journal frame.
@interface TrackSnapshot : NSObject <RTCVideoRenderer>
@property(nonatomic, strong) RTCVideoTrack *track;
@property(nonatomic, copy) FlutterResult reply;
@property(nonatomic) BOOL received;
@end

@implementation TrackSnapshot
- (void)setSize:(CGSize)size {}
- (void)finish:(id)value {
  // All calls to finish run on the main queue.
  if (!self.reply) return;
  [self.track removeRenderer:self];
  FlutterResult reply = self.reply;
  self.reply = nil;
  reply(value);
}
- (void)renderFrame:(RTCVideoFrame *)frame {
  @synchronized (self) {
    if (!frame || self.received) return;
    self.received = YES;
  }
  CVPixelBufferRef pixels = CopyPixels(frame);
  NSData *jpeg = nil;
  if (pixels) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:nil]; });
    CIImage *image = [CIImage imageWithCVPixelBuffer:pixels];
    int orientation = frame.rotation == RTCVideoRotation_90 ? 6 : frame.rotation == RTCVideoRotation_180 ? 3 :
                      frame.rotation == RTCVideoRotation_270 ? 8 : 1;
    image = [image imageByApplyingOrientation:orientation];
    CGFloat scale = MIN(1, 640.0 / MAX(image.extent.size.width, image.extent.size.height));
    image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGImageRef rendered = [context createCGImage:image fromRect:image.extent];
    if (rendered) {
      jpeg = UIImageJPEGRepresentation([UIImage imageWithCGImage:rendered], 0.78);
      CGImageRelease(rendered);
    }
    CVPixelBufferRelease(pixels);
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [self finish:jpeg ? [FlutterStandardTypedData typedDataWithBytes:jpeg] : CameraError(@"Could not encode camera frame.")];
  });
}
@end

@interface TrackRecorder : NSObject <RTCVideoRenderer>
@property(nonatomic, strong) RTCVideoTrack *track;
@property(nonatomic, strong) AVAssetWriter *writer;
@property(nonatomic, strong) AVAssetWriterInput *input;
@property(nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *pixels;
@property(nonatomic) BOOL closed;
@end

@implementation TrackRecorder
- (void)setSize:(CGSize)size {}
- (void)renderFrame:(RTCVideoFrame *)frame {
  @synchronized (self) {
    if (!frame || self.closed) return;
    CVPixelBufferRef pixel = CopyPixels(frame);
    if (!pixel) return;
    CMTime time = CMTimeMake(frame.timeStampNs, 1000000000);
    if (!self.input && self.writer.status == AVAssetWriterStatusUnknown) {
      NSDictionary *settings = @{AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(CVPixelBufferGetWidth(pixel)), AVVideoHeightKey: @(CVPixelBufferGetHeight(pixel))};
      self.input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
      self.input.expectsMediaDataInRealTime = YES;
      self.input.transform = CGAffineTransformMakeRotation(frame.rotation * M_PI / 180.);
      if ([self.writer canAddInput:self.input]) {
        [self.writer addInput:self.input];
        self.pixels = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:self.input
                                                                                       sourcePixelBufferAttributes:nil];
        if ([self.writer startWriting]) [self.writer startSessionAtSourceTime:time];
      }
    }
    if (self.writer.status == AVAssetWriterStatusWriting && self.input.readyForMoreMediaData) {
      [self.pixels appendPixelBuffer:pixel withPresentationTime:time];
    }
    CVPixelBufferRelease(pixel);
  }
}

- (void)finish:(FlutterResult)result {
  [self.track removeRenderer:self];
  @synchronized (self) {
    self.closed = YES;
    if (self.writer.status != AVAssetWriterStatusWriting) {
      result(CameraError(self.writer.error.localizedDescription ?: @"The recording received no video frames."));
      return;
    }
    [self.input markAsFinished];
    [self.writer finishWritingWithCompletionHandler:^{
      dispatch_async(dispatch_get_main_queue(), ^{
        result(self.writer.status == AVAssetWriterStatusCompleted ? nil : CameraError(self.writer.error.localizedDescription));
      });
    }];
  }
}
@end

@interface CameraOutput : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(nonatomic, strong) RTCVideoSource *source;
@property(nonatomic, strong) RTCVideoCapturer *capturer;
@end
@implementation CameraOutput
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
  CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
  if (!pixels) return;
  int64_t timestamp = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample),
                                         1000000000, kCMTimeRoundingMethod_Default).value;
  RTCCVPixelBuffer *buffer = [[RTCCVPixelBuffer alloc] initWithPixelBuffer:pixels];
  RTCVideoFrame *frame = [[RTCVideoFrame alloc] initWithBuffer:buffer rotation:RTCVideoRotation_0 timeStampNs:timestamp];
  [self.source capturer:self.capturer didCaptureVideoFrame:frame];
}
@end

// AVCaptureMultiCamSession requires explicit per-camera input-to-output connections.
@interface CameraPair : NSObject
@property(nonatomic, strong) AVCaptureMultiCamSession *session;
@property(nonatomic, strong) NSMutableArray<CameraOutput *> *outputs;
@property(nonatomic, strong) dispatch_queue_t queue;
@end
@implementation CameraPair
- (instancetype)init {
  if ((self = [super init])) {
    _session = [AVCaptureMultiCamSession new];
    _outputs = [NSMutableArray array];
    _queue = dispatch_queue_create("cribcall.dual-camera", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (BOOL)addDevice:(AVCaptureDevice *)device source:(RTCVideoSource *)source {
  if (!device) return NO;
  AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:NULL];
  AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
  output.alwaysDiscardsLateVideoFrames = YES;
  output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
  if (!input || ![self.session canAddInput:input] || ![self.session canAddOutput:output]) return NO;
  AVCaptureDeviceFormat *chosen = nil;
  for (AVCaptureDeviceFormat *format in device.formats) {
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    if (!format.multiCamSupported || size.width < 640 || size.height < 480) continue;
    BOOL rateOK = NO;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
      if (range.minFrameRate <= 15 && range.maxFrameRate >= 15) { rateOK = YES; break; }
    }
    if (rateOK && (!chosen || size.width < CMVideoFormatDescriptionGetDimensions(chosen.formatDescription).width)) chosen = format;
  }
  if (!chosen || ![device lockForConfiguration:NULL]) return NO;
  device.activeFormat = chosen;
  device.activeVideoMinFrameDuration = CMTimeMake(1, 15);
  device.activeVideoMaxFrameDuration = CMTimeMake(1, 15);
  [device unlockForConfiguration];
  input.videoMinFrameDurationOverride = CMTimeMake(1, 15);
  [self.session addInputWithNoConnections:input];
  [self.session addOutputWithNoConnections:output];
  AVCaptureInputPort *port = [input portsWithMediaType:AVMediaTypeVideo sourceDeviceType:device.deviceType
                                       sourceDevicePosition:device.position].firstObject;
  if (!port) return NO;
  AVCaptureConnection *connection = [AVCaptureConnection connectionWithInputPorts:@[port] output:output];
  if (![self.session canAddConnection:connection]) return NO;
  [self.session addConnection:connection];
  if (connection.isVideoOrientationSupported) connection.videoOrientation = AVCaptureVideoOrientationPortrait;
  CameraOutput *delegate = [CameraOutput new];
  delegate.source = source;
  delegate.capturer = [[RTCVideoCapturer alloc] initWithDelegate:source];
  [self.outputs addObject:delegate];
  [output setSampleBufferDelegate:delegate queue:self.queue];
  return YES;
}
@end

@implementation CameraBridge
static NSMutableDictionary<NSString *, AVCaptureDevice *> *pairDevices;
static NSMutableDictionary<NSString *, TrackRecorder *> *recordings;
static CameraPair *activePair;

+ (NSArray<NSString *> *)concurrentCameraPair {
  if (!AVCaptureMultiCamSession.isMultiCamSupported) return @[];
  AVCaptureDeviceDiscoverySession *discovery = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera]
    mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified];
  for (NSSet<AVCaptureDevice *> *set in discovery.supportedMultiCamDeviceSets) {
    AVCaptureDevice *rear = nil, *front = nil;
    for (AVCaptureDevice *device in set) {
      if (device.position == AVCaptureDevicePositionBack) rear = device;
      if (device.position == AVCaptureDevicePositionFront) front = device;
    }
    if (rear && front) return @[rear.uniqueID, front.uniqueID];
  }
  return @[];
}

+ (AVCaptureDevice *)deviceForTrack:(NSString *)track {
  if (!LocalTrackForID(track)) return nil;
  if (pairDevices[track]) return pairDevices[track];
  for (AVCaptureInput *input in FlutterWebRTCPlugin.sharedSingleton.videoCapturer.captureSession.inputs) {
    if ([input isKindOfClass:AVCaptureDeviceInput.class]) return ((AVCaptureDeviceInput *)input).device;
  }
  return nil;
}

+ (void)startPair:(NSDictionary *)args result:(FlutterResult)result {
  NSArray *ids = args[@"devices"], *streamIds = args[@"streams"];
  FlutterWebRTCPlugin *plugin = FlutterWebRTCPlugin.sharedSingleton;
  if (activePair || !plugin.peerConnectionFactory || ids.count != 2 || streamIds.count != 2 || ![ids isEqual:[self concurrentCameraPair]] ||
      !plugin.localStreams[streamIds[0]] || !plugin.localStreams[streamIds[1]]) {
    result(CameraError(@"A front and rear camera pair is unavailable.")); return;
  }
  AVAuthorizationStatus permission = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
  if (permission == AVAuthorizationStatusNotDetermined) {
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (granted) [self startPair:args result:result];
        else result(CameraError(@"Allow camera access on the room phone to use both cameras."));
      });
    }];
    return;
  }
  if (permission != AVAuthorizationStatusAuthorized) {
    result(CameraError(@"Allow camera access on the room phone first.")); return;
  }
  CameraPair *pair = [CameraPair new];
  activePair = pair;
  NSArray *sources = @[[plugin.peerConnectionFactory videoSource], [plugin.peerConnectionFactory videoSource]];
  dispatch_async(pair.queue, ^{
    [pair.session beginConfiguration];
    BOOL ready = YES;
    for (NSUInteger i = 0; i < 2 && ready; i++) {
      ready = [pair addDevice:[AVCaptureDevice deviceWithUniqueID:ids[i]] source:sources[i]];
    }
    [pair.session commitConfiguration];
    if (ready && pair.session.hardwareCost <= 1) [pair.session startRunning];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!pair.session.isRunning) {
        activePair = nil;
        result(CameraError(@"The room phone could not start both cameras.")); return;
      }
      for (NSUInteger i = 0; i < 2; i++) {
        NSString *trackId = NSUUID.UUID.UUIDString;
        RTCVideoTrack *track = [plugin.peerConnectionFactory videoTrackWithSource:sources[i] trackId:trackId];
        [plugin.localStreams[streamIds[i]] addVideoTrack:track];
        plugin.localTracks[trackId] = [[LocalVideoTrack alloc] initWithTrack:track];
        pairDevices[trackId] = [AVCaptureDevice deviceWithUniqueID:ids[i]];
        plugin.videoCapturerStopHandlers[trackId] = ^(CompletionHandler completion) {
          [pairDevices removeObjectForKey:trackId];
          if (pairDevices.count) { completion(); return; }
          dispatch_async(pair.queue, ^{
            [pair.session stopRunning];
            dispatch_async(dispatch_get_main_queue(), ^{ activePair = nil; completion(); });
          });
        };
      }
      result(nil);
    });
  });
}

+ (void)registerWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger {
  pairDevices = [NSMutableDictionary dictionary];
  recordings = [NSMutableDictionary dictionary];
  FlutterMethodChannel *channel = [FlutterMethodChannel methodChannelWithName:@"cribcall/ios_camera" binaryMessenger:messenger];
  [channel setMethodCallHandler:^(FlutterMethodCall *call, FlutterResult result) {
    NSDictionary *args = call.arguments;
    if ([call.method isEqualToString:@"startPair"]) { [self startPair:args result:result]; return; }
    NSString *identifier = args[@"track"];
    if (!identifier) { result(CameraError(@"Missing camera track.")); return; }
    if ([call.method isEqualToString:@"snapshot"]) {
      RTCVideoTrack *track = LocalTrackForID(identifier);
      if (!track) { result(CameraError(@"The camera track is unavailable.")); return; }
      TrackSnapshot *snapshot = [TrackSnapshot new];
      snapshot.track = track;
      snapshot.reply = result;
      [track addRenderer:snapshot];
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [snapshot finish:CameraError(@"The camera did not deliver a frame.")];
      });
    } else if ([call.method isEqualToString:@"startRecording"]) {
      RTCVideoTrack *track = LocalTrackForID(identifier);
      if (!track || recordings[identifier]) { result(CameraError(@"The camera track is unavailable.")); return; }
      TrackRecorder *recorder = [TrackRecorder new];
      recorder.track = track;
      NSError *error = nil;
      recorder.writer = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:args[@"path"]] fileType:AVFileTypeMPEG4 error:&error];
      if (!recorder.writer) { result(CameraError(error.localizedDescription)); return; }
      recordings[identifier] = recorder;
      [track addRenderer:recorder];
      result(nil);
    } else if ([call.method isEqualToString:@"stopRecording"]) {
      TrackRecorder *recorder = recordings[identifier];
      if (!recorder) { result(CameraError(@"The recording already ended.")); return; }
      [recordings removeObjectForKey:identifier];
      [recorder finish:result];
    } else { result(FlutterMethodNotImplemented); }
  }];
}
@end
