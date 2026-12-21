import SwiftUI
import DeviceDiscovery
import SharedModels
import ScrcpyClient

struct ConnectionSettings: View {
  @EnvironmentObject private var monitor: DeviceMonitor
  @ObservedObject private var model = MobileMirroring.shared
  @AppStorage("mirror.autoOnConnect") private var autoMirror = true
  @AppStorage(MobileMirroring.lowDataKey) private var lowData = MobileMirroring.lowDataDefault
  @State private var selected: (device: Device, androidID: String?)?

  private var online: [Device] { monitor.devices.filter { $0.state == .online } }

  var body: some View {
    Form {
      Section {
        Toggle("Start mirroring when a phone connects", isOn: $autoMirror)
      } footer: {
        Text("Phones you've mirrored before open on their own as soon as they connect.")
      }

      Section {
        if let phone = model.phone {
          let connected = online.contains { $0.id == phone.serial }
          HStack(spacing: 10) {
            Image(systemName: "iphone.gen3").font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
              Text(verbatim: phone.name).font(.headline).lineLimit(1)
              Text(verbatim: phone.serial).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            if connected {
              if lowData, model.network == .wifi {
                Text(verbatim: "Wi-Fi").foregroundStyle(.secondary)
              }
              Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
          }
          HStack {
            Button("Turn off TCP debugging") { model.disable() }
            Spacer()
            Button("Mirror") { model.reconnect() }.buttonStyle(.borderedProminent)
          }
        } else {
          Text("Connect both devices to Tailscale. First connect the phone via USB or Wi-Fi and turn on USB debugging.")
          if online.isEmpty {
            Text("Waiting for your phone…").foregroundStyle(.secondary)
          }
          ForEach(online) { device in
            LabeledContent {
              Button("Set up…") { selected = (device, monitor.phoneKey(device.id)) }.buttonStyle(.borderedProminent)
            } label: {
              Text(verbatim: device.displayName)
            }
          }
        }
        if model.busy {
          HStack { ProgressView().controlSize(.small); Text("Connecting…") }
        } else if let message = model.message {
          Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .foregroundStyle(.orange)
        }
      } header: {
        Text(verbatim: "Tailscale")
      } footer: {
        if let phone = model.phone {
          Text(online.contains { $0.id == phone.serial }
            ? LocalizedStringKey("You can turn off Wi-Fi now. Keep mobile data and Tailscale on.")
            : LocalizedStringKey("Keep Tailscale on. To close the port if the phone is offline, reconnect via USB or restart the phone."))
        }
      }
      .disabled(model.busy)

      Section {
        Toggle(isOn: $lowData) {
          Text("Save data on cellular only (no audio)")
          Text(verbatim: "96 kbps · \(ScrcpyOptions.lowDataFPS) fps · 1280 px")
        }
        .disabled(model.busy)
      } header: {
        Text("Mirror over mobile data")
      } footer: {
        Text("TCP debugging can expose the phone on other networks, even after you quit. Use trusted networks and turn it off when done. Mobile data charges may apply.")
      }
    }
    .formStyle(.grouped)
    // Keep the window stable while devices appear, with room to scroll for
    // multiple phones, connection errors and longer translations.
    .frame(width: 520, height: 452)
    .alert("Enable TCP debugging?", isPresented: Binding(
      get: { selected != nil }, set: { if !$0 { selected = nil } }
    ), presenting: selected) { selection in
      Button("Cancel", role: .cancel) {}
      Button("Enable and mirror") { model.enable(selection.device, androidID: selection.androidID) }
    } message: { selection in
      Text(verbatim: selection.device.displayName + "\n\n" + String(localized: "TCP debugging can expose the phone on other networks, even after you quit. Use trusted networks and turn it off when done. Mobile data charges may apply."))
    }
  }
}
