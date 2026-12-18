import Foundation
let a = CommandLine.arguments
var info: [String: String] = ["pasted": a[1], "now": a[2]]
if a.count > 3 { info["store"] = "1" }
DistributedNotificationCenter.default().postNotificationName(.init("com.pouya.fndiktat.test.learn"), object: nil, userInfo: info, deliverImmediately: true)
