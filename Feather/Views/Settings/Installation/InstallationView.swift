import SwiftUI

struct InstallationView: View {
    @AppStorage(XSignOTAInstallMode.storageKey) private var savedMode = XSignOTAInstallMode.xsignDirect.rawValue

    private var mode: Binding<XSignOTAInstallMode> {
        Binding(
            get: { XSignOTAInstallMode.resolve(savedMode) },
            set: { savedMode = $0.rawValue }
        )
    }

    var body: some View {
        Menu {
            Section {
                Picker("طريقة التثبيت", selection: mode) {
                    ForEach(XSignOTAInstallMode.allCases, id: \.rawValue) { method in
                        Text(method.title).tag(method)
                    }
                }
                .pickerStyle(.inline)
            } header: {
                Text("XSign المباشر يستخدم x-sign.web.app لملف وصف التثبيت. عند تعذّر الاتصال يُجرّب التثبيت المحلي تلقائياً.")
            }
        } label: {
            HStack {
                Label("التثبيت", systemImage: "arrow.down.circle")
                    .foregroundStyle(.primary)
                Spacer()
                Text(mode.wrappedValue.title).foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
    }
}
