require 'fileutils'
require 'open3'
root = File.expand_path('..', __dir__)
source = File.read(File.join(root, 'TargetBridge-Sender/TBDisplaySender/TBDisplaySenderService.swift'))
flow = source[/private final class TBFrameFlowControl:[\s\S]*?\n\}/]
abort 'Missing production flow controller' unless flow
unless ARGV.include?('--baseline')
  abort 'Pipeline must receive connection-owned credits' unless source.include?('flow: frameFlowControl,')
  abort 'Pipeline resets connection credits' if source.include?('let flow = TBFrameFlowControl()')
end
fixture = <<~SWIFT
  import Foundation
  #{flow}
  @main struct Runner {
      static func main() {
          let connectionFlow = TBFrameFlowControl()
          for _ in 0..<1000 { connectionFlow.noteSubmitted() }
          connectionFlow.noteConsumed(1000)
          let resumed = CommandLine.arguments.contains("--baseline") ? TBFrameFlowControl() : connectionFlow
          resumed.noteConsumed(1000)
          resumed.noteSubmitted()
          resumed.noteSubmitted()
          let allowed = resumed.maySubmit()
          precondition(allowed == CommandLine.arguments.contains("--baseline"))
          if !allowed {
              resumed.noteConsumed(1001)
              precondition(resumed.maySubmit())
              resumed.noteSubmitted()
              precondition(!resumed.maySubmit())
              resumed.noteConsumed(1000)
              precondition(!resumed.maySubmit())
              precondition(TBFrameFlowControl().maySubmit())
          }
          print("resume allowed a third outstanding frame: \\(allowed)")
      }
  }
SWIFT
out = File.join(root, 'review-results', ARGV.include?('--baseline') ? 'flow-before' : 'flow-after')
FileUtils.mkdir_p(out)
path = File.join(out, 'Fixture.swift')
File.write(path, fixture)
binary = File.join(out, 'fixture')
system('xcrun', 'swiftc', '-swift-version', '6', '-parse-as-library', path, '-o', binary, exception: true)
output, status = Open3.capture2e({'TB_FLOW_CREDIT' => '2', 'TB_FLOW_GATE' => nil}, binary, *ARGV)
File.write(File.join(out, 'results.log'), output)
puts output
abort 'Flow-credit regression failed' unless status.success?
