Pod::Spec.new do |s|
  s.name = 'CribCallONNXRuntime'
  s.version = '1.20.1'
  s.summary = 'The iOS ONNX Runtime framework from the Microsoft release package.'
  s.homepage = 'https://onnxruntime.ai'
  s.license = { :type => 'MIT', :file => 'LICENSE' }
  s.author = 'Microsoft'
  s.platform = :ios, '13.0'
  s.source = {
    :http => 'https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/1.20.1/microsoft.ml.onnxruntime.1.20.1.nupkg',
    :type => 'zip',
    :sha256 => '9c32108e9a1c78b090a95c2a219f244dd5f067d4caf68fb0f967103f3f20839c'
  }
  s.prepare_command = 'unzip -q runtimes/ios/native/onnxruntime.xcframework.zip'
  s.vendored_frameworks = 'onnxruntime.xcframework'
  s.libraries = 'c++'
end
