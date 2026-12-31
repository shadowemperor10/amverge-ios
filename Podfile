platform :ios, '16.0'
use_frameworks!

target 'AMVerge' do
  if ENV['ORT_LOCAL_PODS_DIR'] && !ENV['ORT_LOCAL_PODS_DIR'].empty?
    pod 'onnxruntime-c', :path => File.join(ENV['ORT_LOCAL_PODS_DIR'], 'onnxruntime-c')
    pod 'onnxruntime-objc', :path => File.join(ENV['ORT_LOCAL_PODS_DIR'], 'onnxruntime-objc')
  else
    pod 'onnxruntime-objc'
  end
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
      config.build_settings['CODE_SIGNING_ALLOWED'] = 'NO'
    end
  end
end
