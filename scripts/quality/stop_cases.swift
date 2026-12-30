// Append to the unmodified (or singly mutated) StopRequest declaration.
@main enum StopChecks {
    static func main() {
        var ok = true
        for early in [true, false] {
            for sig in [SIGINT, SIGTERM] {
                let stop = StopRequest()
                let task = Task<Void, Error> { try await Task.sleep(for: .seconds(3)) }
                defer { task.cancel() }
                if stop.code != nil { ok = false }
                if early { stop.request(sig) }
                stop.bind(task)
                if task.isCancelled != early { ok = false }
                if !early { stop.request(sig) }
                stop.request(sig == SIGINT ? SIGTERM : SIGINT)
                if stop.code != 128 + sig || !task.isCancelled { ok = false }
            }
        }
        print(ok ? "all cancellation transitions verified" : "cancellation transition failed")
    }
}
