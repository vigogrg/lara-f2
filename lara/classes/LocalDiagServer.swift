//
//  LocalDiagServer.swift
//  lara
//
//  Lightweight local HTTP diagnostic & filesystem server for LAN inspection.
//

import Foundation
import UIKit
import Darwin
import Metal

final class LocalDiagServer {
    static let shared = LocalDiagServer()

    private let queue = DispatchQueue(label: "lara.localdiagserver.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "lara.localdiagserver.worker", qos: .userInitiated, attributes: .concurrent)
    private var listenFD: Int32 = -1
    private var running = false
    private(set) var port: UInt16 = 8765

    private init() {}

    func start(port: UInt16 = 8765) {
        queue.async { [weak self] in
            guard let self = self, !self.running else { return }
            self.port = port

            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                print("[diag-server] socket() failed: \(errno)")
                return
            }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                print("[diag-server] bind(\(port)) failed: \(errno)")
                close(fd)
                return
            }

            guard listen(fd, 16) == 0 else {
                print("[diag-server] listen() failed: \(errno)")
                close(fd)
                return
            }

            self.listenFD = fd
            self.running = true
            let ip = Self.wifiIPAddress() ?? "0.0.0.0"
            print("[diag-server] listening on http://\(ip):\(port)")
            fflush(stdout)

            while self.running {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                var noSig: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
                self.workerQueue.async {
                    self.handleClient(clientFD)
                }
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { close(fd) }

        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = [UInt8](repeating: 0, count: 8192)
        let n = recv(fd, &buf, buf.count, 0)
        guard n > 0, let reqStr = String(bytes: buf[0..<n], encoding: .utf8) else { return }

        guard let firstLine = reqStr.split(separator: "\r\n", maxSplits: 1).first else { return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let rawTarget = String(parts[1])

        let comps = URLComponents(string: "http://localhost" + rawTarget)
        let route = comps?.path ?? "/"
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        switch route {
        case "/", "/ping":
            sendJSON(fd, status: "200 OK", obj: makePing())

        case "/diag":
            sendJSON(fd, status: "200 OK", obj: makeDiag())

        case "/bench":
            let ms = min(max(Int(query["ms"] ?? "250") ?? 250, 50), 3000)
            sendJSON(fd, status: "200 OK", obj: runBench(ms: ms))

        case "/nandbench":
            let mb = min(max(Int(query["mb"] ?? "32") ?? 32, 4), 128)
            sendJSON(fd, status: "200 OK", obj: runNandBench(sizeMB: mb))

        case "/gpubench":
            sendJSON(fd, status: "200 OK", obj: runGpuBench())

        case "/ls":
            let path = query["path"] ?? "/"
            sendJSON(fd, status: "200 OK", obj: handleLS(path: path))

        case "/stat":
            let path = query["path"] ?? "/"
            sendJSON(fd, status: "200 OK", obj: handleStat(path: path))

        case "/find":
            let root = query["path"] ?? "/private/var"
            let match = (query["match"] ?? "").lowercased()
            let depth = min(max(Int(query["depth"] ?? "5") ?? 5, 1), 12)
            let maxItems = min(max(Int(query["max"] ?? "200") ?? 200, 1), 2000)
            sendJSON(fd, status: "200 OK", obj: handleFind(root: root, match: match, maxDepth: depth, maxItems: maxItems))

        case "/read":
            guard let path = query["path"], !path.isEmpty else {
                sendJSON(fd, status: "400 Bad Request", obj: ["error": "missing path"])
                return
            }
            let offset = max(Int(query["offset"] ?? "0") ?? 0, 0)
            let maxBytes = min(max(Int(query["max"] ?? "4194304") ?? 4194304, 1), 32 * 1024 * 1024)
            handleRead(fd, path: path, offset: offset, maxBytes: maxBytes)

        default:
            sendJSON(fd, status: "404 Not Found", obj: [
                "error": "unknown route",
                "routes": ["/ping", "/diag", "/bench", "/nandbench", "/gpubench", "/ls?path=", "/read?path=", "/stat?path=", "/find?path=&match="]
            ])
        }
    }

    // MARK: - Handlers

    private func makePing() -> [String: Any] {
        let pi = ProcessInfo.processInfo
        var batteryLevel: Float = -1
        var batteryStateStr = "unknown"
        DispatchQueue.main.sync {
            let dev = UIDevice.current
            if !dev.isBatteryMonitoringEnabled {
                dev.isBatteryMonitoringEnabled = true
            }
            batteryLevel = dev.batteryLevel
            switch dev.batteryState {
            case .unplugged: batteryStateStr = "unplugged"
            case .charging: batteryStateStr = "charging"
            case .full: batteryStateStr = "full"
            default: batteryStateStr = "unknown"
            }
        }
        let mgr = laramgr.shared
        return [
            "ok": true,
            "ip": Self.wifiIPAddress() ?? "",
            "port": Int(port),
            "pid": Int(getpid()),
            "uid": Int(getuid()),
            "euid": Int(geteuid()),
            "home": NSHomeDirectory(),
            "sbxready": mgr.sbxready,
            "vfsready": mgr.vfsready,
            "dsready": mgr.dsready,
            "profileReady": mgr.profileReady,
            "thermalState": thermalStateString(pi.thermalState),
            "thermalStateRaw": pi.thermalState.rawValue,
            "isLowPowerModeEnabled": pi.isLowPowerModeEnabled,
            "batteryLevel": batteryLevel,
            "batteryState": batteryStateStr,
            "processorCount": pi.processorCount,
            "activeProcessorCount": pi.activeProcessorCount,
            "physicalMemory": pi.physicalMemory,
            "systemUptime": pi.systemUptime
        ]
    }

    private func makeDiag() -> [String: Any] {
        var sysctlDict: [String: Any] = [:]
        for key in ["hw.machine", "hw.model", "kern.osversion", "kern.version", "kern.ostype", "kern.osrelease"] {
            if let s = sysctlString(key) { sysctlDict[key] = s }
        }
        for key in ["hw.ncpu", "hw.activecpu", "hw.physicalcpu", "hw.logicalcpu", "hw.memsize", "hw.usermem", "hw.pagesize", "hw.tbfrequency", "hw.cpufrequency", "hw.cpufrequency_max", "hw.busfrequency"] {
            if let v = sysctlUInt64(key) { sysctlDict[key] = v }
        }
        var loadavg = [Double](repeating: 0, count: 3)
        if getloadavg(&loadavg, 3) == 3 {
            sysctlDict["loadavg"] = loadavg
        }

        // vm_statistics64
        var vmDict: [String: Any] = [:]
        var vmstat = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let hostPort = mach_host_self()
        let kr = withUnsafeMutablePointer(to: &vmstat) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            vmDict = [
                "page_size": Int(vm_kernel_page_size),
                "free_pages": UInt64(vmstat.free_count),
                "active_pages": UInt64(vmstat.active_count),
                "inactive_pages": UInt64(vmstat.inactive_count),
                "wire_pages": UInt64(vmstat.wire_count),
                "compressor_pages": UInt64(vmstat.compressor_page_count),
                "compressions": UInt64(vmstat.compressions),
                "decompressions": UInt64(vmstat.decompressions),
                "pageins": UInt64(vmstat.pageins),
                "pageouts": UInt64(vmstat.pageouts),
                "purgeable_pages": UInt64(vmstat.purgeable_count),
                "speculative_pages": UInt64(vmstat.speculative_count)
            ]
        }

        // statfs
        var diskDict: [String: Any] = [:]
        for p in ["/", "/private/var"] {
            var s = statfs()
            if statfs(p, &s) == 0 {
                let bsize = UInt64(s.f_bsize)
                diskDict[p] = [
                    "total_bytes": UInt64(s.f_blocks) * bsize,
                    "free_bytes": UInt64(s.f_bfree) * bsize,
                    "avail_bytes": UInt64(s.f_bavail) * bsize
                ]
            }
        }

        // IOKit best-effort thermal/battery properties
        let iokit = readIOKitProperties(serviceNames: [
            "AppleSmartBattery",
            "IOPMPowerSource",
            "AppleARMPMUCharger",
            "AppleCLTM",
            "AppleCLTMv2"
        ])

        return [
            "ping": makePing(),
            "sysctl": sysctlDict,
            "vm_stat": vmDict,
            "disk": diskDict,
            "iokit": iokit
        ]
    }

    private func runBench(ms: Int) -> [String: Any] {
        let start = CFAbsoluteTimeGetCurrent()
        let deadline = start + Double(ms) / 1000.0
        var acc: UInt64 = 0x123456789ABCDEF0
        var iters: UInt64 = 0
        while CFAbsoluteTimeGetCurrent() < deadline {
            for _ in 0..<10000 {
                acc = acc &* 6364136223846793005 &+ 1442695040888963407
                acc ^= acc >> 17
            }
            iters += 10000
        }
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let mops = Double(iters) / (elapsed * 1000.0)
        return [
            "iterations": iters,
            "elapsed_ms": elapsed,
            "mops_per_sec": mops,
            "checksum": acc,
            "thermalState": thermalStateString(ProcessInfo.processInfo.thermalState)
        ]
    }

    private func runNandBench(sizeMB: Int) -> [String: Any] {
        let totalBytes = sizeMB * 1024 * 1024
        let chunkBytes = 1024 * 1024
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("lara_nandbench_\(getpid()).bin")
        defer { unlink(path) }

        // 1. RAM bandwidth baseline (64 MB memcpy)
        let ramSize = 32 * 1024 * 1024
        let srcBuf = UnsafeMutableRawPointer.allocate(byteCount: ramSize, alignment: 4096)
        let dstBuf = UnsafeMutableRawPointer.allocate(byteCount: ramSize, alignment: 4096)
        defer { srcBuf.deallocate(); dstBuf.deallocate() }
        memset(srcBuf, 0x5A, ramSize)
        let ramT0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<4 {
            memcpy(dstBuf, srcBuf, ramSize)
        }
        let ramDt = CFAbsoluteTimeGetCurrent() - ramT0
        let ramGBs = (Double(ramSize * 4) / (1024.0 * 1024.0 * 1024.0)) / max(ramDt, 1e-6)

        // 2. Sequential Write (F_NOCACHE + fsync)
        let wfd = open(path, O_CREAT | O_TRUNC | O_RDWR, 0o644)
        guard wfd >= 0 else {
            return ["error": "open write failed", "errno": Int(errno), "path": path]
        }
        _ = fcntl(wfd, F_NOCACHE, 1)

        var chunk = [UInt8](repeating: 0, count: chunkBytes)
        for i in stride(from: 0, to: chunkBytes, by: 64) {
            chunk[i] = UInt8(truncatingIfNeeded: i)
        }

        let swT0 = CFAbsoluteTimeGetCurrent()
        var written = 0
        for _ in 0..<sizeMB {
            let n = chunk.withUnsafeBytes { write(wfd, $0.baseAddress, chunkBytes) }
            if n <= 0 { break }
            written += n
        }
        let swWriteDone = CFAbsoluteTimeGetCurrent()
        _ = fsync(wfd)
        let swSyncDone = CFAbsoluteTimeGetCurrent()
        close(wfd)

        let seqWriteMBs = (Double(written) / 1048576.0) / max(swSyncDone - swT0, 1e-6)
        let seqWriteNoSyncMBs = (Double(written) / 1048576.0) / max(swWriteDone - swT0, 1e-6)
        let seqFsyncMs = (swSyncDone - swWriteDone) * 1000.0

        // 3. Sequential Read (F_NOCACHE)
        let rfd = open(path, O_RDWR)
        guard rfd >= 0 else {
            return ["error": "open read failed", "errno": Int(errno)]
        }
        defer { close(rfd) }
        _ = fcntl(rfd, F_NOCACHE, 1)

        var rbuf = [UInt8](repeating: 0, count: chunkBytes)
        let srT0 = CFAbsoluteTimeGetCurrent()
        var totalRead = 0
        while true {
            let n = rbuf.withUnsafeMutableBytes { read(rfd, $0.baseAddress, chunkBytes) }
            if n <= 0 { break }
            totalRead += n
        }
        let srDt = CFAbsoluteTimeGetCurrent() - srT0
        let seqReadMBs = (Double(totalRead) / 1048576.0) / max(srDt, 1e-6)

        // 4. Random 4K Read (1000 ops, F_NOCACHE)
        let pageCount = max(1, (written / 4096) - 1)
        var r4k = [UInt8](repeating: 0, count: 4096)
        let randReadOps = 1000
        var rLatMs: [Double] = []
        rLatMs.reserveCapacity(randReadOps)
        var rng: UInt64 = 0x9E3779B97F4A7C15
        let rrT0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<randReadOps {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let off = off_t((rng % UInt64(pageCount)) * 4096)
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = r4k.withUnsafeMutableBytes { pread(rfd, $0.baseAddress, 4096, off) }
            rLatMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        let rrDt = CFAbsoluteTimeGetCurrent() - rrT0
        rLatMs.sort()

        // 5. Random 4K Write + fsync (100 ops, F_NOCACHE)
        let randWriteOps = 100
        var wLatMs: [Double] = []
        wLatMs.reserveCapacity(randWriteOps)
        let rwT0 = CFAbsoluteTimeGetCurrent()
        for i in 0..<randWriteOps {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let off = off_t((rng % UInt64(pageCount)) * 4096)
            r4k[0] = UInt8(truncatingIfNeeded: i)
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = r4k.withUnsafeBytes { pwrite(rfd, $0.baseAddress, 4096, off) }
            _ = fsync(rfd)
            wLatMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        let rwDt = CFAbsoluteTimeGetCurrent() - rwT0
        wLatMs.sort()

        func pct(_ arr: [Double], _ p: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            let idx = min(arr.count - 1, Int(Double(arr.count) * p))
            return arr[idx]
        }

        return [
            "size_mb": sizeMB,
            "ram_memcpy_gbs": ramGBs,
            "seq_write_mbs": seqWriteMBs,
            "seq_write_nosync_mbs": seqWriteNoSyncMBs,
            "seq_fsync_ms": seqFsyncMs,
            "seq_read_mbs": seqReadMBs,
            "rand4k_read": [
                "ops": randReadOps,
                "iops": Double(randReadOps) / max(rrDt, 1e-6),
                "avg_ms": rLatMs.reduce(0, +) / Double(max(1, rLatMs.count)),
                "p50_ms": pct(rLatMs, 0.50),
                "p95_ms": pct(rLatMs, 0.95),
                "max_ms": rLatMs.last ?? 0
            ],
            "rand4k_write_fsync": [
                "ops": randWriteOps,
                "iops": Double(randWriteOps) / max(rwDt, 1e-6),
                "avg_ms": wLatMs.reduce(0, +) / Double(max(1, wLatMs.count)),
                "p50_ms": pct(wLatMs, 0.50),
                "p95_ms": pct(wLatMs, 0.95),
                "max_ms": wLatMs.last ?? 0
            ],
            "thermalState": thermalStateString(ProcessInfo.processInfo.thermalState)
        ]
    }

    private func runGpuBench() -> [String: Any] {
        guard let device = MTLCreateSystemDefaultDevice(),
              let cmdQueue = device.makeCommandQueue() else {
            return ["error": "Metal unavailable"]
        }

        let msl = """
        #include <metal_stdlib>
        using namespace metal;

        kernel void fma_fp32(device float4* out [[buffer(0)]],
                             uint tid [[thread_position_in_grid]]) {
            float4 a = float4(1.0001f, 1.0002f, 1.0003f, 1.0004f) + float4(tid & 7) * 1e-4f;
            float4 b = float4(0.9999f, 0.9998f, 0.9997f, 0.9996f);
            float4 c0 = a, c1 = b, c2 = a + b, c3 = a - b;
            for (int i = 0; i < 1024; i++) {
                c0 = fma(c0, b, a);
                c1 = fma(c1, a, b);
                c2 = fma(c2, b, c0);
                c3 = fma(c3, a, c1);
            }
            out[tid] = c0 + c1 + c2 + c3;
        }

        kernel void fma_fp16(device half4* out [[buffer(0)]],
                             uint tid [[thread_position_in_grid]]) {
            half4 a = half4(1.001h, 1.002h, 1.003h, 1.004h);
            half4 b = half4(0.999h, 0.998h, 0.997h, 0.996h);
            half4 c0 = a, c1 = b, c2 = a + b, c3 = a - b;
            for (int i = 0; i < 1024; i++) {
                c0 = fma(c0, b, a);
                c1 = fma(c1, a, b);
                c2 = fma(c2, b, c0);
                c3 = fma(c3, a, c1);
            }
            out[tid] = c0 + c1 + c2 + c3;
        }

        kernel void mem_copy(device const float4* src [[buffer(0)]],
                             device float4* dst [[buffer(1)]],
                             uint tid [[thread_position_in_grid]]) {
            dst[tid] = src[tid];
        }
        """

        let lib: MTLLibrary
        do {
            lib = try device.makeLibrary(source: msl, options: nil)
        } catch {
            return ["error": "shader compile failed: \(error.localizedDescription)"]
        }

        guard let fn32 = lib.makeFunction(name: "fma_fp32"),
              let fn16 = lib.makeFunction(name: "fma_fp16"),
              let fnMem = lib.makeFunction(name: "mem_copy"),
              let pso32 = try? device.makeComputePipelineState(function: fn32),
              let pso16 = try? device.makeComputePipelineState(function: fn16),
              let psoMem = try? device.makeComputePipelineState(function: fnMem) else {
            return ["error": "pipeline creation failed"]
        }

        let threads = 262_144
        // 4 float4/half4 FMAs per iter = 16 scalar FMAs = 32 FLOPs per iter * 1024 iters
        let flopsPerDispatch = Double(threads) * 1024.0 * 32.0

        guard let out32 = device.makeBuffer(length: threads * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let out16 = device.makeBuffer(length: threads * 8, options: .storageModeShared) else {
            return ["error": "buffer alloc failed"]
        }

        func benchCompute(pso: MTLComputePipelineState, buf: MTLBuffer, runs: Int) -> (gflops: [Double], gpuMs: [Double]) {
            var gflops: [Double] = []
            var times: [Double] = []
            let tgSize = min(pso.maxTotalThreadsPerThreadgroup, 256)
            for i in 0..<(runs + 1) {
                guard let cb = cmdQueue.makeCommandBuffer(),
                      let enc = cb.makeComputeCommandEncoder() else { continue }
                enc.setComputePipelineState(pso)
                enc.setBuffer(buf, offset: 0, index: 0)
                enc.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: tgSize, height: 1, depth: 1))
                enc.endEncoding()
                let wallT0 = CFAbsoluteTimeGetCurrent()
                cb.commit()
                cb.waitUntilCompleted()
                let wallDt = CFAbsoluteTimeGetCurrent() - wallT0
                let gpuDt = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) : wallDt
                if i > 0 { // skip warmup
                    times.append(gpuDt * 1000.0)
                    gflops.append((flopsPerDispatch / max(gpuDt, 1e-9)) / 1e9)
                }
            }
            return (gflops, times)
        }

        let r32 = benchCompute(pso: pso32, buf: out32, runs: 5)
        let r16 = benchCompute(pso: pso16, buf: out16, runs: 5)

        // GPU Memory Bandwidth (32 MB read + 32 MB write = 64 MB per dispatch)
        let memElems = 2 * 1024 * 1024 // 2M * 16 bytes = 32 MB
        let memBytes = memElems * 16
        var memGBs: [Double] = []
        if let src = device.makeBuffer(length: memBytes, options: .storageModeShared),
           let dst = device.makeBuffer(length: memBytes, options: .storageModeShared) {
            memset(src.contents(), 0x3F, memBytes)
            let tgSize = min(psoMem.maxTotalThreadsPerThreadgroup, 256)
            for i in 0..<6 {
                guard let cb = cmdQueue.makeCommandBuffer(),
                      let enc = cb.makeComputeCommandEncoder() else { continue }
                enc.setComputePipelineState(psoMem)
                enc.setBuffer(src, offset: 0, index: 0)
                enc.setBuffer(dst, offset: 0, index: 1)
                enc.dispatchThreads(MTLSize(width: memElems, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: tgSize, height: 1, depth: 1))
                enc.endEncoding()
                let wallT0 = CFAbsoluteTimeGetCurrent()
                cb.commit()
                cb.waitUntilCompleted()
                let wallDt = CFAbsoluteTimeGetCurrent() - wallT0
                let gpuDt = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) : wallDt
                if i > 0 {
                    // 2 * memBytes (read + write)
                    memGBs.append((Double(memBytes * 2) / 1e9) / max(gpuDt, 1e-9))
                }
            }
        }

        func avg(_ a: [Double]) -> Double { a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }

        return [
            "gpu_name": device.name,
            "recommended_max_working_set_mb": Double(device.recommendedMaxWorkingSetSize) / 1048576.0,
            "fp32_gflops_avg": avg(r32.gflops),
            "fp32_gflops_runs": r32.gflops,
            "fp32_gpu_ms_runs": r32.gpuMs,
            "fp16_gflops_avg": avg(r16.gflops),
            "fp16_gflops_runs": r16.gflops,
            "fp16_gpu_ms_runs": r16.gpuMs,
            "gpu_mem_bw_gbs_avg": avg(memGBs),
            "gpu_mem_bw_gbs_runs": memGBs,
            "thermalState": thermalStateString(ProcessInfo.processInfo.thermalState)
        ]
    }

