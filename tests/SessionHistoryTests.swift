import Foundation

@main
enum Tests {
    static func main() throws {
        var history = SessionHistory()
        func read(_ v: Bool?, _ seconds: Double, _ pid: Int32 = 12) {
            history.observe(v, at: Date(timeIntervalSince1970: seconds), pid: pid, source: "test")
        }
        read(false, 0)
        read(true, 1)
        read(true, 2)
        read(nil, 3)
        read(true, 4)
        read(false, 5, 0)
        precondition(history.records.count == 1 && history.records[0].end?.timeIntervalSince1970 == 5)
        read(true, 7)
        read(true, 20)
        read(true, 21, 14)
        read(false, 22, 14)
        precondition(history.records.map(\.interrupted) == [false, true, true, false])
        let log = """
        [2020-04-01 12:52:23.337] Skydive: Stopped -> Connecting…
        [2020-04-01 12:52:23.416] Skydive: Connecting… -> Voice paused
        [2020-04-01 12:52:24.367] Skydive: Voice paused -> Stopped
        [2020-04-01 12:52:34.966] Skydive: Stopped -> Listening
        [2020-04-01 12:52:35.049] Skydive: Listening -> Voice paused
        [2020-04-01 12:52:38.240] Skydive: Voice paused -> Listening
        [2020-04-01 12:54:46.010] Skydive: Listening -> Stopped
        [2020-04-01 16:17:27.078] Skydive: Stopped -> Listening
        """
        let rows = SessionHistory.legacy(log, source: "test")
        precondition(rows.count == 3 && rows[0].attempt && !rows[1].attempt && rows[2].interrupted)
        precondition(abs(rows[1].end!.timeIntervalSince(rows[1].start) - 131.044) < 0.001)
        let restored = try JSONDecoder().decode([SessionRecord].self, from: JSONEncoder().encode(rows))
        precondition(restored.map(\.id) == rows.map(\.id))
        print("Session history tests passed")
    }
}
