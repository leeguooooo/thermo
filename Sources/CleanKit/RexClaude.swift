import AgentCore
import Darwin
import Foundation

package struct RexClaude: Codable, Equatable, Sendable, Identifiable {
    package var id: String { block }
    package let block: String
    package let window: String
    package let label: String
    package let visible: Bool
    package let pid: Int32

    // Single local read. No terminal text, prompts, command lines or environment
    // values leave Rex. All panes in an active tab count as visible.
    static let script = """
    local server=assert(rex.call("server.status",{}))
    local result={server=server.pid,blocks={}}
    for _,s in ipairs(assert(rex.call("session.list",{})).sessions or {}) do
      local view=assert(rex.call("session.attach",{session_id=s.session_id})).view
      assert(view.active_window_id or #(view.windows or {}) == 0)
      for _,w in ipairs(view.windows or {}) do
        for _,layer in ipairs(w.layers or {}) do
          for _,b in ipairs(layer.blocks or {}) do
            if b.host_id==server.host_id and b.creator_name=="com.superlogical.terminal" then
              local pid=0
              if scan then
                local p=rex.call("com.superlogical.terminal.process",{session_id=s.session_id,block_id=b.block_id})
                if p and p.child and p.foreground and p.child.pid==p.foreground.pid and p.child.name=="claude" then
                  pid=p.child.pid
                end
              end
              result.blocks[b.block_id]={block=b.block_id,window=w.window_id,label=(s.label or "").." / "..(w.label or ""),visible=w.window_id==view.active_window_id,pid=pid}
            end
          end
        end
      end
    end
    print(rex.json.encode(result))
    """

    struct View: Decodable {
        let server: Int32
        let blocks: [String: RexClaude]
    }

    static func read(scan: Bool, socket: String? = nil) -> View? {
        let home = NSHomeDirectory() + "/Library/Application Support/"
        let path = home + "com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
        let endpoint = URL(fileURLWithPath: socket ?? (home + "rex/server.sock")).absoluteString
            .replacingOccurrences(of: "file://", with: "unix://")
        let r = CommandRunner.run(path, arguments: ["--autostart=false", "--server", endpoint, "--timeout", "2s",
                                                   "do", "-e", "local scan=\(scan)\n" + script],
                                  timeout: 3, outputLimit: 262144, captureError: false)
        guard r.status == 0, !r.timedOut, !r.truncated,
              let view = try? JSONDecoder().decode(View.self, from: Data(r.output.utf8)),
              view.server > 1, ProcessTable.pidPath(view.server)?.hasSuffix("/Rex Server.app/Contents/MacOS/rex") == true
        else { return nil }
        return view
    }
}
