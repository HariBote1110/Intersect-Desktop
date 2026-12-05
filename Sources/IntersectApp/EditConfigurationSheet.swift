// IntersectApp: sheet for changing a stopped VM's configuration.

import SwiftUI
import IntersectAppModel
import IntersectCore

struct EditConfigurationSheet: View {
    /// Resolutions offered for Secant VMs. Each lies inside the frame limits.
    private static let resolutionPresets: [DisplayDefinition] = [
        DisplayDefinition(width: 1280, height: 720),
        DisplayDefinition(width: 1600, height: 900),
        DisplayDefinition(width: 1920, height: 1080),
        DisplayDefinition(width: 2560, height: 1440),
        DisplayDefinition(width: 3840, height: 2160),
    ]

    let item: VMItem
    let limits: VMDraftLimits
    /// Saves the change; returns false when the model refuses it.
    let onSave: (Int, Int, Int, (width: Int, height: Int)?, Bool?, Bool?) -> Bool
    let onDismiss: () -> Void

    @State private var cpuCount: Int
    @State private var memoryMiB: Int
    @State private var diskGiB: Int
    @State private var resolution: DisplayDefinition
    @State private var virtioGPU3D: Bool
    @State private var retinaDisplay: Bool
    @State private var saveFailed = false

    init(
        item: VMItem,
        limits: VMDraftLimits,
        onSave: @escaping (Int, Int, Int, (width: Int, height: Int)?, Bool?, Bool?) -> Bool,
        onDismiss: @escaping () -> Void
    ) {
        self.item = item
        self.limits = limits
        self.onSave = onSave
        self.onDismiss = onDismiss
        _cpuCount = State(initialValue: item.cpuCount)
        _memoryMiB = State(initialValue: item.memoryMiB)
        _diskGiB = State(initialValue: item.diskSizeGiB)
        _resolution = State(initialValue: item.display ?? DisplayDefinition.defaultFrame)
        _virtioGPU3D = State(initialValue: item.virtioGPU3D)
        _retinaDisplay = State(initialValue: item.retinaDisplay)
    }

    /// The presets, plus the current size when it is not one of them, so the picker can show it.
    private var resolutionOptions: [DisplayDefinition] {
        let presets = Self.resolutionPresets.filter(\.isWithinFrameLimits)
        return presets.contains(resolution) ? presets : presets + [resolution]
    }

    /// A disk may only grow: the lower bound is its current size.
    private var diskRange: ClosedRange<Int> {
        item.diskSizeGiB...max(item.diskSizeGiB, limits.diskGiB.upperBound)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Configuration")
                .font(.title2)
                .foregroundStyle(.primary)

            Stepper(value: $cpuCount, in: limits.cpu, step: 1) {
                LabeledContent("CPU", value: String(localized: "\(cpuCount) cores"))
                    .foregroundStyle(.primary)
            }

            Stepper(value: $memoryMiB, in: limits.memoryMiB, step: 1024) {
                LabeledContent("Memory", value: "\(memoryMiB / 1024) GiB")
                    .foregroundStyle(.primary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Stepper(value: $diskGiB, in: diskRange, step: 1) {
                    LabeledContent("Disk", value: "\(diskGiB) GiB")
                        .foregroundStyle(.primary)
                }
                Text("Enlarging the disk does not resize the Windows partition; extend it in Disk Management.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if item.backend == .intersect {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Resolution", selection: $resolution) {
                        ForEach(resolutionOptions, id: \.self) { size in
                            Text("\(size.width) × \(size.height)").tag(size)
                        }
                    }
                    Text("Windows may keep its previous resolution until you change it in Display settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Retina (HiDPI) Scaling", isOn: $retinaDisplay)
                    Text("Matches the Mac display's native Retina pixel density when resizing the window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("3D Graphics", isOn: $virtioGPU3D)
                    Text("Needs virtio-gpu graphics and the 3D renderer libraries in the app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if saveFailed {
                Text("The configuration could not be saved.")
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            Spacer()

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 360)
    }

    private func save() {
        let display: (width: Int, height: Int)? = item.backend == .intersect
            ? (width: resolution.width, height: resolution.height)
            : nil
        let gpu3D: Bool? = item.backend == .intersect ? virtioGPU3D : nil
        let retina: Bool? = item.backend == .intersect ? retinaDisplay : nil
        if onSave(cpuCount, memoryMiB, diskGiB, display, gpu3D, retina) {
            onDismiss()
        } else {
            saveFailed = true
        }
    }
}

#if DEBUG
#Preview("Edit Secant") {
    EditConfigurationSheet(
        item: VMItem(
            name: "W11",
            guest: .windowsARM,
            backend: .intersect,
            cpuCount: 4,
            memoryMiB: 8192,
            diskSizeGiB: 64,
            state: .stopped,
            canStart: true,
            display: DisplayDefinition(width: 2560, height: 1440)
        ),
        limits: VMDraftLimits(cpu: 1...8, memoryMiB: 1024...16384, diskGiB: 16...2048),
        onSave: { _, _, _, _, _, _ in true },
        onDismiss: {}
    )
}
#endif
