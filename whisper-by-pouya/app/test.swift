import Foundation
let n = CommandLine.arguments[1]
DistributedNotificationCenter.default().postNotificationName(.init("com.pouya.fndiktat.test." + n), object: nil, userInfo: nil, deliverImmediately: true)