    private func handleLS(path: String) -> [String: Any] {
        let fm = FileManager.default
        let mgr = laramgr.shared
        var entries: [[String: Any]] = []
        var source = "fm"

        if let names = try? fm.contentsOfDirectory(atPath: path) {
            for name in names.sorted() {
                let full = path == "/" ? "/" + name : path + "/" + name
                var st = stat()
                let hasStat = lstat(full, &st) == 0
                var isDir = ObjCBool(false)
                fm.fileExists(atPath: full, isDirectory: &isDir)
                entries.append([
                    "name": name,
                    "path": full,
                    "isDir": isDir.boolValue,
                    "size": hasStat ? Int64(st.st_size) : -1,
                    "mtime": hasStat ? Int64(st.st_mtimespec.tv_sec) : 0,
                    "mode": hasStat ? String(format: "%o", st.st_mode & 0o7777) : ""
                ])
            }
        } else if mgr.vfsready, let vfsEntries = mgr.vfslistdir(path: path) {
            source = "vfs"
            for e in vfsEntries.sorted(by: { $0.name < $1.name }) {
                let full = path == "/" ? "/" + e.name : path + "/" + e.name
                entries.append([
                    "name": e.name,
                    "path": full,
                    "isDir": e.isDir,
                    "size": -1,
                    "mtime": 0,
                    "mode": ""
                ])
            }
        } else {
            return ["error": "cannot list directory", "path": path, "sbxready": mgr.sbxready, "vfsready": mgr.vfsready]
        }

        return ["path": path, "source": source, "count": entries.count, "entries": entries]
    }

