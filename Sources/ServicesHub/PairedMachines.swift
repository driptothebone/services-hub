import Foundation

/// Paired machines in the app (#28 phase 3): Settings › Machines adds and
/// removes them, `services-hub machine` does the same, and every scan of this
/// Mac (open, Refresh, auto-refresh) also asks each machine once. Nothing is
/// asked while the popover and window are closed and auto-refresh is off.
extension ServicesAppState {
    /// Re-reads `machines.json`; a machine whose address and port did not
    /// change keeps what it last answered.
    func reloadMachines() {
        guard let store = machineStore else { return }
        let machines = (try? store.machines()) ?? []
        let known = remoteMachines
        remoteMachines = machines.map { machine in
            known.first(where: { $0.machine == machine }) ?? RemoteMachineState(machine: machine)
        }
    }

    /// One scan request per paired machine, in parallel, off the main thread.
    /// A machine that does not answer is shown as unreachable with the time
    /// it last answered; its old rows are not shown as if current.
    func refreshMachines() {
        guard let store = machineStore, !machineFetchInFlight else { return }
        reloadMachines()
        guard let entries = try? store.entries(), !entries.isEmpty else { return }
        machineFetchInFlight = true
        let fetch = fetchMachine
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var outcomes: [PairedMachine: RemoteFetchOutcome] = [:]
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: entries.count) { index in
                let outcome = fetch(entries[index].machine, entries[index].token)
                lock.lock()
                outcomes[entries[index].machine] = outcome
                lock.unlock()
            }
            let answered = outcomes
            DispatchQueue.main.async {
                guard let self else { return }
                self.machineFetchInFlight = false
                let now = Date()
                for index in self.remoteMachines.indices {
                    if let outcome = answered[self.remoteMachines[index].machine] {
                        self.remoteMachines[index].apply(outcome, at: now)
                    }
                }
            }
        }
    }

    /// Settings › Machines and `machine add`: stores the machine and its
    /// token (0600), then asks it at once.
    @discardableResult
    func addMachine(name: String, address: String, port: Int, token: String) throws -> PairedMachine {
        guard let store = machineStore else { throw MachineStore.Failure.writeFailed }
        let machine = try store.add(name: name, address: address, port: port, token: token)
        reloadMachines()
        refreshMachines()
        return machine
    }

    /// Forgets a machine and its token. The other machine keeps the client
    /// entry until it is revoked there (`services-hub pair revoke`).
    @discardableResult
    func removeMachine(_ id: String) throws -> PairedMachine {
        guard let store = machineStore else { throw MachineStore.Failure.notFound }
        let removed = try store.remove(id)
        remoteMachines.removeAll { $0.machine.id == removed.id }
        return removed
    }
}
