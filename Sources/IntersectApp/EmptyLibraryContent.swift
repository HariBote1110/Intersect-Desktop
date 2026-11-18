// IntersectApp: empty-state placeholder for the library.

import SwiftUI

struct EmptyLibraryContent: View {
    let onCreate: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "cube")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("No virtual machines")
                .font(.title2)
                .foregroundStyle(.secondary)
            Button("Create Virtual Machine…", action: onCreate)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if DEBUG
#Preview("Empty") {
    EmptyLibraryContent(onCreate: {})
        .frame(width: 500, height: 300)
}
#endif