    private func handleStat(path: String) -> [String: Any] {
        var st = stat()
        if lstat(path, &st) == 0 {
            return [
                "path": path,
                "exists": true,
                "size": Int64(st.st_size),
                "mtime": Int64(st.st_mtimespec.tv_sec),
                "uid": Int(st.st_uid),
                "gid": Int(st.st_gid),
                "mode": String(format: "%o", st.st_mode & 0o7777),
                "isDir": (st.st_mode & S_IFMT) == S_IFDIR
            ]
        }
        return ["path": path, "exists": false, "errno": Int(errno)]
    }

    private func handleFind(root: String, match: String, maxDepth: Int, maxItems: Int) -> [String: Any] {
        let fm = FileManager.default
        let mgr = laramgr.shared
        var results: [[String: Any]] = []
        var queuePaths: [(String, Int)] = [(root, 0)]
        var visited = 0

        while !queuePaths.isEmpty && results.count < maxItems && visited < 20000 {
            let (cur, depth) = queuePaths.removeFirst()
            visited += 1

            var children: [(String, Bool)] = []
            if let names = try? fm.contentsOfDirectory(atPath: cur) {
                for n in names {
                    let full = cur == "/" ? "/" + n : cur + "/" + n
                    var st = stat()
                    let isDir = (lstat(full, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFDIR)
                    children.append((n, isDir))
                }
            } else if mgr.vfsready, let vfsEntries = mgr.vfslistdir(path: cur) {
                for e in vfsEntries {
                    children.append((e.name, e.isDir))
                }
            } else {
                continue
            }

            for (name, isDir) in children {
                let full = cur == "/" ? "/" + name : cur + "/" + name
                if match.isEmpty || name.lowercased().contains(match) {
                    var st = stat()
                    let sz = lstat(full, &st) == 0 ? Int64(st.st_size) : -1
                    results.append(["path": full, "isDir": isDir, "size": sz])
                    if results.count >= maxItems { break }
                }
                if isDir && depth + 1 < maxDepth {
                    queuePaths.append((full, depth + 1))
                }
            }
        }

        return ["root": root, "match": match, "visitedDirs": visited, "count": results.count, "results": results]
    }

    private func handleRead(_ fd: Int32, path: String, offset: Int, maxBytes: Int) {
        let mgr = laramgr.shared

        if let fh = FileHandle(forReadingAtPath: path) {
            defer { try? fh.close() }
            if offset > 0 {
                try? fh.seek(toOffset: UInt64(offset))
            }
            if let data = try? fh.read(upToCount: maxBytes) {
                sendData(fd, status: "200 OK", contentType: "application/octet-stream", data: data)
                return
            }
        }

        if mgr.vfsready, let data = mgr.vfsread(path: path, maxSize: maxBytes) {
            let slice = offset < data.count ? data.subdata(in: offset..<data.count) : Data()
            sendData(fd, status: "200 OK", contentType: "application/octet-stream", data: slice)
            return
        }

        sendJSON(fd, status: "404 Not Found", obj: [
            "error": "cannot read file",
            "path": path,
            "sbxready": mgr.sbxready,
            "vfsready": mgr.vfsready
        ])
    }

    // MARK: - HTTP helpers

    private func sendJSON(_ fd: Int32, status: String, obj: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        sendData(fd, status: status, contentType: "application/json; charset=utf-8", data: data)
    }

    private func sendData(_ fd: Int32, status: String, contentType: String, data: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(data)
        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = send(fd, base.advanced(by: sent), payload.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    // MARK: - System helpers

    private func thermalStateString(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown(\(state.rawValue))"
        }
    }

    private func sysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    private func sysctlUInt64(_ name: String) -> UInt64? {
        var val: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname(name, &val, &size, nil, 0) == 0 {
            if size == 4 {
                return UInt64(UInt32(truncatingIfNeeded: val))
            }
            return val
        }
        return nil
    }

    private func readIOKitProperties(serviceNames: [String]) -> [String: Any] {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            return ["error": "dlopen IOKit failed"]
        }
        defer { dlclose(handle) }

        typealias MatchingFn = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
        typealias GetMatchingServiceFn = @convention(c) (UInt32, UnsafeMutableRawPointer?) -> UInt32
        typealias CreatePropsFn = @convention(c) (UInt32, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, CFAllocator?, UInt32) -> Int32
        typealias ReleaseFn = @convention(c) (UInt32) -> Int32

        guard
            let sMatch = dlsym(handle, "IOServiceMatching"),
            let sGet = dlsym(handle, "IOServiceGetMatchingService"),
            let sProps = dlsym(handle, "IORegistryEntryCreateCFProperties"),
            let sRel = dlsym(handle, "IOObjectRelease")
        else {
            return ["error": "dlsym IOKit failed"]
        }

        let fnMatch = unsafeBitCast(sMatch, to: MatchingFn.self)
        let fnGet = unsafeBitCast(sGet, to: GetMatchingServiceFn.self)
        let fnProps = unsafeBitCast(sProps, to: CreatePropsFn.self)
        let fnRel = unsafeBitCast(sRel, to: ReleaseFn.self)

        var out: [String: Any] = [:]
        for name in serviceNames {
            guard let dict = fnMatch(name) else { continue }
            // IOServiceGetMatchingService consumes the +1 reference returned by IOServiceMatching.
            let svc = fnGet(0, dict)
            guard svc != 0 else { continue }
            defer { _ = fnRel(svc) }
            var unmanagedProps: Unmanaged<CFMutableDictionary>?
            let kr = fnProps(svc, &unmanagedProps, kCFAllocatorDefault, 0)
            if kr == 0, let props = unmanagedProps?.takeRetainedValue() as? [String: Any] {
                out[name] = sanitizeForJSON(props)
            }
        }
        return out
    }

    private func sanitizeForJSON(_ obj: Any) -> Any {
        if let dict = obj as? [String: Any] {
            var res: [String: Any] = [:]
            for (k, v) in dict {
                res[k] = sanitizeForJSON(v)
            }
            return res
        } else if let arr = obj as? [Any] {
            return arr.map { sanitizeForJSON($0) }
        } else if let data = obj as? Data {
            return data.count <= 64 ? data.map { String(format: "%02x", $0) }.joined() : "<Data \(data.count) bytes>"
        } else if let date = obj as? Date {
            return ISO8601DateFormatter().string(from: date)
        } else if let num = obj as? NSNumber {
            return num
        } else if let str = obj as? String {
            return str
        } else {
            return String(describing: obj)
        }
    }

    static func wifiIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee
            let family = iface.ifa_addr.pointee.sa_family
            guard family == UInt8(AF_INET) else { continue }
            let name = String(cString: iface.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if name == "en0" { return ip }
            if !ip.hasPrefix("127.") && fallback == nil { fallback = ip }
        }
        return fallback
    }
}
