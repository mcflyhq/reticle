import Darwin
import Foundation
import ReticleCore
import ReticleMCPCore

Darwin.signal(SIGPIPE, SIG_IGN)

let store = AnnotationStore()
let handlers = MCPHandlers(store: store)
let server = MCPProtocolServer(handlers: handlers, output: StdoutWriter())
await server.run()
