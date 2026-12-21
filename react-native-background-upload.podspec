require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name = package["name"]
  s.version = package["version"]
  s.license = { type: "MIT" }
  s.homepage = "https://github.com/Vydia/react-native-background-upload"
  s.authors = package["author"]
  s.summary = package["description"]
  s.source = { git: package["repository"]["url"] }
  s.source_files = "ios/*.{h,m,swift}"
  s.platforms = { ios: "13.0" }
  s.swift_version = "5.0"

  s.dependency "React-Core"
end
