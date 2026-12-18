import Foundation

@main
struct GRDBVectorBench {
    static func main() async throws {
        let config = try parseArgs(Array(CommandLine.arguments.dropFirst()))
        let env = try BenchmarkRunner.collectEnvironment(config: config)

        printHeader(env)

        let encodingResults: [EncodingResult]
        if config.suite == .all || config.suite == .encoding {
            encodingResults = BenchmarkRunner.runEncodingSuite(seed: config.seed)
            printEncodingTable(encodingResults)
        } else {
            encodingResults = []
        }

        let dataset: SyntheticDataset?
        if config.suite == .all || config.suite == .search || config.suite == .concurrency {
            dataset = SyntheticDataset.generate(
                rowCount: config.rows,
                queryCount: config.queries,
                dimension: config.dimension,
                seed: config.seed
            )
        } else {
            dataset = nil
        }

        let searchResults: [SearchResult]
        if let dataset, config.suite == .all || config.suite == .search {
            searchResults = try BenchmarkRunner.runSearchSuite(dataset: dataset, config: config)
            printSearchTable(searchResults, k: config.k)
        } else {
            searchResults = []
        }

        let concurrencyResults: [ConcurrencyResult]
        if let dataset, config.suite == .all || config.suite == .concurrency {
            concurrencyResults = try await BenchmarkRunner.runConcurrencySuite(dataset: dataset, config: config)
            printConcurrencyTable(concurrencyResults)
        } else {
            concurrencyResults = []
        }

        let report = BenchmarkReport(
            environment: env,
            encoding: encodingResults,
            search: searchResults,
            concurrency: concurrencyResults
        )

        if let path = config.jsonOutputPath {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: path))
            print("\nSaved JSON report to \(path)")
        }

        if let baselinePath = config.compareBaselinePath {
            let baselineData = try Data(contentsOf: URL(fileURLWithPath: baselinePath))
            let baseline = try JSONDecoder().decode(BenchmarkReport.self, from: baselineData)
            printComparison(baseline: baseline, current: report)
        }
    }

    // MARK: - CLI Parsing

    private static func parseArgs(_ args: [String]) throws -> BenchConfig {
        var config = BenchConfig()
        var i = 0

        func nextValue(_ flag: String) throws -> String {
            i += 1
            guard i < args.count else {
                throw CLIError("Missing value for \(flag)")
            }
            return args[i]
        }

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--rows":
                let val = try nextValue(arg)
                guard let n = Int(val), n > 0 else { throw CLIError("Invalid --rows: \(val)") }
                config.rows = n
            case "--dim":
                let val = try nextValue(arg)
                guard let n = Int(val), n > 0 else { throw CLIError("Invalid --dim: \(val)") }
                config.dimension = n
            case "--queries":
                let val = try nextValue(arg)
                guard let n = Int(val), n > 0 else { throw CLIError("Invalid --queries: \(val)") }
                config.queries = n
            case "--k":
                let val = try nextValue(arg)
                guard let n = Int(val), n > 0 else { throw CLIError("Invalid --k: \(val)") }
                config.k = n
            case "--warmup":
                let val = try nextValue(arg)
                guard let n = Int(val), n >= 0 else { throw CLIError("Invalid --warmup: \(val)") }
                config.warmup = n
            case "--seed":
                let val = try nextValue(arg)
                guard let n = UInt64(val) else { throw CLIError("Invalid --seed: \(val)") }
                config.seed = n
            case "--suite":
                let val = try nextValue(arg)
                guard let s = BenchConfig.SuiteFilter(rawValue: val) else {
                    throw CLIError("Invalid --suite: \(val) (expected: all|encoding|search|concurrency)")
                }
                config.suite = s
            case "--json":
                config.jsonOutputPath = try nextValue(arg)
            case "--compare":
                config.compareBaselinePath = try nextValue(arg)
            case "-h", "--help":
                printUsage()
                exit(0)
            default:
                throw CLIError("Unknown option: \(arg)")
            }
            i += 1
        }
        return config
    }

    private static func printUsage() {
        print("""
        Usage: swift run --package-path Benchmarks -c release GRDBVectorBench [options]

        Options:
          --rows <int>       Number of corpus vectors (default: 10000)
          --dim <int>        Vector dimension (default: 384)
          --queries <int>    Number of timed query vectors (default: 30)
          --k <int>          Top-K nearest neighbors (default: 10)
          --warmup <int>     Warmup iterations per scenario (default: 5)
          --seed <uint64>    Deterministic PRNG seed (default: 20261218)
          --suite <name>     all | encoding | search | concurrency (default: all)
          --json <path>      Export structured JSON report
          --compare <path>   Compare current run against a saved JSON baseline
          -h, --help         Show this help
        """)
    }

    // MARK: - Formatting

    private static func printHeader(_ env: EnvironmentInfo) {
        print("# GRDBVector Benchmark Report")
        print("- OS: \(env.osVersion)")
        print("- Hardware: \(env.cpuCores) cores, \(String(format: "%.1f", env.physicalMemoryGB)) GB RAM")
        print("- sqlite-vector: \(env.sqliteVectorVersion) (backend=\(env.sqliteVectorBackend), turboquant=\(env.turboQuantBackend))")
        print("- Dataset: rows=\(env.rows), dim=\(env.dimension), queries=\(env.queries), k=\(env.k), seed=\(env.seed)")
    }

    private static func printEncodingTable(_ results: [EncodingResult]) {
        print("\n## 1. VectorEncoding Microbenchmarks")
        print("| Operation | Dim | p50 (µs) | p95 (µs) | Ops/sec |")
        print("| --- | ---: | ---: | ---: | ---: |")
        for r in results {
            print(String(
                format: "| %@ | %d | %.2f | %.2f | %.0f |",
                r.name, r.dimension, r.p50Us, r.p95Us, r.opsPerSecond
            ))
        }
    }

    private static func printSearchTable(_ results: [SearchResult], k: Int) {
        print("\n## 2. Search × Quantization × Recall@\(k) (File-backed WAL)")
        print("| Scenario | Build (ms) | p50 (ms) | p95 (ms) | p99 (ms) | QPS | Recall@\(k) | Quant Mem (MB) | RSS (MB) | DB+WAL (MB) |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for r in results {
            let recallStr = r.recallAtK.map { String(format: "%.3f", $0) } ?? "—"
            print(String(
                format: "| %@ | %.1f | %.2f | %.2f | %.2f | %.1f | %@ | %.2f | %.1f | %.2f |",
                r.name,
                r.buildMs,
                r.latency.p50Ms,
                r.latency.p95Ms,
                r.latency.p99Ms,
                r.latency.qps,
                recallStr,
                r.quantizedMemoryMB,
                r.physFootprintMB,
                r.dbFileMB
            ))
        }
    }

    private static func printConcurrencyTable(_ results: [ConcurrencyResult]) {
        print("\n## 3. DatabasePool Concurrency (File-backed WAL)")
        print("| Scenario | Readers | Writer | Read p50 (ms) | Read p95 (ms) | Agg QPS | Writes | Write p50 (ms) |")
        print("| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: |")
        for r in results {
            let writeP50 = r.writeP50Ms.map { String(format: "%.2f", $0) } ?? "—"
            print(String(
                format: "| %@ | %d | %@ | %.2f | %.2f | %.1f | %d | %@ |",
                r.name,
                r.readers,
                r.writerActive ? "yes" : "no",
                r.readLatency.p50Ms,
                r.readLatency.p95Ms,
                r.readLatency.qps,
                r.writeCommits,
                writeP50
            ))
        }
    }

    private static func printComparison(baseline: BenchmarkReport, current: BenchmarkReport) {
        print("\n## Baseline Comparison (Current vs Baseline)")
        let baseSearch = Dictionary(uniqueKeysWithValues: baseline.search.map { ($0.name, $0) })
        if !current.search.isEmpty {
            print("| Search Scenario | p50 Base (ms) | p50 Curr (ms) | Δ p50 | Recall Δ |")
            print("| --- | ---: | ---: | ---: | ---: |")
            for r in current.search {
                guard let b = baseSearch[r.name] else { continue }
                let pct = b.latency.p50Ms > 0 ? ((r.latency.p50Ms - b.latency.p50Ms) / b.latency.p50Ms) * 100.0 : 0
                let recallDelta: String
                if let cr = r.recallAtK, let br = b.recallAtK {
                    recallDelta = String(format: "%+.3f", cr - br)
                } else {
                    recallDelta = "—"
                }
                print(String(
                    format: "| %@ | %.2f | %.2f | %+.1f%% | %@ |",
                    r.name, b.latency.p50Ms, r.latency.p50Ms, pct, recallDelta
                ))
            }
        }
    }
}

struct CLIError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
