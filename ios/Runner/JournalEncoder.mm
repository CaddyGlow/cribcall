#include <stdexcept>
#include <onnxruntime/onnxruntime_cxx_api.h>
#include <opencv2/imgcodecs.hpp>
#include <opencv2/objdetect.hpp>
#import "JournalEncoder.h"
#import <Flutter/Flutter.h>

@implementation JournalEncoder {
  std::unique_ptr<Ort::Env> environment;
  std::unique_ptr<Ort::Session> speaker;
  cv::Ptr<cv::FaceDetectorYN> detector;
  cv::Ptr<cv::FaceRecognizerSF> recognizer;
}

- (NSArray<NSDictionary *> *)faces:(NSData *)imageData enrollment:(BOOL)enrollment error:(NSError **)error {
  try {
    if (!detector || !recognizer) {
      NSBundle *bundle = NSBundle.mainBundle;
      NSString *yunet = [bundle pathForResource:@"yunet" ofType:@"onnx" inDirectory:@"cribcall"];
      NSString *sface = [bundle pathForResource:@"sface" ofType:@"onnx" inDirectory:@"cribcall"];
      if (!yunet || !sface) throw std::runtime_error("Missing face recognition models.");
      detector = cv::FaceDetectorYN::create(yunet.fileSystemRepresentation, "", cv::Size(320, 320));
      recognizer = cv::FaceRecognizerSF::create(sface.fileSystemRepresentation, "");
    }
    cv::Mat bytes(1, (int)imageData.length, CV_8U, (void *)imageData.bytes);
    cv::Mat image = cv::imdecode(bytes, cv::IMREAD_COLOR);
    if (image.empty()) throw std::runtime_error("Could not decode the camera image.");
    detector->setInputSize(image.size());
    detector->setScoreThreshold(enrollment ? 0.70f : 0.85f);
    cv::Mat faces;
    detector->detect(image, faces);
    NSMutableArray *results = [NSMutableArray array];
    for (int i = 0; i < faces.rows; ++i) {
      cv::Mat crop, feature;
      recognizer->alignCrop(image, faces.row(i), crop);
      recognizer->feature(crop, feature);
      NSMutableArray *vector = [NSMutableArray arrayWithCapacity:feature.total()];
      for (size_t j = 0; j < feature.total(); ++j) [vector addObject:@((double)feature.ptr<float>()[j])];
      std::vector<uchar> jpeg;
      if (!cv::imencode(".jpg", crop, jpeg)) throw std::runtime_error("Could not encode face crop.");
      NSData *data = [NSData dataWithBytes:jpeg.data() length:jpeg.size()];
      const float *box = faces.ptr<float>(i);
      double x = box[0] / image.cols, y = box[1] / image.rows;
      double w = box[2] / image.cols, h = box[3] / image.rows;
      [results addObject:@{@"vector": vector, @"crop": [FlutterStandardTypedData typedDataWithBytes:data],
                           @"aspect": @((double)image.cols / image.rows), @"x": @(x + w/2), @"y": @(y + h/2),
                           @"bounds": @[@(x), @(y), @(x + w), @(y + h)]}];
    }
    return results;
  } catch (const std::exception &e) {
    if (error) *error = [NSError errorWithDomain:@"CribCall.Face" code:1
      userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithUTF8String:e.what()] ?: @"Face recognition failed."}];
    return nil;
  }
}
- (NSArray<NSNumber *> *)voice:(NSData *)pcm error:(NSError **)error {
  try {
    if (pcm.length < 16000) throw std::runtime_error("Speak for at least half a second.");
    if (!speaker) {
      NSString *path = [NSBundle.mainBundle pathForResource:@"speaker" ofType:@"onnx" inDirectory:@"cribcall"];
      if (!path) throw std::runtime_error("Missing speaker recognition model.");
      environment = std::make_unique<Ort::Env>(ORT_LOGGING_LEVEL_WARNING, "CribCall");
      Ort::SessionOptions options;
      options.SetIntraOpNumThreads(2);
      speaker = std::make_unique<Ort::Session>(*environment, path.fileSystemRepresentation, options);
    }
    auto bytes = static_cast<const uint8_t *>(pcm.bytes);
    std::vector<float> samples(pcm.length / 2);
    for (size_t i = 0; i < samples.size(); ++i) {
      samples[i] = static_cast<int16_t>(bytes[2*i] | (bytes[2*i+1] << 8)) / 32768.f;
    }
    const int64_t shape[] = {1, static_cast<int64_t>(samples.size())};
    auto memory = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    auto input = Ort::Value::CreateTensor<float>(memory, samples.data(), samples.size(), shape, 2);
    const char *inputs[] = {"input_values"};
    const char *outputs[] = {"embeddings"};
    auto result = speaker->Run(Ort::RunOptions{nullptr}, inputs, &input, 1, outputs, 1);
    auto values = result.front().GetTensorData<float>();
    size_t count = result.front().GetTensorTypeAndShapeInfo().GetElementCount();
    NSMutableArray *embedding = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; ++i) [embedding addObject:@(values[i])];
    return embedding;
  } catch (const std::exception &e) {
    if (error) *error = [NSError errorWithDomain:@"CribCall.Recognition" code:1
      userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithUTF8String:e.what()]}];
    return nil;
  }
}
@end
