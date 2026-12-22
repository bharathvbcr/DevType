import Foundation
import LocalLLMWorkerXPC

// Entry point for `com.devtype.llm-worker` XPC service bundled under
// `DevType.app/Contents/XPCServices/com.devtype.llm-worker.xpc`.
let workerDelegate = LocalLLMWorkerServiceDelegate()
let serviceListener = NSXPCListener.service()
serviceListener.delegate = workerDelegate
serviceListener.resume()
RunLoop.current.run()
