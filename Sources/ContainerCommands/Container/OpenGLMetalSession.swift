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

import ContainerResource
import ContainerizationError
import Darwin
import SystemPackage

/// Attach a running DS4 bridge. The caller owns the session and its lifetime.
/// No host program is started from a container image or its configuration.
struct OpenGLMetalSession {
    private static let driver: FilePath = "/ds4driver"
    private static let socket: FilePath = "/run/ds4-metal.sock"

    private let driver: FilePath
    private let socket: FilePath

    init(directory: String, remove: Bool, detach: Bool) throws {
        guard remove && !detach else {
            throw ContainerizationError(.invalidArgument, message: "--opengl-metal requires --rm and a foreground container")
        }

        let root = FilePath(directory).lexicallyNormalized()
        guard root.isAbsolute else {
            throw ContainerizationError(.invalidArgument, message: "--opengl-metal requires an absolute session directory")
        }
        driver = root.appending("driver")
        socket = root.appending("gpu.sock")

        // lstat rejects links in place of the launcher-created directory, socket or library.
        func check(_ path: FilePath, type: mode_t, privateMode: Bool = false) throws {
            var info = stat()
            guard lstat(path.string, &info) == 0,
                info.st_uid == geteuid(),
                (info.st_mode & S_IFMT) == type,
                (info.st_mode & (privateMode ? 0o077 : 0o022)) == 0
            else {
                throw ContainerizationError(.invalidArgument, message: "Missing or unsafe --opengl-metal session entry: \(path)")
            }
        }

        try check(root, type: S_IFDIR, privateMode: true)
        try check(socket, type: S_IFSOCK, privateMode: true)
        try check(driver, type: S_IFDIR)
        try check(driver.appending("libds4metal.so"), type: S_IFREG)
    }

    /// Check the final image platform, merged environment and resolved mount destinations.
    func apply(to config: inout ContainerConfiguration) throws {
        guard config.platform.os == "linux", config.platform.architecture == "arm64", !config.rosetta else {
            throw ContainerizationError(.unsupported, message: "--opengl-metal requires a native linux/arm64 image")
        }
        for variable in config.initProcess.environment {
            let key = variable.prefix { $0 != "=" }
            if key == "LD_PRELOAD" || key == "DS4_METAL_SOCKET" {
                throw ContainerizationError(.invalidArgument, message: "--opengl-metal cannot override \(key)")
            }
        }

        let destinations = config.mounts.map { FilePath($0.destination) } + config.publishedSockets.map(\.containerPath)
        for destination in destinations {
            let path = destination.lexicallyNormalized()
            for reserved in [Self.driver, Self.socket] where path.starts(with: reserved) || reserved.starts(with: path) {
                throw ContainerizationError(.invalidArgument, message: "Mount at \(destination) conflicts with --opengl-metal path \(reserved)")
            }
        }

        // The Linux runtime forwards an existing host Unix socket via vsock.
        config.mounts.append(.virtiofs(source: socket.string, destination: Self.socket.string, options: []))
        config.mounts.append(.virtiofs(source: driver.string, destination: Self.driver.string, options: ["ro"]))
        config.initProcess.environment.append("LD_PRELOAD=\(Self.driver)/libds4metal.so")
        config.initProcess.environment.append("DS4_METAL_SOCKET=\(Self.socket)")
    }
}
