@testable import Ayah
import XCTest

final class StatsTests: XCTestCase {
    /// Lance la commande sur ce Mac : elle doit marcher sans serveur Linux.
    func testReadsThisMac() throws {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", ServerStats.command(full: false)]
        process.standardOutput = pipe
        try process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stats = ServerStats(text)
        XCTAssertTrue(stats.system.hasPrefix("macOS"), stats.system)
        XCTAssertEqual(stats.cores, ProcessInfo.processInfo.processorCount)
        XCTAssertEqual(stats.memoryTotal, ProcessInfo.processInfo.physicalMemory)
        XCTAssertTrue((1...stats.memoryTotal).contains(stats.memoryUsed))
        XCTAssertGreaterThan(stats.uptime, 60)
        XCTAssertEqual(stats.load.count, 3)
        XCTAssertNotNil(stats.cpu)
        XCTAssertTrue(stats.disks.contains { $0.mount == "/" })
        XCTAssertEqual(stats.processes.count, 8)
    }

    func testReadsServicesContainersAndRates() {
        let text = """
        @@os
        PRETTY_NAME="Debian GNU/Linux 13 (trixie)"
        @@uid
        0
        @@cores
        4
        @@stat
        cpu  200 0 100 600 100 0 0 0 0 0
        @@mem
        MemTotal:       1000 kB
        MemAvailable:    400 kB
        @@net
        Inter-|   Receive
          eth0: 500 1 0 0 0 0 0 0 900 1 0 0 0 0 0 0
          docker0: 77 1 0 0 0 0 0 0 77 1 0 0 0 0 0 0
        @@df
        Filesystem 1024-blocks Used Available Capacity Mounted on
        /dev/sda1 100 97 3 97% /
        tmpfs 100 0 100 0% /run
        /dev/sdb1 100 10 90 10% /mnt/mes données
        @@units
        cron.service loaded active running Regular background program
        ● nginx.service loaded failed failed A high performance web server
        absent.service not-found inactive dead absent.service
        @@docker
        docker
        ab12|web|nginx:1|running|Up 2 days
        cd34|vieux|redis:7|exited|Exited (0) 3 weeks ago
        @@tmux
        ayah-1f|0|1700000000|vim
        autre|1|1700000000|sh
        """
        let before = ServerStats("@@stat\ncpu  100 0 100 600 0 0 0 0 0 0\n")
        XCTAssertNil(before.cpu)
        let stats = ServerStats(text, since: before)
        XCTAssertEqual(stats.system, "Debian GNU/Linux 13 (trixie)")
        XCTAssertTrue(stats.isRoot)
        XCTAssertEqual(stats.cpu!, 0.5, accuracy: 0.001)
        XCTAssertEqual(stats.memoryUsed, 600 * 1024)
        XCTAssertEqual([stats.received, stats.sent], [500, 900])
        XCTAssertEqual(stats.disks.map(\.mount), ["/", "/mnt/mes données"])
        XCTAssertEqual(stats.services?.map(\.id), ["nginx.service", "cron.service"])
        XCTAssertEqual(stats.services?.first?.about, "A high performance web server")
        XCTAssertEqual(stats.containers?.map(\.isRunning), [true, false])
        XCTAssertEqual(stats.shells?.map(\.id), ["ayah-1f"])
        XCTAssertNil(ServerStats("@@df\n").services)
    }

    func testDockerErrorIsShown() {
        let stats = ServerStats("@@docker\ndocker\npermission denied while trying to connect to the Docker daemon socket\n")
        XCTAssertEqual(stats.containers?.count, 0)
        XCTAssertTrue(stats.containerError!.hasPrefix("permission denied"))
    }

    func testNamesFromTheServerCannotEscape() {
        XCTAssertEqual(MonitorModel.quote("a'; rm -rf ~; '"), #"'a'\''; rm -rf ~; '\'''"#)
        for full in [true, false] {
            let command = ServerStats.command(full: full)
            XCTAssertEqual(command.filter { $0 == "'" }.count, 2)
            XCTAssertFalse(command.contains("\n"))
        }
    }
}
