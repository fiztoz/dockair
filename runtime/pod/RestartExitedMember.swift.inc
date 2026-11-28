
// DockAir's opt-in supervisor retains the disks of its predeclared pod members.
// Compiled in LinuxPod.swift so that reset and process deletion share its state lock.
extension LinuxPod {
    public func prepareExitedContainerForRestart(_ containerID: String) async throws {
        try await self.state.withLock { state in
            let vm = try state.phase.createdState("prepareExitedContainerForRestart").vm
            guard var member = state.containers[containerID], member.state == .started,
                let process = member.process, let disk = vm.mounts[containerID]?.first else {
                throw ContainerizationError(.invalidState, message: "pod member has no started process")
            }
            // A stale exit observation must never delete a live replacement.
            _ = try await process.wait(timeoutInSeconds: 1)
            // Delete the exited OCI bundle only after detaching its live root. The
            // device remains attached to VZ, so the replacement sees the same disk.
            let destination = Self.guestRootfsPath(containerID)
            try await vm.withAgent { agent in
                try await agent.umount(path: destination, flags: 0)
            }
            try await process.delete()
            member.process = nil
            member.state = .errored
            state.containers[containerID] = member
            try await vm.withAgent { agent in
                var rootfs = disk.to
                rootfs.destination = destination
                try await agent.mount(rootfs)
            }
            member.state = .created
            state.containers[containerID] = member
        }
    }
}

import GRPCCore

extension LinuxPod {
    /// Remove an unstarted or reset member. stopContainer's .created branch
    /// releases devices without first unmounting the already staged guest root.
    public func discardPreparedPodMember(_ id: String, attemptedStart: Bool) async throws {
        try await self.state.withLock { state in
            let vm = try state.phase.createdState("discardPreparedPodMember").vm
            guard let member = state.containers[id], member.state == .created, member.process == nil else {
                throw ContainerizationError(.invalidState, message: "provider has not been quiesced")
            }
            try await vm.withAgent { agent in
                if attemptedStart {
                    // Failed execve may leave an OCI bundle with an already
                    // reaped PID. Never use signal delivery as proof of absence:
                    // deleteProcess below must remove the entire guest cgroup.
                    try? await agent.signalProcess(id: id, containerID: id, signal: 9)
                    _ = try? await agent.waitProcess(id: id, containerID: id, timeoutInSeconds: 3)
                }
                try await agent.umount(path: Self.guestRootfsPath(id), flags: 0)
                if attemptedStart {
                    do { try await agent.deleteProcess(id: id, containerID: id) }
                    catch let error as RPCError where error.code == .notFound {}
                }
            }
            try await vm.releaseHotplug(id: id)
            try await vm.releaseVirtioFS(id: id)
            state.containers.removeValue(forKey: id)
        }
    }

    public func confirmPodMemberRunning(_ id: String) async throws {
        do {
            let exit = try await self.waitContainer(id, timeoutInSeconds: 1)
            throw ContainerizationError(.invalidState, message: "provider exited during startup with code \(exit.exitCode)")
        } catch let error as ContainerizationError where error.code == .timeout {
            return
        }
    }
}
