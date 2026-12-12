//===----------------------------------------------------------------------===//
// Copyright © 2026 the container-opengl contributors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ArgumentParser
import ContainerResource
import ContainerizationOCI
import Darwin
import Foundation
import Testing

@testable import ContainerCommands

struct OpenGLMetalTests {
    private func withSessionDirectory(_ body: (String) throws -> Void) throws {
        // Keep the path short enough for sun_path, even when TMPDIR is long.
        let directory = "/private/tmp/ds4metal.\(UUID().uuidString)"
        let files = FileManager.default
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(atPath: directory, withIntermediateDirectories: false, attributes: permissions)
        defer { try? files.removeItem(atPath: directory) }
        try files.createDirectory(atPath: directory + "/driver", withIntermediateDirectories: false, attributes: permissions)
        let library = directory + "/driver/libds4metal.so"
        try #require(files.createFile(atPath: library, contents: Data([1]), attributes: [.posixPermissions: 0o600]))

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        let path = directory + "/gpu.sock"
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let result = withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(result == 0)
        try #require(chmod(path, 0o600) == 0)
        try #require(listen(fd, 1) == 0)
        try body(directory)
    }

    private func configuration() -> ContainerConfiguration {
        let image = ImageDescription(
            reference: "ds4-gl-runtime:bookworm",
            descriptor: .init(mediaType: "application/vnd.oci.image.manifest.v1+json", digest: "sha256:" + String(repeating: "0", count: 64), size: 0)
        )
        let process = ProcessConfiguration(executable: "/bin/sh", arguments: [], environment: ["EGL_PLATFORM=surfaceless"])
        var config = ContainerConfiguration(id: "test", image: image, process: process)
        config.platform = .init(arch: "arm64", os: "linux")
        return config
    }

    @Test
    func metalIsOptInForRun() throws {
        let command = try Application.ContainerRun.parse(["alpine"])
        #expect(command.openGLMetal == nil)
        let enabled = try Application.ContainerRun.parse(["--rm", "--opengl-metal", "/private/tmp/session", "ds4-gl-runtime:bookworm"])
        #expect(enabled.openGLMetal == "/private/tmp/session")
        #expect(enabled.managementFlags.remove)
    }

    @Test
    func mountsSocketAndReadOnlyDriverAndPreservesEnvironment() throws {
        try withSessionDirectory { directory in
            let session = try OpenGLMetalSession(directory: directory, remove: true, detach: false)
            var config = configuration()
            try session.apply(to: &config)

            #expect(config.initProcess.environment.contains("EGL_PLATFORM=surfaceless"))
            #expect(config.initProcess.environment.contains("LD_PRELOAD=/ds4driver/libds4metal.so"))
            #expect(config.initProcess.environment.contains("DS4_METAL_SOCKET=/run/ds4-metal.sock"))
            #expect(config.mounts.count == 2)
            let socket = try #require(config.mounts.first { $0.destination == "/run/ds4-metal.sock" })
            #expect(socket.type == .virtiofs)
            #expect(socket.source == directory + "/gpu.sock")
            let driver = try #require(config.mounts.first { $0.destination == "/ds4driver" })
            #expect(driver.type == .virtiofs)
            #expect(driver.source == directory + "/driver")
            #expect(driver.options.readonly)
        }
    }

    @Test
    func requiresForegroundAndAutoRemoval() throws {
        try withSessionDirectory { directory in
            #expect(throws: (any Error).self) { try OpenGLMetalSession(directory: directory, remove: true, detach: true) }
            #expect(throws: (any Error).self) { try OpenGLMetalSession(directory: directory, remove: false, detach: false) }
        }
    }

    @Test
    func rejectsSharedDirectoryAndSymlinkedDriver() throws {
        try withSessionDirectory { directory in
            let files = FileManager.default
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory)
            #expect(throws: (any Error).self) { try OpenGLMetalSession(directory: directory, remove: true, detach: false) }

            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
            let path = directory + "/driver/libds4metal.so"
            try files.moveItem(atPath: path, toPath: path + ".real")
            try files.createSymbolicLink(atPath: path, withDestinationPath: path + ".real")
            #expect(throws: (any Error).self) { try OpenGLMetalSession(directory: directory, remove: true, detach: false) }
        }
    }

    @Test
    func rejectsRegularFileInPlaceOfSocket() throws {
        try withSessionDirectory { directory in
            let path = directory + "/gpu.sock"
            try FileManager.default.removeItem(atPath: path)
            try #require(FileManager.default.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o600]))
            #expect(throws: (any Error).self) { try OpenGLMetalSession(directory: directory, remove: true, detach: false) }
        }
    }

    @Test
    func rejectsIncompatiblePlatforms() throws {
        try withSessionDirectory { directory in
            let session = try OpenGLMetalSession(directory: directory, remove: true, detach: false)
            var config = configuration()
            config.rosetta = true
            #expect(throws: (any Error).self) { try session.apply(to: &config) }
            config.rosetta = false
            config.platform = .init(arch: "amd64", os: "linux")
            #expect(throws: (any Error).self) { try session.apply(to: &config) }
            config.platform = .init(arch: "arm64", os: "darwin")
            #expect(throws: (any Error).self) { try session.apply(to: &config) }
        }
    }

    @Test
    func rejectsConflictingEnvironmentAndMounts() throws {
        try withSessionDirectory { directory in
            let session = try OpenGLMetalSession(directory: directory, remove: true, detach: false)
            for value in ["LD_PRELOAD=/other.so", "DS4_METAL_SOCKET=/other.sock"] {
                var config = configuration()
                config.initProcess.environment.append(value)
                #expect(throws: (any Error).self) { try session.apply(to: &config) }
            }
            for destination in ["/run", "/run/ds4-metal.sock", "/ds4driver", "/ds4driver/libds4metal.so", "/share/../ds4driver"] {
                var config = configuration()
                config.mounts.append(.tmpfs(destination: destination, options: []))
                #expect(throws: (any Error).self) { try session.apply(to: &config) }
            }
        }
    }
}
